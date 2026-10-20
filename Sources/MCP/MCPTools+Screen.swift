import Foundation

/// Screen tools: look, touch, keys, text. All positions are in `ScreenSpace`.
extension MCPTools {
    static func registerScreen(_ c: MCPCatalog, _ phone: MCPPhone) {
        c.register(readScreen(phone))
        c.register(screenshot(phone))
        c.register(tapText(phone))
        c.register(tap(phone))
        c.register(longPress(phone))
        c.register(swipe(phone))
        c.register(pressKey(phone))
        c.register(typeText(phone))
    }

    /// The `read_after` argument every action tool takes.
    private static let readAfterSchema = MCPSchema.boolean(
        "Also return the screen's text once it settles after the action (default true; false when chaining quick actions)",
        default: true)

    /// `done`, followed by the screen's text once the screen has settled — the
    /// observation the model would otherwise spend a whole turn asking for.
    /// Skipped with read_after false. A failed read doesn't fail the action,
    /// which has happened.
    private static func afterAction(_ phone: MCPPhone, _ args: MCPArgs, _ done: String) throws -> MCPToolResult {
        guard try args.bool("read_after", default: true) else { return MCPToolResult(text: done) }
        do {
            return MCPToolResult(text: done + "\n\n" + (try phone.screenListing(phone.settledFrame())))
        } catch let e as MCPToolError {
            return MCPToolResult(text: done + "\n\n(The screen couldn't be read afterwards: \(e.message))")
        }
    }

    static func readScreen(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "read_screen",
            title: "Read the screen",
            description: "The text on the phone's screen, row by row, each piece with its tap position — the fast, cheap way to look (well under half a screenshot's tokens). Icons and pictures without text don't show up; take a screenshot for those. Starts a background screen stream if none is open.",
            inputSchema: MCPSchema.object([
                "delay_ms": MCPSchema.integer("Wait this long first, e.g. for a page to load (default 0)", min: 0, max: 10_000),
            ]),
            tier: .read
        ) { _, args in
            let delay = min(max(try args.int("delay_ms") ?? 0, 0), 10_000)
            if delay > 0 { Thread.sleep(forTimeInterval: Double(delay) / 1000) }
            return MCPToolResult(text: try phone.screenListing(try phone.frame()))
        }
    }

    static func tapText(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "tap_text",
            title: "Tap text",
            description: "Find text on the screen and tap it, in one step. Exact matches win over partial ones; case and spaces don't matter. If the text isn't there yet it waits for it (timeout_ms), so it works right after opening a page. With several matches it taps nothing and lists them: call again with index. For an icon without text, use screenshot and tap.",
            inputSchema: MCPSchema.object([
                "text": MCPSchema.string("The text to tap, as it shows on screen"),
                "index": MCPSchema.integer("Which match to tap when several show it, 1 = topmost", min: 1),
                "timeout_ms": MCPSchema.integer("How long to wait for the text to appear (default 3000)", min: 0, max: 15_000),
                "read_after": readAfterSchema,
            ], required: ["text"]),
            tier: .act
        ) { _, args in
            let query = try args.requiredString("text")
            let index = try args.int("index")
            let timeout = Double(min(max(try args.int("timeout_ms") ?? 3000, 0), 15_000)) / 1000
            let deadline = Date().addingTimeInterval(timeout)
            var frame = try phone.frame()
            var space = ScreenSpace(video: frame.size)
            var items = try phone.text(of: frame, in: space)
            var hits = ScreenText.find(query, in: items)
            while hits.isEmpty, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.25)
                frame = try phone.frame()   // an unchanged frame is a cache hit
                space = ScreenSpace(video: frame.size)
                items = try phone.text(of: frame, in: space)
                hits = ScreenText.find(query, in: items)
            }
            guard !hits.isEmpty else {
                throw MCPToolError("No \"\(query)\" on the screen. This is what it shows:\n" + ScreenText.listing(items, space: space))
            }
            let pick: ScreenText.Item
            if let index {
                guard hits.indices.contains(index - 1) else {
                    throw MCPToolError("index \(index) is out of range: \"\(query)\" shows \(hits.count) time(s).")
                }
                pick = hits[index - 1]
            } else if hits.count == 1 {
                pick = hits[0]
            } else {
                let list = hits.enumerated().map { "\($0.offset + 1). \"\($0.element.text)\" at (\($0.element.x), \($0.element.y))" }
                throw MCPToolError("\"\(query)\" shows \(hits.count) times, so nothing was tapped. Call again with index (1 = topmost), or tap one by position:\n" + list.joined(separator: "\n"))
            }
            try phone.tap(x: pick.x, y: pick.y)
            return try afterAction(phone, args, "Tapped \"\(pick.text)\" at (\(pick.x), \(pick.y)).")
        }
    }

    static func screenshot(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "screenshot",
            title: "Screenshot",
            description: "The phone's current screen as an image — for what read_screen can't show: icon-only buttons, pictures, which tab or switch is on, layout. Costs about twice the tokens of read_screen. Its pixel positions are the coordinates tap, long_press and swipe take. Starts a background screen stream if none is open (the first one can take a few seconds).",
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
            description: "Tap the screen at a position from read_screen or a screenshot. To tap a piece of text, tap_text does it in one step.",
            inputSchema: MCPSchema.object([
                "x": MCPSchema.number("X in screenshot pixels"),
                "y": MCPSchema.number("Y in screenshot pixels"),
                "read_after": readAfterSchema,
            ], required: ["x", "y"]),
            tier: .act
        ) { _, args in
            let x = try args.coordinate("x"), y = try args.coordinate("y")
            try phone.tap(x: x, y: y)
            return try afterAction(phone, args, "Tapped (\(x), \(y)).")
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
                "read_after": readAfterSchema,
            ], required: ["x", "y"]),
            tier: .act
        ) { _, args in
            let x = try args.coordinate("x"), y = try args.coordinate("y")
            let ms = min(max(try args.int("duration_ms") ?? 800, 300), 5000)
            try phone.touch(from: (x, y), to: (x, y), hold: Double(ms) / 1000, move: 0)
            return try afterAction(phone, args, "Held (\(x), \(y)) for \(ms) ms.")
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
                "read_after": readAfterSchema,
            ], required: ["from_x", "from_y", "to_x", "to_y"]),
            tier: .act
        ) { _, args in
            let from = (x: try args.coordinate("from_x"), y: try args.coordinate("from_y"))
            let to = (x: try args.coordinate("to_x"), y: try args.coordinate("to_y"))
            let ms = min(max(try args.int("duration_ms") ?? 300, 50), 5000)
            try phone.touch(from: from, to: to, hold: 0, move: Double(ms) / 1000)
            return try afterAction(phone, args, "Swiped from (\(from.x), \(from.y)) to (\(to.x), \(to.y)) in \(ms) ms.")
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
                "read_after": readAfterSchema,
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
            return try afterAction(phone, args, "Pressed \(mods)\(name)\(times > 1 ? " ×\(times)" : "").")
        }
    }

    static func typeText(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "type_text",
            title: "Type text",
            description: "Type text into the focused text field on the phone (any language, emoji included). Tap the field first. Doesn't press enter — use press_key for that.",
            inputSchema: MCPSchema.object([
                "text": MCPSchema.string("The text to type"),
                "read_after": readAfterSchema,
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
            return try afterAction(phone, args, msg)
        }
    }
}
