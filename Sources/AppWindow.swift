import AppKit
import AVFoundation

/// One app window (独立窗口): a phone app the phone runs on a virtual display of
/// its own, shown in a window of its own here. The phone moves the app off its
/// screen (or launches it) when the window opens and ends it when the window
/// closes. Input reaches it through the mirror's control channel, so the mirror
/// has to be running for as long as the window is open.
final class AppWindowController: NSWindowController, NSWindowDelegate {
    let winId: String
    let package: String
    /// The window went away, whoever closed it (on the main queue).
    var onClosed: ((AppWindowController) -> Void)?

    private let handle: PcAppWindow
    private let feeder = HEVCFeeder()
    private let video: MirrorInputView
    /// Input calls block on the network; this keeps them off the main thread
    /// and in order.
    private let inputQueue = DispatchQueue(label: "tech.xvanturing.appwindow.input")
    private let lock = NSLock()
    private var pendingMove: (UInt8, Int, Int, Int, Int)?
    private var moveDraining = false
    private var pumpDone: DispatchSemaphore?
    private var sized = false
    private var closed = false

    init(handle: PcAppWindow, winId: String, package: String, title: String) {
        self.handle = handle
        self.winId = winId
        self.package = package
        video = MirrorInputView(feeder.layer)
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 780),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        w.title = title
        w.contentView = video
        w.isReleasedWhenClosed = false
        w.backgroundColor = .black
        super.init(window: w)
        w.delegate = self
        // The window is the app: the keyboard always types into it, rather than
        // waiting for the phone to report a focused field (it reports those for
        // its own screen).
        video.phoneInputActive = true
        video.onMouse = { [weak self] a, b, x, y, w, h in self?.mouse(a, b, x, y, w, h) }
        video.onScroll = { [weak self] v, x, y, w, h in
            self?.send { _ = $0.scroll(Int64(v), Int64(x), Int64(y), Int64(w), Int64(h)) }
        }
        video.onText = { [weak self] s in self?.send { _ = $0.text(s) } }
        video.onKeyCode = { [weak self] code in self?.send { _ = $0.key(Int64(code)) } }
        video.onCtrlKey = { [weak self] code in
            self?.send { _ = $0.key_meta(Int64(code), Int64(AndroidKey.metaCtrl)) }
        }
        feeder.onFormat = { [weak self] width, height in
            DispatchQueue.main.async { self?.adopt(width: width, height: height) }
        }
        startPump()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    func show() {
        window?.center()
        showWindow(nil)
        window?.makeFirstResponder(video)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Close from our side (the mirror stopped, the session went away).
    func closeWindow() { window?.close() }

    // MARK: Frames

    private func startPump() {
        let done = DispatchSemaphore(value: 0)
        pumpDone = done
        let (handle, feeder) = (handle, feeder)
        let t = Thread { [weak self] in
            while true {
                let v = handle.next_frame()
                let n = Int(v.len())
                if n == 0 { break }      // the phone closed the window, or stop()
                feeder.handle(Data(bytes: v.as_ptr(), count: n))
            }
            done.signal()
            // The phone ends the stream when the app exits, is killed, or opens
            // in another window: the window has nothing left to show.
            DispatchQueue.main.async { self?.window?.close() }
        }
        t.name = "app-window-pump"
        t.stackSize = 4 << 20
        t.start()
    }

    /// The first frame names the picture's size: match the window's shape to it.
    private func adopt(width: Int, height: Int) {
        guard width > 0, height > 0, let w = window else { return }
        video.videoSize = CGSize(width: width, height: height)
        w.contentAspectRatio = NSSize(width: width, height: height)
        guard !sized else { return }
        sized = true
        let visible = w.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let h = min(visible.height * 0.8, 900)
        let size = NSSize(width: (h * CGFloat(width) / CGFloat(height)).rounded(), height: h.rounded())
        w.setContentSize(size)
        w.center()
    }

    // MARK: Input

    private func send(_ body: @escaping (PcAppWindow) -> Void) {
        let handle = handle
        inputQueue.async { body(handle) }
    }

    /// Presses and releases go out as they come; moves collapse to the latest,
    /// so a drag doesn't trail behind a backlog.
    private func mouse(_ action: UInt8, _ button: UInt8, _ x: Int, _ y: Int, _ w: Int, _ h: Int) {
        guard action == 2 else {
            send { _ = $0.mouse(action, button, Int64(x), Int64(y), Int64(w), Int64(h)) }
            return
        }
        lock.lock()
        pendingMove = (button, x, y, w, h)
        let kick = !moveDraining
        if kick { moveDraining = true }
        lock.unlock()
        guard kick else { return }
        let handle = handle
        inputQueue.async { [self] in
            while true {
                lock.lock()
                guard let m = pendingMove else { moveDraining = false; lock.unlock(); return }
                pendingMove = nil
                lock.unlock()
                _ = handle.mouse(2, m.0, Int64(m.1), Int64(m.2), Int64(m.3), Int64(m.4))
            }
        }
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        // Both ends can close it (the user here, the phone by ending the stream).
        guard !closed else { return }
        closed = true
        handle.stop()
        // The pump returns within ~0.3 s of stop(); wait it out off the main
        // thread, then let go. Releasing the handle closes the window's
        // connection, which closes the app's display on the phone.
        let done = pumpDone
        pumpDone = nil
        DispatchQueue.global().async { [self] in
            done?.wait()
            DispatchQueue.main.async { self.onClosed?(self) }
        }
    }
}
