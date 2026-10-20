import CoreGraphics
import Foundation

/// adb tools: what adb can do that the mirror protocol can't — read the
/// screen's element tree, start an app by package name, list packages. They
/// need the phone on a USB cable, though the session itself may be on Wi-Fi
/// (see `MCPPhone.adbSerial`).
extension MCPTools {
    static func registerADB(_ c: MCPCatalog, _ phone: MCPPhone) {
        c.register(uiTree(phone))
        c.register(launchApp(phone))
        c.register(listApps(phone))
    }

    static func uiTree(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "ui_tree",
            title: "On-screen elements (USB)",
            description: "Needs the phone plugged in by USB (adb). The elements on the phone's screen right now — kind, text, description, resource id, state — each with its tap position in screenshot coordinates, icon-only buttons included (by their description). Takes a second or two; read_screen is faster when text is enough.",
            inputSchema: MCPSchema.object([
                "include_all": MCPSchema.boolean("Also list layout containers that have no text and no action (default false)"),
            ]),
            tier: .read
        ) { _, args in
            let serial = try phone.adbSerial("ui_tree")
            let all = try args.bool("include_all", default: false)
            let nodes = UIDump.parse(try UIDump.capture(serial))
            guard let root = nodes.first(where: { $0.bounds.width > 0 && $0.bounds.height > 0 }) else {
                throw MCPToolError("The screen dump came back empty; the phone may be on a secure screen. Take a screenshot instead.")
            }
            let screen = CGSize(width: root.bounds.maxX, height: root.bounds.maxY)
            // The picture's space when it has the dump's shape; after a rotation the
            // stream can lag behind, and then the dump's own size is the truth.
            var space = ScreenSpace(video: screen)
            if let live = try phone.liveSpace(),
               abs(Double(live.width) / Double(live.height) - screen.width / screen.height) < 0.02 {
                space = live
            }
            let fx = Double(space.width) / screen.width, fy = Double(space.height) / screen.height

            // Without include_all, a row of a list is one line: the tappable element,
            // labelled by what it says or else by the text inside it — and that text
            // isn't listed again on its own. (A list row otherwise comes out as a
            // container, a described group and each of its labels: four lines.)
            // An element covering most of the screen is a layout, not a row.
            let rowArea = screen.width * screen.height * 0.4
            var lines: [String] = []
            for (i, n) in nodes.enumerated() where n.bounds.width > 0 && n.bounds.height > 0 {
                var label = n.label
                if !all {
                    if n.tappable, label.isEmpty {
                        var parts: [String] = []
                        for j in UIDump.descendants(of: i, in: nodes) where !nodes[j].label.isEmpty {
                            let l = nodes[j].label
                            if !parts.contains(where: { $0.contains(l) }) { parts.append(l) }
                            if parts.count == 3 { break }
                        }
                        label = parts.joined(separator: " · ")
                    } else if !n.actionable {
                        guard !label.isEmpty, !UIDump.insideRow(i, in: nodes, rowArea: rowArea) else { continue }
                    }
                }
                let cx = Int((n.bounds.midX * fx).rounded()), cy = Int((n.bounds.midY * fy).rounded())
                guard (0..<space.width).contains(cx), (0..<space.height).contains(cy) else { continue }   // off screen
                var s = "- \(n.kind)"
                if all, !n.text.isEmpty, !n.desc.isEmpty, n.desc != n.text {
                    s += " \"\(clip(n.text))\" desc \"\(clip(n.desc))\""
                } else if !label.isEmpty {
                    s += " \"\(clip(label))\""
                }
                if all, !n.resourceID.isEmpty { s += " id \(n.resourceID)" }
                s += " at (\(cx), \(cy))"
                if n.scrollable {
                    s += " box (\(Int(n.bounds.minX * fx)), \(Int(n.bounds.minY * fy)))–(\(Int(n.bounds.maxX * fx)), \(Int(n.bounds.maxY * fy)))"
                }
                if !n.flags.isEmpty { s += " [\(n.flags.joined(separator: ", "))]" }
                lines.append(s)
            }
            let limit = 300
            let shown = lines.prefix(limit)
            var head = "Screen \(space.label) in screenshot coordinates"
            if let pkg = nodes.first(where: { !$0.package.isEmpty })?.package { head += "; app \(pkg)" }
            head += ". \(lines.count) element(s)" + (lines.count > limit ? ", first \(limit) shown:" : ":")
            return MCPToolResult(text: ([head] + shown).joined(separator: "\n"))
        }
    }

    /// An Android package name — and nothing a device shell would read as more
    /// than one word.
    private static let packagePattern = try! NSRegularExpression(pattern: "^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z0-9_]+)+$")

    static func launchApp(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "launch_app",
            title: "Start an app (USB)",
            description: "Needs the phone plugged in by USB (adb). Start an app by its package name (e.g. com.tencent.mm), as if its icon were tapped. list_apps finds package names.",
            inputSchema: MCPSchema.object([
                "package": MCPSchema.string("Android package name"),
                "read_after": readAfterSchema,
            ], required: ["package"]),
            tier: .act
        ) { _, args in
            let pkg = try args.requiredString("package").trimmingCharacters(in: .whitespaces)
            guard packagePattern.firstMatch(in: pkg, range: NSRange(pkg.startIndex..., in: pkg)) != nil else {
                throw MCPInvalidParams("'\(pkg)' isn't a package name (like com.example.app)")
            }
            let serial = try phone.adbSerial("launch_app")
            let out: String
            do {
                out = try ADB.shell(serial, ["monkey", "-p", pkg, "-c", "android.intent.category.LAUNCHER", "1"])
            } catch let e as MCPToolError where e.message.contains("No activities") {
                throw MCPToolError("\(pkg) has nothing to start: it isn't installed, or has no launcher icon. list_apps shows what is installed.")
            }
            if out.contains("No activities") || out.contains("aborted") {
                throw MCPToolError("\(pkg) has nothing to start: it isn't installed, or has no launcher icon. list_apps shows what is installed.")
            }
            return try afterAction(phone, args, "Started \(pkg).")
        }
    }

    static func listApps(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "list_apps",
            title: "Installed apps (USB)",
            description: "Needs the phone plugged in by USB (adb). Package names of the apps installed on the phone (names only — Android doesn't list app titles here). Without include_system, only apps the user installed.",
            inputSchema: MCPSchema.object([
                "filter": MCPSchema.string("Only packages containing this text, e.g. \"tencent\""),
                "include_system": MCPSchema.boolean("Include preinstalled system packages (default false)"),
            ]),
            tier: .read
        ) { _, args in
            let serial = try phone.adbSerial("list_apps")
            let filter = (try args.string("filter"))?.trimmingCharacters(in: .whitespaces) ?? ""
            let system = try args.bool("include_system", default: false)
            let out = try ADB.shell(serial, ["pm", "list", "packages"] + (system ? [] : ["-3"]))
            let pkgs = out.split(separator: "\n")
                .compactMap { $0.hasPrefix("package:") ? String($0.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines) : nil }
                .filter { filter.isEmpty || $0.localizedCaseInsensitiveContains(filter) }
                .sorted()
            let head = "\(pkgs.count) package(s)" + (filter.isEmpty ? "" : " matching \"\(filter)\"") + (pkgs.isEmpty ? "." : ":")
            return MCPToolResult(text: ([head] + pkgs).joined(separator: "\n"))
        }
    }

    private static func clip(_ s: String, _ max: Int = 80) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > max ? String(one.prefix(max)) + "…" : one
    }
}

/// `uiautomator dump`: capture and parse.
enum UIDump {
    struct Node {
        var kind: String
        var text: String
        var desc: String
        var resourceID: String
        var package: String
        var bounds: CGRect
        var clickable: Bool
        var longClickable: Bool
        var scrollable: Bool
        var editable: Bool
        var checkable: Bool
        var checked: Bool
        var selected: Bool
        var focused: Bool
        var enabled: Bool
        var password: Bool
        /// Index of the enclosing node in the dump; nil for the root.
        var parent: Int?

        /// What it says: its text, else its description.
        var label: String { text.isEmpty ? desc : text }
        /// Tapping it does something: the line a row of a list is reduced to.
        var tappable: Bool { clickable || longClickable }
        var actionable: Bool { tappable || scrollable || editable || checkable }

        var flags: [String] {
            var f: [String] = []
            if clickable { f.append("clickable") }
            if longClickable { f.append("long-clickable") }
            if scrollable { f.append("scrollable") }
            if editable { f.append("text field") }
            if password { f.append("password") }
            if checkable { f.append(checked ? "checked" : "unchecked") }
            if selected { f.append("selected") }
            if focused { f.append("focused") }
            if !enabled { f.append("disabled") }
            return f
        }
    }

    private static let remote = "/data/local/tmp/pcsuite-ui.xml"

    /// Dump to a file on the phone and read it back. uiautomator refuses while
    /// the screen is still animating ("could not get idle state"), so once more
    /// after a pause.
    static func capture(_ serial: String) throws -> String {
        var last = ""
        for attempt in 0..<2 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.8) }
            do {
                let out = try ADB.shell(serial, ["uiautomator", "dump", remote], timeout: 25)
                guard out.contains("dumped to") else { last = out.trimmingCharacters(in: .whitespacesAndNewlines); continue }
                let xml = try ADB.execOut(serial, ["cat", remote])
                _ = try? ADB.shell(serial, ["rm", "-f", remote])
                return xml
            } catch let e as MCPToolError {
                last = e.message
            }
        }
        throw MCPToolError("uiautomator couldn't read the screen (\(last)). Take a screenshot instead.")
    }

    static func parse(_ xml: String) -> [Node] {
        let collector = Collector()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = collector
        parser.parse()
        return collector.nodes
    }

    /// Whether node `index` sits inside a tappable element of row size — whose
    /// own line already carries its text.
    static func insideRow(_ index: Int, in nodes: [Node], rowArea: Double) -> Bool {
        var p = nodes[index].parent
        while let q = p {
            if nodes[q].tappable, nodes[q].bounds.width * nodes[q].bounds.height < rowArea { return true }
            p = nodes[q].parent
        }
        return false
    }

    /// The indices of `index`'s descendants. The dump is in document order, so
    /// they are the run of nodes right after it.
    static func descendants(of index: Int, in nodes: [Node]) -> [Int] {
        var out: [Int] = []
        var j = index + 1
        while j < nodes.count {
            var p = nodes[j].parent
            while let q = p, q > index { p = nodes[q].parent }
            guard p == index else { break }
            out.append(j)
            j += 1
        }
        return out
    }

    private final class Collector: NSObject, XMLParserDelegate {
        var nodes: [Node] = []
        private var open: [Int] = []   // the nodes enclosing the parser's position

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            if elementName == "node", !open.isEmpty { open.removeLast() }
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes a: [String: String] = [:]) {
            guard elementName == "node" else { return }
            let cls = a["class"] ?? ""
            let rid = a["resource-id"] ?? ""
            open.append(nodes.count)
            nodes.append(Node(
                kind: cls.split(separator: ".").last.map(String.init) ?? "View",
                text: a["text"] ?? "",
                desc: a["content-desc"] ?? "",
                resourceID: rid.split(separator: "/").last.map(String.init) ?? rid,
                package: a["package"] ?? "",
                bounds: Self.bounds(a["bounds"] ?? ""),
                clickable: a["clickable"] == "true",
                longClickable: a["long-clickable"] == "true",
                scrollable: a["scrollable"] == "true",
                editable: cls.contains("EditText"),
                checkable: a["checkable"] == "true",
                checked: a["checked"] == "true",
                selected: a["selected"] == "true",
                focused: a["focused"] == "true",
                enabled: a["enabled"] != "false",
                password: a["password"] == "true",
                parent: open.dropLast().last))
        }

        /// "[x1,y1][x2,y2]" → a rect in device pixels.
        static func bounds(_ s: String) -> CGRect {
            let n = s.split(whereSeparator: { !$0.isNumber && $0 != "-" }).compactMap { Double($0) }
            guard n.count == 4 else { return .zero }
            return CGRect(x: n[0], y: n[1], width: max(0, n[2] - n[0]), height: max(0, n[3] - n[1]))
        }
    }
}
