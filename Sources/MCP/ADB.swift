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
            let msg = String(decoding: errBox.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw MCPToolError("adb \(args.joined(separator: " ")) failed: \(msg.isEmpty ? stdout : msg)")
        }
        return stdout
    }

    /// The one phone adb sees. Like the USB connect, this can't tell two phones
    /// apart, so with more than one it refuses rather than guess.
    static func serial() throws -> String {
        let lines = try run(["devices"], timeout: 10).split(separator: "\n").dropFirst()
        let ready = lines.compactMap { line -> String? in
            let f = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            return f.count >= 2 && f[1] == "device" ? String(f[0]) : nil
        }
        switch ready.count {
        case 1: return ready[0]
        case 0: throw MCPToolError("adb sees no authorized phone on USB.")
        default: throw MCPToolError("adb sees \(ready.count) phones; unplug the others so the tools know which one to use.")
        }
    }

    /// `adb -s <serial> shell <args…>`. Arguments are joined by the device shell,
    /// so callers pass only values they have validated.
    static func shell(_ args: [String], timeout: TimeInterval = 20) throws -> String {
        try run(["-s", try serial(), "shell"] + args, timeout: timeout)
    }

    static func execOut(_ args: [String], timeout: TimeInterval = 20) throws -> String {
        try run(["-s", try serial(), "exec-out"] + args, timeout: timeout)
    }

    /// One pipe's output, filled on a reader thread and read after the group waits.
    private final class Captured { var data = Data() }
}
