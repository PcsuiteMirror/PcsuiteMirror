import AppKit
import AVFoundation
import SwiftUI

/// An app window's chrome, the mirror window's look: the window controls and the
/// app's name on top, a back key below, both shown only while the pointer is near
/// the picture's top or bottom edge.
struct AppWindowChromeView: View {
    @ObservedObject var progress: ChromeProgress
    let title: String
    let onClose: () -> Void
    let onMinimize: () -> Void
    let onZoom: () -> Void
    let onBack: () -> Void

    var body: some View {
        let p = progress.p
        VStack(spacing: 0) {
            titleBar.opacity(Double(p)).offset(y: -(1 - p) * 6)
            Spacer(minLength: 0)
            // Back only: home and recents belong to the phone's own screen.
            NavKey(symbol: "chevron.left", action: onBack)
                .frame(height: kNav)
                .opacity(Double(p)).offset(y: (1 - p) * 6)
        }
        .animation(.easeInOut(duration: 0.24), value: progress.p)
    }

    private var titleBar: some View {
        ZStack {
            WindowDragHandle()      // drag the window from any empty title-bar spot
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 76)   // clear of the window controls
                .allowsHitTesting(false)    // a drag on the name still moves the window
            HStack {
                TrafficLights(onClose: onClose, onMinimize: onMinimize, onZoom: onZoom)
                    .fixedSize()
                Spacer()
            }
            .padding(.horizontal, 12)
        }
        .frame(height: kBar)
    }
}

/// Stands in for the mirror's overlay layer: an app window has no overlays, and
/// clicks must reach the picture under it.
private final class NoOverlayView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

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
    /// Files dropped on the window (PC→phone push).
    var onDropFiles: (([URL]) -> Void)?

    private let handle: PcAppWindow
    private let feeder = HEVCFeeder()
    private let video: MirrorInputView
    private var container: MirrorContainerView?
    private let chromeProgress = ChromeProgress()
    /// Input calls block on the network; this keeps them off the main thread
    /// and in order.
    private let inputQueue = DispatchQueue(label: "tech.xvanturing.appwindow.input")
    private let lock = NSLock()
    private var pendingMove: (UInt8, Int, Int, Int, Int)?
    private var moveDraining = false
    private var pumpDone: DispatchSemaphore?
    private var closed = false
    /// `show()` came before the first frame; the window appears once it's sized.
    private var pendingShow = false
    /// The picture's size in pixels; zero until known.
    private var pictureSize: CGSize = .zero
    private var sized: Bool { pictureSize.width > 0 && pictureSize.height > 0 }
    /// The picture's height in points (the window is that plus the chrome), the
    /// height it opened at (⌘0), and the one before the green button grew it.
    private var screenH: CGFloat
    private let openScreenH: CGFloat
    private var unzoomedScreenH: CGFloat?
    private var resizeGrip: ResizeGrip = .corner

    /// `height`: the picture height to open at, the mirror window's. `aspect`:
    /// the mirror's picture size, when known — the phone gives an app window a
    /// display of its own screen's shape, so the window can open at its final
    /// size instead of waiting for a frame.
    init(handle: PcAppWindow, winId: String, package: String, title: String,
         height: CGFloat, aspect: CGSize?) {
        self.handle = handle
        self.winId = winId
        self.package = package
        let visible = NSScreen.main?.visibleFrame.height ?? height
        screenH = min(height, visible - kBar - kNav - 16).rounded()   // never taller than the screen
        openScreenH = screenH
        video = MirrorInputView(feeder.layer)
        if let a = aspect, a.width > 0, a.height > 0 { pictureSize = a }
        let w = MirrorPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: screenH + kBar + kNav),
            // Borderless like the mirror; `.miniaturizable` so miniaturize() works.
            styleMask: [.borderless, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        w.title = title                     // the Window menu and Mission Control
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        w.acceptsMouseMovedEvents = true    // the touch-style cursor follows the pointer
        w.minSize = NSSize(width: 240, height: 420)
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.delegate = self
        w.onScaleKey = { [weak self] step in self?.scale(step) }
        let chromeHost = NSHostingView(rootView: AppWindowChromeView(
            progress: chromeProgress,
            title: title,
            onClose: { [weak self] in self?.window?.close() },
            onMinimize: { [weak self] in self?.window?.miniaturize(nil) },
            onZoom: { [weak self] in self?.toggleZoom() },
            onBack: { [weak self] in self?.send { _ = $0.key(Int64(AndroidKey.back)) } }
        ))
        let container = MirrorContainerView(video: video, chromeHost: chromeHost,
                                            overlayHost: NoOverlayView(), progress: chromeProgress)
        container.onHover = { [weak container] hovering in
            container?.setProgress(hovering ? 1 : 0, animated: true)
        }
        container.onDropFiles = { [weak self] urls in self?.onDropFiles?(urls) }
        w.contentView = container
        self.container = container
        applyAspect()                       // input maps by shape until the first frame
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

    /// The window's title: the app's name.
    var title: String { window?.title ?? package }

    /// Bring the window up. One opened without the mirror's shape waits for its
    /// first frame, which says it: shown at a guessed size, it would flash big
    /// and black and then snap to size. Shown anyway if no frame comes in time.
    func show() {
        guard sized else {
            guard !pendingShow else { return }
            pendingShow = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                if self?.pendingShow == true { self?.reveal() }   // still waiting for a frame
            }
            return
        }
        reveal()
    }

    private func reveal() {
        pendingShow = false
        guard !closed else { return }
        WindowActivationPolicy.shared.setWindow("appwindow.\(winId)", active: true)
        if window?.isVisible != true { window?.center() }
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

    /// A frame names the picture's size: match the window's shape to it, keeping
    /// its height. Usually a no-op (the window opened at the mirror's shape); a
    /// landscape app changes it.
    private func adopt(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        pictureSize = CGSize(width: width, height: height)
        applyAspect()
        if pendingShow { reveal() }
    }

    // MARK: Size

    /// The window is the picture (`screenH` tall, at its shape) plus the chrome
    /// margins, the same layout as the mirror window.
    private func applyAspect() {
        guard sized, let w = window, let container else { return }
        let screenW = (screenH * pictureSize.width / pictureSize.height).rounded()
        video.videoSize = pictureSize
        let size = NSSize(width: screenW + 2 * kInset, height: screenH + kBar + kNav)
        if abs(w.frame.width - size.width) > 0.5 || abs(w.frame.height - size.height) > 0.5 {
            w.setContentSize(size)
        }
        container.configure(screenSize: CGSize(width: screenW, height: screenH))
    }

    /// The green button: as tall as the screen allows, and back.
    private func toggleZoom() {
        guard sized, let w = window else { return }
        let visible = (w.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        if let restore = unzoomedScreenH {
            screenH = restore
            unzoomedScreenH = nil
        } else {
            unzoomedScreenH = screenH
            screenH = max(320, visible.height - kBar - kNav - 16)
        }
        applyAspect()
        keepOnScreen(w, origin: w.frame.origin)
    }

    /// ⌘+ / ⌘- step the picture height by 10%; ⌘0 goes back to the height it
    /// opened at. The window stays centred on where it was.
    private func scale(_ step: Int) {
        guard sized, let w = window else { return }
        let visible = (w.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let chromeH = kBar + kNav
        let aspect = pictureSize.width / pictureSize.height
        let minH = max(w.minSize.height - chromeH, (w.minSize.width - 2 * kInset) / aspect)
        let maxH = max(minH, visible.height - chromeH)
        let target = step == 0 ? openScreenH : screenH * (step > 0 ? 1.1 : 1 / 1.1)
        let newH = min(max(target, minH), maxH).rounded()
        guard newH != screenH else { return }
        let center = NSPoint(x: w.frame.midX, y: w.frame.midY)
        screenH = newH
        unzoomedScreenH = nil
        applyAspect()
        keepOnScreen(w, origin: NSPoint(x: center.x - w.frame.width / 2, y: center.y - w.frame.height / 2))
    }

    /// Move the window to `origin`, nudged back inside the screen.
    private func keepOnScreen(_ w: NSWindow, origin: NSPoint) {
        let visible = (w.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        var o = origin
        o.x = min(max(o.x, visible.minX), max(visible.maxX - w.frame.width, visible.minX))
        o.y = min(max(o.y, visible.minY), max(visible.maxY - w.frame.height, visible.minY))
        if o != w.frame.origin { w.setFrameOrigin(o) }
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

    func windowWillStartLiveResize(_ notification: Notification) {
        if let w = window { resizeGrip = ResizeGrip(grabbing: w) }
    }

    /// Edge-drag resize keeps the picture's shape, as in the mirror window.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        chromedFrameSize(frameSize, picture: pictureSize, grip: resizeGrip, window: sender)
    }

    func windowDidResize(_ notification: Notification) {
        guard let w = window, w.inLiveResize else { return }
        screenH = max(1, w.contentLayoutRect.height - kBar - kNav)
        unzoomedScreenH = nil
        applyAspect()
    }

    func windowWillClose(_ notification: Notification) {
        // Both ends can close it (the user here, the phone by ending the stream).
        guard !closed else { return }
        closed = true
        WindowActivationPolicy.shared.setWindow("appwindow.\(winId)", active: false)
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
