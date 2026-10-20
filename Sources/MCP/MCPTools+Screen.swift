import Foundation

/// Screen tools: look, touch, keys, text. All positions are in `ScreenSpace`.
extension MCPTools {
    static func registerScreen(_ c: MCPCatalog, _ phone: MCPPhone) {
        c.register(screenshot(phone))
        c.register(tap(phone))
        c.register(longPress(phone))
        c.register(swipe(phone))
        c.register(pressKey(phone))
        c.register(typeText(phone))
    }

    static func screenshot(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "screenshot",
            title: "Screenshot",
            description: "The phone's current screen as an image. Its pixel positions are the coordinates tap, long_press and swipe take. Starts a background screen stream if none is open (the first one can take a few seconds).",
            inputSchema: MCPSchema.object([
                "delay_ms": MCPSchema.integer("Wait this long first, e.g. for an animation to finish (default 0)", min: 0, max: 10_000),
                "format": MCPSchema.enumeration(["jpeg", "png"], "Image format (default jpeg, much smaller; png for pixel-exact detail)"),
            ]),
            tier: .read
        ) { _, args in
            let delay = min(max(try args.int("delay_ms") ?? 0, 0), 10_000)
            let format = FrameGrabber.ImageFormat(rawValue: try args.string("format") ?? "jpeg") ?? .jpeg
            if delay > 0 { Thread.sleep(forTimeInterval: Double(delay) / 1000) }
            let frame = try phone.frame()
            let sp = ScreenSpace(video: frame.size)
            guard let data = FrameGrabber.render(frame, size: sp.size, as: format) else {
                throw MCPToolError("Couldn't encode the screenshot.")
            }
            var lines = ["Screenshot, \(sp.label). Positions in this image are tap coordinates (x 0–\(sp.width - 1), y 0–\(sp.height - 1))."]
            lines += try phone.screenNotes()
            return MCPToolResult(text: lines.joined(separator: "\n"), image: (data, format.mime))
        }
    }

    static func tap(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "tap",
            title: "Tap",
            description: "Tap the screen at a position read off the latest screenshot.",
            inputSchema: MCPSchema.object([
                "x": MCPSchema.number("X in screenshot pixels"),
                "y": MCPSchema.number("Y in screenshot pixels"),
            ], required: ["x", "y"]),
            tier: .act
        ) { _, args in
            let x = try args.coordinate("x"), y = try args.coordinate("y")
            try phone.tap(x: x, y: y)
            return MCPToolResult(text: "Tapped (\(x), \(y)).")
        }
    }

    static func longPress(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "long_press",
            title: "Long press",
            description: "Touch and hold at a position (screenshot pixels) — opens context menus, starts selecting text, picks up an icon.",
            inputSchema: MCPSchema.object([
                "x": MCPSchema.number("X in screenshot pixels"),
                "y": MCPSchema.number("Y in screenshot pixels"),
                "duration_ms": MCPSchema.integer("How long to hold (default 800)", min: 300, max: 5000),
            ], required: ["x", "y"]),
            tier: .act
        ) { _, args in
            let x = try args.coordinate("x"), y = try args.coordinate("y")
            let ms = min(max(try args.int("duration_ms") ?? 800, 300), 5000)
            try phone.touch(from: (x, y), to: (x, y), hold: Double(ms) / 1000, move: 0)
            return MCPToolResult(text: "Held (\(x), \(y)) for \(ms) ms.")
        }
    }

    static func swipe(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "swipe",
            title: "Swipe",
            description: "Drag a finger from one position to another (screenshot pixels). Swipe upward (larger y to smaller y) to scroll a list down. A short duration flings; a long one drags precisely.",
            inputSchema: MCPSchema.object([
                "from_x": MCPSchema.number("Start X"),
                "from_y": MCPSchema.number("Start Y"),
                "to_x": MCPSchema.number("End X"),
                "to_y": MCPSchema.number("End Y"),
                "duration_ms": MCPSchema.integer("How long the movement takes (default 300)", min: 50, max: 5000),
            ], required: ["from_x", "from_y", "to_x", "to_y"]),
            tier: .act
        ) { _, args in
            let from = (x: try args.coordinate("from_x"), y: try args.coordinate("from_y"))
            let to = (x: try args.coordinate("to_x"), y: try args.coordinate("to_y"))
            let ms = min(max(try args.int("duration_ms") ?? 300, 50), 5000)
            try phone.touch(from: from, to: to, hold: 0, move: Double(ms) / 1000)
            return MCPToolResult(text: "Swiped from (\(from.x), \(from.y)) to (\(to.x), \(to.y)) in \(ms) ms.")
        }
    }

    /// Android `KeyEvent` codes by the names the tool accepts.
    private static let keyCodes: [String: Int] = {
        var m: [String: Int] = [
            "back": 4, "home": 3, "recents": 187, "app_switch": 187, "menu": 82,
            "power": 26, "wakeup": 224, "sleep": 223,
            "volume_up": 24, "volume_down": 25, "volume_mute": 164,
            "enter": 66, "delete": 67, "backspace": 67, "forward_delete": 112,
            "tab": 61, "space": 62, "escape": 111,
            "dpad_up": 19, "dpad_down": 20, "dpad_left": 21, "dpad_right": 22, "dpad_center": 23,
            "move_home": 122, "move_end": 123, "page_up": 92, "page_down": 93,
            "search": 84, "camera": 27,
            "media_play_pause": 85, "media_next": 87, "media_previous": 88,
        ]
        for (i, ch) in "abcdefghijklmnopqrstuvwxyz".enumerated() { m[String(ch)] = 29 + i }   // KEYCODE_A…Z
        for i in 0...9 { m[String(i)] = 7 + i }                                                // KEYCODE_0…9
        return m
    }()

    /// `KeyEvent` META_* masks. Ctrl is the value the official PC client sends.
    private static let metaMasks: [String: Int] = ["ctrl": 0x1000, "shift": 0x1, "alt": 0x2, "meta": 0x10000]

    static func pressKey(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "press_key",
            title: "Press a key",
            description: "Press a phone key: back, home, recents, power, wakeup, volume_up / volume_down, enter, delete (backspace), tab, escape, dpad_*, a letter or digit — or a raw Android KEYCODE given as a JSON number (4 is BACK; the string \"4\" is the digit key). modifiers holds ctrl / shift / alt during the press (e.g. ctrl + a selects all in a text field).",
            inputSchema: MCPSchema.object([
                "key": ["anyOf": [["type": "string"], ["type": "integer"]],
                        "description": "Key name (see the description), or an Android KEYCODE as a number"],
                "modifiers": MCPSchema.array(of: MCPSchema.enumeration(["ctrl", "shift", "alt", "meta"], "Modifier"),
                                             "Modifiers held during the press"),
                "repeat": MCPSchema.integer("Press it this many times (default 1), e.g. delete ×5", min: 1, max: 50),
            ], required: ["key"]),
            tier: .act
        ) { _, args in
            let name: String
            let code: Int
            if let n = args.raw["key"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                code = n.intValue
                name = "KEYCODE \(code)"
            } else {
                let raw = try args.requiredString("key")
                name = raw.trimmingCharacters(in: .whitespaces).lowercased()
                // A string is a key name; one that is a longer number ("187") reads as a keycode.
                guard let c = keyCodes[name] ?? (name.count > 1 ? Int(name) : nil) else {
                    throw MCPInvalidParams("unknown key '\(raw)'; use a name such as back, home, enter, delete, or a KEYCODE number")
                }
                code = c
            }
            guard code > 0 else { throw MCPInvalidParams("KEYCODE must be positive") }
            var meta = 0
            for m in try args.stringArray("modifiers") ?? [] {
                guard let mask = metaMasks[m.lowercased()] else { throw MCPInvalidParams("unknown modifier '\(m)'") }
                meta |= mask
            }
            let times = min(max(try args.int("repeat") ?? 1, 1), 50)
            try phone.key(code, meta: meta, times: times)
            let mods = (try args.stringArray("modifiers") ?? []).map { "\($0)+" }.joined()
            return MCPToolResult(text: "Pressed \(mods)\(name)\(times > 1 ? " ×\(times)" : "").")
        }
    }

    static func typeText(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "type_text",
            title: "Type text",
            description: "Type text into the focused text field on the phone (any language, emoji included). Tap the field first. Doesn't press enter — use press_key for that.",
            inputSchema: MCPSchema.object([
                "text": MCPSchema.string("The text to type"),
            ], required: ["text"]),
            tier: .act
        ) { _, args in
            let text = try args.requiredString("text")
            guard text.count <= 5000 else { throw MCPToolError("That is \(text.count) characters; type at most 5000 at a time.") }
            try phone.type(text)
            let focused = try phone.onMain { $0.phoneInputFocused }
            var msg = "Typed \(text.count) character(s)."
            if focused != true {
                msg += " The phone hasn't reported a focused text field; if nothing appeared, tap the field and type again."
            }
            return MCPToolResult(text: msg)
        }
    }
}
