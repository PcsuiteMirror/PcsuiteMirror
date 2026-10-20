import CoreGraphics
import Foundation

/// USB-only tools: what adb can do that the mirror protocol can't — read the
/// screen's element tree, start an app by package name, list packages.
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
            description: "USB only. The elements on the phone's screen right now — kind, text, description, resource id, state — each with its tap position in screenshot coordinates. More precise than reading positions off a screenshot; use it to find what to tap. Takes a second or two.",
            inputSchema: MCPSchema.object([
                "include_all": MCPSchema.boolean("Also list layout containers that have no text and no action (default false)"),
            ]),
            tier: .read
        ) { _, args in
            try phone.requireUSB("ui_tree")
            let all = try args.bool("include_all", default: false)
            let nodes = UIDump.parse(try UIDump.capture())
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

            var lines: [String] = []
            for n in nodes where n.bounds.width > 0 && n.bounds.height > 0 && (all || n.isInteresting) {
                let cx = Int((n.bounds.midX * fx).rounded()), cy = Int((n.bounds.midY * fy).rounded())
                guard (0..<space.width).contains(cx), (0..<space.height).contains(cy) else { continue }   // off screen
                var s = "- \(n.kind)"
                if !n.text.isEmpty { s += " \"\(clip(n.text))\"" }
                if !n.desc.isEmpty, n.desc != n.text { s += " desc \"\(clip(n.desc))\"" }
                if !n.resourceID.isEmpty { s += " id \(n.resourceID)" }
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
            description: "USB only. Start an app by its package name (e.g. com.tencent.mm), as if its icon were tapped. list_apps finds package names.",
            inputSchema: MCPSchema.object([
                "package": MCPSchema.string("Android package name"),
            ], required: ["package"]),
            tier: .act
        ) { _, args in
            let pkg = try args.requiredString("package").trimmingCharacters(in: .whitespaces)
            guard packagePattern.firstMatch(in: pkg, range: NSRange(pkg.startIndex..., in: pkg)) != nil else {
                throw MCPInvalidParams("'\(pkg)' isn't a package name (like com.example.app)")
            }
            try phone.requireUSB("launch_app")
            let out: String
            do {
                out = try ADB.shell(["monkey", "-p", pkg, "-c", "android.intent.category.LAUNCHER", "1"])
            } catch let e as MCPToolError where e.message.contains("No activities") {
                throw MCPToolError("\(pkg) has nothing to start: it isn't installed, or has no launcher icon. list_apps shows what is installed.")
            }
            if out.contains("No activities") || out.contains("aborted") {
                throw MCPToolError("\(pkg) has nothing to start: it isn't installed, or has no launcher icon. list_apps shows what is installed.")
            }
            return MCPToolResult(text: "Started \(pkg). Take a screenshot to see it.")
        }
    }

    static func listApps(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "list_apps",
            title: "Installed apps (USB)",
            description: "USB only. Package names of the apps installed on the phone (names only — Android doesn't list app titles here). Without include_system, only apps the user installed.",
            inputSchema: MCPSchema.object([
                "filter": MCPSchema.string("Only packages containing this text, e.g. \"tencent\""),
                "include_system": MCPSchema.boolean("Include preinstalled system packages (default false)"),
            ]),
            tier: .read
        ) { _, args in
            try phone.requireUSB("list_apps")
            let filter = (try args.string("filter"))?.trimmingCharacters(in: .whitespaces) ?? ""
            let system = try args.bool("include_system", default: false)
            let out = try ADB.shell(["pm", "list", "packages"] + (system ? [] : ["-3"]))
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

        /// Worth a line without include_all: it says something or does something.
        var isInteresting: Bool {
            !text.isEmpty || !desc.isEmpty || clickable || longClickable || scrollable || editable || checkable
        }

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
    static func capture() throws -> String {
        var last = ""
        for attempt in 0..<2 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.8) }
            do {
                let out = try ADB.shell(["uiautomator", "dump", remote], timeout: 25)
                guard out.contains("dumped to") else { last = out.trimmingCharacters(in: .whitespacesAndNewlines); continue }
                let xml = try ADB.execOut(["cat", remote])
                _ = try? ADB.shell(["rm", "-f", remote])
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

    private final class Collector: NSObject, XMLParserDelegate {
        var nodes: [Node] = []

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes a: [String: String] = [:]) {
            guard elementName == "node" else { return }
            let cls = a["class"] ?? ""
            let rid = a["resource-id"] ?? ""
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
                password: a["password"] == "true"))
        }

        /// "[x1,y1][x2,y2]" → a rect in device pixels.
        static func bounds(_ s: String) -> CGRect {
            let n = s.split(whereSeparator: { !$0.isNumber && $0 != "-" }).compactMap { Double($0) }
            guard n.count == 4 else { return .zero }
            return CGRect(x: n[0], y: n[1], width: max(0, n[2] - n[0]), height: max(0, n[3] - n[1]))
        }
    }
}
