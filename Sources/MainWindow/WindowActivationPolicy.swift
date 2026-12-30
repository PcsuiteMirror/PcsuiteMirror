import AppKit
import SwiftUI

extension Notification.Name {
    static let openMainWindowRequested = Notification.Name("tech.xvanturing.vi-conn.openMainWindow")
    static let presentSendFilesRequested = Notification.Name("tech.xvanturing.vi-conn.presentSendFiles")
    static let presentPairingRequested = Notification.Name("tech.xvanturing.vi-conn.presentPairing")
}

/// One place decides when this menu-bar app shows a Dock icon. Each window kind
/// owns a token, so closing one window never hides the Dock icon while another
/// regular window is still open.
final class WindowActivationPolicy {
    static let shared = WindowActivationPolicy()

    private var activeTokens = Set<String>()

    private init() {}

    func setWindow(_ token: String, active: Bool) {
        if active { activeTokens.insert(token) } else { activeTokens.remove(token) }
        let target: NSApplication.ActivationPolicy = activeTokens.isEmpty ? .accessory : .regular
        if NSApp.activationPolicy() != target {
            NSApp.setActivationPolicy(target)
        }
    }

    static func openMainWindow() {
        NotificationCenter.default.post(name: .openMainWindowRequested, object: nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Hooks a SwiftUI window's NSWindow lifecycle into `WindowActivationPolicy`.
struct MainWindowPolicyBridge: NSViewRepresentable {
    static let windowIdentifier = "tech.xvanturing.vi-conn.mainWindow"

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { [weak view, coordinator = context.coordinator] in
            if let window = view?.window { coordinator.attach(to: window) }
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let window = view.window { context.coordinator.attach(to: window) }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator {
        private weak var window: NSWindow?
        private var observers: [NSObjectProtocol] = []

        func attach(to window: NSWindow) {
            guard self.window !== window else { return }
            detach()
            self.window = window
            window.identifier = NSUserInterfaceItemIdentifier(MainWindowPolicyBridge.windowIdentifier)
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                WindowActivationPolicy.shared.setWindow("main", active: false)
            })
            observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { _ in
                WindowActivationPolicy.shared.setWindow("main", active: true)
            })
            WindowActivationPolicy.shared.setWindow("main", active: window.isVisible || window.isMiniaturized)
        }

        func detach() {
            let hadWindow = window != nil
            for o in observers { NotificationCenter.default.removeObserver(o) }
            observers.removeAll()
            window = nil
            if hadWindow { WindowActivationPolicy.shared.setWindow("main", active: false) }
        }
    }
}
