import Foundation

/// The tool set, registered once at launch. Handlers stay thin: read the
/// arguments, call `MCPPhone` or the session, phrase the result for the model.
/// Grouped by area in `MCPTools+Screen` / `+Files` / `+ADB`; the device tools
/// are here.
enum MCPTools {
    static func registerAll(into server: MCPServer, phone: MCPPhone) {
        let c = server.catalog
        c.register(getState(phone))
        c.register(connect(phone))
        c.register(listNotifications(phone))
        registerScreen(c, phone)
        registerFiles(c, phone)
        registerADB(c, phone)
    }

    /// Usage notes for the model, sent with `initialize` (English).
    static let instructions = """
    PcsuiteMirror connects this Mac to the user's vivo / iQOO Android phone over USB or Wi-Fi. \
    Call get_state first: it says whether the phone is connected (connect can start it), how, and which tools apply. \
    Screen: look with read_screen first — the screen's text, row by row, with tap positions; it is faster and much \
    cheaper than an image. Use screenshot only for what text can't show (icon-only buttons, pictures, which tab or \
    switch is on). Both use the same coordinates: pixel positions in the screenshot image, which tap, long_press and \
    swipe take; the phone maps them onto its own display. tap_text taps a piece of text in one step and waits for it \
    to appear. tap, tap_text, swipe, long_press, press_key, type_text and launch_app return the screen's text once it settles after \
    the action, so there is usually no need to read the screen again; pass read_after false when chaining quick actions. \
    To scroll down a list, swipe upward (from a larger y to a smaller y). press_key covers back, home, recents and other \
    keys; type_text types into the focused text field, so tap the field first. \
    With no mirror window open, the screen tools start a background screen stream (the phone shows it is being cast); \
    it stops on its own 60 seconds after the last screen tool. A locked phone sends no picture: ask the user to unlock it. \
    With the phone on a USB cable (get_state says so; the session itself may be on Wi-Fi): ui_tree lists the on-screen \
    elements, icon-only buttons included, with tap positions in the same coordinates — use it when read_screen can't \
    see what to tap; launch_app starts an app by package name, and list_apps finds package names. \
    Files: list_files browses the phone (paths like /storage/emulated/0/DCIM/Camera/IMG_1.jpg; "/" is the storage root), \
    download_files copies phone files to this Mac, upload_files copies files from this Mac to the phone. rename_file and \
    delete_files exist only while the user allows them in PcsuiteMirror › Settings › Agent. \
    list_notifications returns the notifications the phone forwarded and the latest SMS verification code. \
    The phone holds the user's messages, accounts and payment apps: before sending a message, posting, paying, deleting \
    anything or changing a setting on the user's behalf, make sure the user asked for exactly that.
    """

    // MARK: - Device

    static func getState(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "get_state",
            title: "Phone state",
            description: "Whether the phone is connected and how, its model and storage, the screen stream and its coordinate space, and which tools apply right now. Call this first.",
            inputSchema: MCPSchema.object([:]),
            tier: .read
        ) { ctx, _ in
            // Asked here, off the main thread: it runs adb.
            let adbReady = (try? phone.adbSerial("adb tools")) != nil
            let lines = try phone.onMain { app -> [String] in
                var lines: [String] = []
                var connected: DeviceRef?
                if case .connected(let d) = app.state { connected = d }
                if let d = connected {
                    let route: String
                    switch d.transport {
                    case .usb: route = "USB"
                    case .lan: route = d.remote == true ? "Tailscale \(d.ip ?? "")" : "Wi-Fi \(d.ip ?? "")"
                    }
                    lines.append("Connected: \(d.displayName), over \(route).")
                } else {
                    lines.append("Connected: no (\(app.statusText)).")
                    if let last = app.knownDevices.first {
                        lines.append("connect can connect \(last.menuLabel), the phone used last.")
                    } else {
                        lines.append("No phone is remembered yet: the user has to connect one from the PcsuiteMirror menu once.")
                    }
                }
                if let i = app.deviceInfo {
                    lines.append("Phone: \(i.brand) \(i.name) (\(i.product)), Android \(i.androidVersion), \(i.osVersion).")
                    lines.append("Display \(i.widthPixels)×\(i.heightPixels) px; storage free \(i.storageSummary).")
                }
                if connected != nil {
                    let stream = app.agentStream ? "background (opened for the agent)"
                        : app.audioOnly ? "audio-only stream"
                        : app.pictureShowing ? "mirror window" : "none — screen tools start one"
                    lines.append("Screen stream: \(stream).")
                    let size = app.agentFrameGrabber()?.size ?? (app.videoSize.width > 0 ? app.videoSize : nil)
                    if let size {
                        let sp = ScreenSpace(video: size)
                        lines.append("Screen coordinates: \(sp.label) (x 0–\(sp.width - 1), y 0–\(sp.height - 1)), the size of a screenshot.")
                    } else {
                        lines.append("Screen coordinates: known once a screenshot has been taken.")
                    }
                    if app.screenLocked { lines.append("The screen is locked; no picture until the user unlocks it.") }
                    else if app.privacyActive { lines.append("The phone is on a secure screen; its picture is paused.") }
                    // Only the last report: the phone doesn't always say when focus leaves a field.
                    if let focused = app.phoneInputFocused {
                        lines.append(focused ? "The phone last reported a focused text field (check the screenshot)."
                                             : "The phone last reported no focused text field.")
                    }
                    lines.append(adbReady
                                 ? "adb tools (ui_tree, launch_app, list_apps): available — the phone is on a USB cable."
                                 : "adb tools (ui_tree, launch_app, list_apps): need the phone plugged in by USB with USB debugging allowed.")
                }
                lines.append(ctx.fileChangesAllowed ? "rename_file / delete_files: allowed by the user."
                                                    : "rename_file / delete_files: turned off by the user.")
                lines.append(app.notifyEnabled
                             ? "Notification relay: on (\(app.recentNotifications.count) kept)."
                             : "Notification relay: off in Settings › Notifications.")
                return lines
            }
            return MCPToolResult(text: lines.joined(separator: "\n"))
        }
    }

    static func connect(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "connect",
            title: "Connect the phone",
            description: "Connect to the phone PcsuiteMirror used last: over USB when the cable is in, otherwise Wi-Fi or Tailscale. Waits up to 90 seconds for the outcome; does nothing when already connected.",
            inputSchema: MCPSchema.object([:]),
            tier: .act
        ) { _, _ in
            let started = try phone.onMain { app -> Bool in
                if app.isConnected { return false }
                if app.isBusy || app.isReconnecting { return true }   // already under way: wait for it
                if let dev = app.knownDevices.first {
                    app.connectAuto(dev)
                } else if app.lastDevice?.transport == .usb {
                    app.connectUSB()
                } else {
                    throw MCPToolError("No phone is remembered yet. Ask the user to connect one from the PcsuiteMirror menu once; after that, connect can do it.")
                }
                return true
            }
            guard started else { return MCPToolResult(text: "Already connected.") }
            let deadline = Date().addingTimeInterval(90)
            Thread.sleep(forTimeInterval: 0.3)
            while Date() < deadline {
                let (state, status) = try phone.onMain { ($0.state, $0.statusText) }
                switch state {
                case .connected(let d): return MCPToolResult(text: "Connected to \(d.displayName).")
                case .failed(let m): throw MCPToolError("Couldn't connect: \(m)")
                case .disconnected, .waitingForPhone: throw MCPToolError("Couldn't connect (\(status)).")
                default: break
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
            throw MCPToolError("Still connecting after 90 s. Call get_state in a while.")
        }
    }

    static func listNotifications(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "list_notifications",
            title: "Phone notifications",
            description: "Notifications the phone forwarded since PcsuiteMirror started (newest first), and the latest SMS verification code it relayed.",
            inputSchema: MCPSchema.object([
                "limit": MCPSchema.integer("How many notifications (default 20)", min: 1, max: AppModel.recentNotificationLimit),
            ]),
            tier: .read
        ) { _, args in
            let limit = min(max(try args.int("limit") ?? 20, 1), AppModel.recentNotificationLimit)
            let (relayOn, items, code, codeAt) = try phone.onMain {
                ($0.notifyEnabled, $0.recentNotifications, $0.lastCode, $0.lastCodeAt)
            }
            var lines: [String] = []
            if let code {
                lines.append("Latest verification code: \(code)\(codeAt.map { " (\(timeLabel($0)))" } ?? "").")
            }
            if !relayOn {
                lines.append("The notification relay is off (PcsuiteMirror › Settings › Notifications), so the phone forwards none.")
            }
            let newest = items.suffix(limit).reversed()
            if newest.isEmpty {
                if relayOn { lines.append("No notifications forwarded yet.") }
            } else {
                lines.append("Notifications, newest first:")
                for n in newest {
                    let head = [n.app, n.title].filter { !$0.isEmpty }.joined(separator: " — ")
                    lines.append("- \(timeLabel(n.at)) \(head): \(n.content)")
                }
            }
            return MCPToolResult(text: lines.joined(separator: "\n"))
        }
    }

    // MARK: - Helpers shared by the tool files

    /// "14:02" today, "10-18 14:02" before that.
    static func timeLabel(_ date: Date) -> String {
        let f = DateFormatter()
        // POSIX, or the user's 12-hour setting rewrites HH into "3:39 PM".
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "MM-dd HH:mm"
        return f.string(from: date)
    }

    /// Run an FFI call, turning its error (a RustString) into a message the model can read.
    static func ffi<T>(_ what: String, _ body: () throws -> T) throws -> T {
        do { return try body() } catch let e as MCPToolError { throw e } catch {
            throw MCPToolError("\(what) failed: \(ffiMessage(error))")
        }
    }
}
