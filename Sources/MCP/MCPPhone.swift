import Foundation
import CoreGraphics
import CoreVideo

/// The coordinate space every MCP screen tool speaks: the phone's picture scaled
/// so its long edge is at most `maxEdge` px. Screenshots are rendered at exactly
/// this size, so a point read off one taps the same spot; `ui_tree` converts its
/// bounds into it too. The phone does the last step itself — input positions
/// travel with the reference size they were measured in, and it maps them onto
/// its own display.
struct ScreenSpace: Equatable {
    /// Big enough to read small text off a phone screen, small enough that a
    /// screenshot stays around a thousand image tokens.
    static let maxEdge: Double = 1280

    let width: Int
    let height: Int

    init(video: CGSize) {
        let long = max(video.width, video.height)
        let s = long > Self.maxEdge ? Self.maxEdge / long : 1
        width = max(1, Int((video.width * s).rounded()))
        height = max(1, Int((video.height * s).rounded()))
    }

    var size: CGSize { CGSize(width: width, height: height) }
    var label: String { "\(width)×\(height)" }

    func check(_ x: Int, _ y: Int) throws {
        guard (0..<width).contains(x), (0..<height).contains(y) else {
            throw MCPToolError("(\(x), \(y)) is off the screen: screenshot coordinates run x 0–\(width - 1), y 0–\(height - 1).")
        }
    }
}

/// What the MCP tools see of the app. Tools run on the server's work threads,
/// and everything here is meant to be called from one: app state is read on the
/// main thread (`onMain`), files and device info go through the session (the FFI
/// is thread-safe), input through the controller's input queue.
final class MCPPhone {
    private weak var app: AppModel?

    init(app: AppModel) { self.app = app }

    static let notConnected = MCPToolError("The phone is not connected. Call connect, or ask the user to connect it from the PcsuiteMirror menu-bar icon.")

    /// Run `body` on the main thread and wait for it.
    func onMain<T>(_ body: (AppModel) throws -> T) throws -> T {
        try DispatchQueue.main.sync {
            guard let app else { throw MCPToolError("PcsuiteMirror is shutting down.") }
            return try body(app)
        }
    }

    /// The live session, for one call. Don't keep it: a held handle outlives a disconnect.
    func session() throws -> PcSession {
        guard let s = try onMain({ $0.fileSession() }) else { throw Self.notConnected }
        return s
    }

    /// How the live session is connected; nil when it isn't.
    func connectedDevice() throws -> DeviceRef? {
        try onMain { app in
            if case .connected(let d) = app.state { return d }
            return nil
        }
    }

    /// The adb serial of the connected phone, for the adb tools. On a USB session
    /// that is the phone on the cable. On a Wi-Fi session it works too when the
    /// phone happens to be plugged in as well (charging, say) — but only a
    /// device of the session phone's own model counts, so a different phone or
    /// tablet on the cable is never driven by mistake.
    func adbSerial(_ tool: String) throws -> String {
        guard let session = try connectedDevice() else { throw Self.notConnected }
        let product = try onMain { $0.deviceInfo?.product } ?? ""
        var ready = try ADB.devices()
        if session.transport == .lan {
            guard !product.isEmpty else {
                throw MCPToolError("\(tool) can't tell yet which phone is on the cable; try again in a moment.")
            }
            ready = ready.filter { $0.product.caseInsensitiveCompare(product) == .orderedSame }
        }
        switch ready.count {
        case 1:
            return ready[0].serial
        case 0:
            throw MCPToolError(session.transport == .usb
                ? "adb sees no authorized phone on USB. Ask the user to allow USB debugging on the phone."
                : "\(tool) uses adb, which needs the phone plugged in by USB with USB debugging allowed; it is connected over Wi-Fi only. Work from read_screen instead, or ask the user to plug in the cable.")
        default:
            throw MCPToolError("adb sees \(ready.count) phones that could be this one; unplug the others so \(tool) knows which to use.")
        }
    }

    // MARK: - Screen

    /// Make sure a stream is open — the background one is started if nothing
    /// else streams — and wait until it takes input.
    func requireStream(timeout: TimeInterval = 10) throws {
        guard try onMain({ $0.agentUseScreen(picture: false) }) else { throw Self.notConnected }
        ScreenText.warmUp()   // reading the screen usually comes next
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let (connected, streaming) = try onMain { ($0.isConnected, $0.mirroring) }
            guard connected else { throw Self.notConnected }
            if streaming { return }
            if Date() >= deadline {
                throw MCPToolError("The phone didn't start streaming its screen within \(Int(timeout)) s. Try again; if it keeps failing, ask the user to look at the phone.")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// The space to read input coordinates in: the live picture's, else the
    /// phone's display size (a locked phone sends no picture to measure).
    func inputSpace(timeout: TimeInterval = 3) throws -> ScreenSpace {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let size = app?.agentFrameGrabber()?.size { return ScreenSpace(video: size) }
            let (video, info) = try onMain { ($0.videoSize, $0.deviceInfo) }
            if video.width > 0, video.height > 0 { return ScreenSpace(video: video) }
            if Date() >= deadline {
                if let info, info.widthPixels > 0, info.heightPixels > 0 {
                    return ScreenSpace(video: CGSize(width: info.widthPixels, height: info.heightPixels))
                }
                throw MCPToolError("The screen size isn't known yet — no picture has come from the phone. Take a screenshot first.")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// The live picture's space right now, without waiting or opening a stream.
    func liveSpace() throws -> ScreenSpace? {
        if let size = app?.agentFrameGrabber()?.size { return ScreenSpace(video: size) }
        let video = try onMain { $0.videoSize }
        return video.width > 0 && video.height > 0 ? ScreenSpace(video: video) : nil
    }

    /// The newest frame, waiting for the first one when the stream just opened.
    func frame(timeout: TimeInterval = 8) throws -> FrameGrabber.Frame {
        guard try onMain({ $0.agentUseScreen(picture: true) }) else { throw Self.notConnected }
        ScreenText.warmUp()
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let f = app?.agentFrameGrabber()?.latest() { return f }
            guard try onMain({ $0.isConnected }) else { throw Self.notConnected }
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let (locked, secure) = try onMain { ($0.screenLocked, $0.privacyActive) }
        if locked {
            throw MCPToolError("The phone's screen is locked, and it sends no picture until it is unlocked. Ask the user to unlock it.")
        }
        if secure {
            throw MCPToolError("The phone is showing a secure screen (password entry, fingerprint) and pauses the picture there. Ask the user to deal with it on the phone.")
        }
        throw MCPToolError("No picture from the phone within \(Int(timeout)) s; its screen may be off. Wake it with press_key key \"wakeup\", then take the screenshot again.")
    }

    /// After an action: the newest frame once the screen has stopped changing —
    /// its fingerprint (`FrameGrabber.fingerprint`) steady for `quiet`, so the
    /// tap's page or the swipe's scroll has landed. Frames themselves keep
    /// coming at a steady rate either way. A video or an animation never goes
    /// quiet; `maxWait` caps those.
    func settledFrame(minWait: TimeInterval = 0.25, quiet: TimeInterval = 0.3,
                      maxWait: TimeInterval = 2.5) throws -> FrameGrabber.Frame {
        let start = Date()
        Thread.sleep(forTimeInterval: minWait)
        let deadline = start.addingTimeInterval(maxWait)
        var reference = app?.agentFrameGrabber()?.latest().flatMap(FrameGrabber.fingerprint)
        var steadySince = Date()
        var settled = false
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.08)
            guard let now = app?.agentFrameGrabber()?.latest().flatMap(FrameGrabber.fingerprint) else { continue }
            if let ref = reference, FrameGrabber.difference(ref, now) < 1.0 {
                if Date().timeIntervalSince(steadySince) >= quiet {
                    settled = true
                    break
                }
            } else {
                reference = now
                steadySince = Date()
            }
        }
        log("[MCP] screen \(settled ? "settled" : "still changing") after \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        return try frame()
    }

    // The last OCR result, keyed by the frame it read: asking again about an
    // unchanged screen costs nothing.
    private let ocrLock = NSLock()
    private var ocrCache: (pixels: CVPixelBuffer, items: [ScreenText.Item])?

    /// The text on `frame`, in `space`.
    func text(of frame: FrameGrabber.Frame, in space: ScreenSpace) throws -> [ScreenText.Item] {
        ocrLock.lock()
        if let c = ocrCache, c.pixels === frame.pixels { ocrLock.unlock(); return c.items }
        ocrLock.unlock()
        let items = try ScreenText.read(frame, in: space)
        ocrLock.lock(); ocrCache = (frame.pixels, items); ocrLock.unlock()
        return items
    }

    /// The current screen's text listing, plus anything the model should know
    /// about the picture it came from.
    func screenListing(_ frame: FrameGrabber.Frame) throws -> String {
        let space = ScreenSpace(video: frame.size)
        let listing = ScreenText.listing(try text(of: frame, in: space), space: space)
        return ([listing] + (try screenNotes())).joined(separator: "\n")
    }

    /// Things the model should know about the picture it is about to get.
    func screenNotes() throws -> [String] {
        try onMain { app in
            var notes: [String] = []
            if app.screenLocked {
                notes.append("The phone reports its screen is locked: this picture is from before, and nothing new arrives until the user unlocks it.")
            } else if app.privacyActive {
                notes.append("The phone is on a secure screen (password entry or similar) and pauses the picture there: this picture is from before.")
            }
            // No note about a focused text field: the phone reports a field gaining
            // focus but not always one losing it, so that state goes stale.
            return notes
        }
    }

    // MARK: - Input

    private func input(_ what: String, _ body: (PcSession) -> Bool) throws {
        guard let app else { throw MCPToolError("PcsuiteMirror is shutting down.") }
        guard app.agentInput(body) else {
            throw MCPToolError("The phone didn't take the \(what); the connection may have just dropped. Call get_state.")
        }
    }

    @discardableResult
    func tap(x: Int, y: Int) throws -> ScreenSpace {
        try requireStream()
        let sp = try inputSpace()
        try sp.check(x, y)
        try input("tap") { $0.tap(Int64(x), Int64(y), Int64(sp.width), Int64(sp.height)) }
        return sp
    }

    /// Finger down at `from`, held for `hold`, moved to `to` over `move`, lifted.
    /// A swipe is `hold` 0; a long press is `from == to` with no `move`.
    @discardableResult
    func touch(from: (x: Int, y: Int), to: (x: Int, y: Int), hold: TimeInterval, move: TimeInterval) throws -> ScreenSpace {
        try requireStream()
        let sp = try inputSpace()
        try sp.check(from.x, from.y)
        try sp.check(to.x, to.y)
        let w = Int64(sp.width), h = Int64(sp.height)
        try input("touch") { $0.mouse(0, 1, Int64(from.x), Int64(from.y), w, h) }
        // Whatever fails below, lift the finger: a phone left with one down
        // ignores every later touch.
        var lifted = false
        defer {
            if !lifted { _ = app?.agentInput { $0.mouse(1, 1, Int64(to.x), Int64(to.y), w, h) } }
        }
        if hold > 0 { Thread.sleep(forTimeInterval: hold) }
        if move > 0 {
            let steps = max(2, Int(move / 0.016))   // about one move per 60 Hz frame
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                let x = from.x + Int((Double(to.x - from.x) * t).rounded())
                let y = from.y + Int((Double(to.y - from.y) * t).rounded())
                try input("touch") { $0.mouse(2, 1, Int64(x), Int64(y), w, h) }
                Thread.sleep(forTimeInterval: move / Double(steps))
            }
        }
        lifted = true
        try input("touch") { $0.mouse(1, 1, Int64(to.x), Int64(to.y), w, h) }
        return sp
    }

    func key(_ code: Int, meta: Int, times: Int) throws {
        try requireStream()
        for i in 0..<times {
            try input("key") { meta == 0 ? $0.key(Int64(code)) : $0.key_meta(Int64(code), Int64(meta)) }
            if i < times - 1 { Thread.sleep(forTimeInterval: 0.04) }
        }
    }

    func type(_ text: String) throws {
        try requireStream()
        try input("text") { $0.text(text) }
    }
}
