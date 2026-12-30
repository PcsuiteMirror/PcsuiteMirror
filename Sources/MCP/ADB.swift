import Foundation

/// The `adb` command line, for the USB-only MCP tools (UI tree, starting apps).
/// The core already drives adb for the USB connection itself; this is the same
/// binary, found the same way plus the Homebrew locations.
enum ADB {
    /// The core's lookup (`pcsuite-core/src/adb.rs`) first, then Homebrew. An app
    /// opened from Finder has a bare PATH, so `adb` alone is the last resort.
    static func executable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = ["\(home)/Library/Android/sdk/platform-tools/adb",
                          "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
        if let sdk = ProcessInfo.processInfo.environment["ANDROID_HOME"] {
            candidates.insert("\(sdk)/platform-tools/adb", at: 1)
        }
        if let hit = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return hit }
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            let p = "\(dir)/adb"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// Run adb and return its stdout. Throws with stderr on a non-zero exit.
    static func run(_ args: [String], timeout: TimeInterval = 20) throws -> String {
        guard let adb = executable() else {
            throw MCPToolError("adb isn't installed where PcsuiteMirror looks (~/Library/Android/sdk/platform-tools, Homebrew).")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { throw MCPToolError("can't run adb: \(error.localizedDescription)") }
        // Drain both pipes while it runs: a full pipe would stall adb forever.
        let outBox = Captured(), errBox = Captured()
        let reads = DispatchGroup()
        DispatchQueue.global().async(group: reads) { outBox.data = out.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: reads) { errBox.data = err.fileHandleForReading.readDataToEndOfFile() }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            _ = exited.wait(timeout: .now() + 2)
            throw MCPToolError("adb \(args.first ?? "") took longer than \(Int(timeout)) s and was stopped.")
        }
        // A server adb spawned may keep the pipes open; don't wait on it.
        _ = reads.wait(timeout: .now() + 2)
        let stdout = String(decoding: outBox.data, as: UTF8.self)
        guard p.terminationStatus == 0 else {
            // Both streams: device-side tools disagree on which one gets the reason
            // (monkey prints "No activities found" to stdout, its debug noise to stderr).
            let msg = [stdout, String(decoding: errBox.data, as: UTF8.self)]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw MCPToolError("adb \(args.joined(separator: " ")) failed: \(msg)")
        }
        return stdout
    }

    /// A phone adb can talk to (state `device`: attached and authorized).
    struct Device {
        let serial: String
        /// `product:` from `adb devices -l` — the same name the phone reports to
        /// the session (`PhoneInfo.product`, e.g. PD2505), which is how a cable
        /// is matched to a Wi-Fi session.
        let product: String
    }

    struct DeviceSummary {
        var ready: Int
        var unauthorized: Int
        var other: Int
    }

    /// Counts every line of `adb devices` by state, including `unauthorized` rows
    /// that `devices()` intentionally leaves out.
    static func deviceSummary() throws -> DeviceSummary {
        let text = try run(["devices"], timeout: 10)
        var summary = DeviceSummary(ready: 0, unauthorized: 0, other: 0)
        for line in text.split(separator: "\n").dropFirst() {
            let f = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard f.count >= 2 else { continue }
            switch f[1] {
            case "device": summary.ready += 1
            case "unauthorized": summary.unauthorized += 1
            default: summary.other += 1
            }
        }
        return summary
    }

    static func devices() throws -> [Device] {
        try run(["devices", "-l"], timeout: 10).split(separator: "\n").dropFirst().compactMap { line in
            let f = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard f.count >= 2, f[1] == "device" else { return nil }
            let product = f.first { $0.hasPrefix("product:") }.map { String($0.dropFirst("product:".count)) } ?? ""
            return Device(serial: String(f[0]), product: product)
        }
    }

    /// `adb -s <serial> shell <args…>`. Arguments are joined by the device shell,
    /// so callers pass only values they have validated.
    static func shell(_ serial: String, _ args: [String], timeout: TimeInterval = 20) throws -> String {
        try run(["-s", serial, "shell"] + args, timeout: timeout)
    }

    static func execOut(_ serial: String, _ args: [String], timeout: TimeInterval = 20) throws -> String {
        try run(["-s", serial, "exec-out"] + args, timeout: timeout)
    }

    /// One pipe's output, filled on a reader thread and read after the group waits.
    private final class Captured { var data = Data() }
}
