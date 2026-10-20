import Foundation

/// Phone file tools, over the session's mdfs HTTP plane — the same calls the
/// Phone Files window makes, so they work alongside mirroring.
extension MCPTools {
    static func registerFiles(_ c: MCPCatalog, _ phone: MCPPhone) {
        c.register(listFiles(phone))
        c.register(downloadFiles(phone))
        c.register(uploadFiles(phone))
        c.register(createFolder(phone))
        c.register(renameFile(phone))
        c.register(deleteFiles(phone))
    }

    private static let categories = ["recent", "image", "video", "audio", "doc", "file"]

    static func listFiles(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "list_files",
            title: "List phone files",
            description: "List a folder on the phone (\"/\" is the storage root, with shortcuts such as Download and DCIM), or every file of a media category. Each line gives dir/file, modification time, size and the full phone path.",
            inputSchema: MCPSchema.object([
                "path": MCPSchema.string("Phone folder, e.g. /storage/emulated/0/DCIM/Camera (default \"/\")"),
                "category": MCPSchema.enumeration(categories, "List this media category instead of a folder"),
                "offset": MCPSchema.integer("Skip this many entries (default 0)", min: 0),
                "limit": MCPSchema.integer("At most this many entries (default 100)", min: 1, max: 500),
            ]),
            tier: .read
        ) { _, args in
            let offset = max(try args.int("offset") ?? 0, 0)
            let limit = min(max(try args.int("limit") ?? 100, 1), 500)
            let s = try phone.session()
            let entries: [PhoneFile]
            let title: String
            if let category = try args.string("category") {
                guard categories.contains(category) else {
                    throw MCPInvalidParams("category must be one of \(categories.joined(separator: ", "))")
                }
                entries = try decodeListing(ffi("Listing \(category)") { try s.list_category(RustString(category)).toString() }).entries
                title = "Category \(category)"
            } else {
                let dir = phonePath(try args.string("path") ?? "/")
                entries = try listAll(s, dir)
                title = dir
            }
            let page = entries.dropFirst(offset).prefix(limit)
            var lines = ["\(title): \(entries.count) item(s)" + (page.isEmpty ? "." : ", showing \(offset + 1)–\(offset + page.count):")]
            lines += page.map(line)
            if offset + page.count < entries.count {
                lines.append("More: call again with offset \(offset + page.count).")
            }
            return MCPToolResult(text: lines.joined(separator: "\n"))
        }
    }

    static func downloadFiles(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "download_files",
            title: "Download from the phone",
            description: "Copy phone files or folders (exact paths from list_files) to a folder on this Mac. Waits until the transfer finishes and returns the local paths.",
            inputSchema: MCPSchema.object([
                "paths": MCPSchema.array(of: MCPSchema.string("Phone path"), "Phone files or folders, at most 50"),
                "dest_dir": MCPSchema.string("Folder on this Mac (absolute or ~/…; created if missing). Default ~/Downloads/PcsuiteMirror"),
            ], required: ["paths"]),
            tier: .write
        ) { _, args in
            let paths = try args.requiredStringArray("paths").map(phonePath)
            guard paths.count <= 50 else { throw MCPToolError("At most 50 items per call; split the list.") }
            let dest = try macPath(try args.string("dest_dir") ?? SessionController.fileSaveDir)
            do { try FileManager.default.createDirectory(atPath: dest, withIntermediateDirectories: true) }
            catch { throw MCPToolError("Can't create \(dest): \(error.localizedDescription)") }
            let s = try phone.session()
            // The core wants each item's kind (and size, for progress): look them up
            // in their folders' listings, one listing per folder.
            var listings: [String: [PhoneFile]] = [:]
            let items = try paths.map { p -> PhoneFile in
                guard let f = try entry(p, s, &listings) else {
                    throw MCPToolError("Not on the phone: \(p). Use list_files on its folder for the exact path.")
                }
                return f
            }
            let json = MCPJSON.string(items.map { ["path": $0.path, "isDir": $0.isDir, "size": $0.size] as MCPObject })
            let handle = s.start_download(RustString(json), RustString(dest))
            let deadline = Date().addingTimeInterval(3600)
            while true {
                let st = (MCPJSON.parse(Data(handle.status().toString().utf8)) as? MCPObject) ?? [:]
                switch st["state"] as? String {
                case "done":
                    let local = (st["paths"] as? [String]) ?? []
                    return MCPToolResult(text: (["Downloaded \(items.count) item(s) into \(dest):"] + local).joined(separator: "\n"))
                case "failed":
                    throw MCPToolError("Download failed: \((st["error"] as? String) ?? "unknown error")")
                case "cancelled":
                    throw MCPToolError("The download was cancelled.")
                default:
                    break
                }
                if Date() >= deadline {
                    handle.cancel()
                    throw MCPToolError("The download took over an hour and was stopped.")
                }
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
    }

    static func uploadFiles(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "upload_files",
            title: "Upload to the phone",
            description: "Copy files or folders from this Mac to the phone. Waits until the transfer finishes. An existing file on the phone is never overwritten: the new copy gets another name.",
            inputSchema: MCPSchema.object([
                "local_paths": MCPSchema.array(of: MCPSchema.string("Path on this Mac"), "Files or folders on this Mac (absolute or ~/…), at most 100"),
                "phone_dir": MCPSchema.string("Phone folder to put them in, e.g. /storage/emulated/0/Download. Default: the phone's Download/vivo办公套件 folder"),
            ], required: ["local_paths"]),
            tier: .write
        ) { _, args in
            let locals = try args.requiredStringArray("local_paths").map(macPath)
            guard locals.count <= 100 else { throw MCPToolError("At most 100 items per call; split the list.") }
            for p in locals where !FileManager.default.fileExists(atPath: p) {
                throw MCPToolError("No such file on this Mac: \(p)")
            }
            var dir = try args.string("phone_dir").map(phonePath) ?? ""
            if dir == "/" { dir = BrowserPlace.storagePrefix + "/" }
            let s = try phone.session()
            let vec = RustVec<RustString>()
            locals.forEach { vec.push(value: RustString($0)) }
            let landed = try ffi("Upload") { try s.push_files(vec, RustString(dir)).toString() }
            return MCPToolResult(text: "Uploaded \(locals.count) item(s) to \(landed) on the phone.")
        }
    }

    static func createFolder(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "create_folder",
            title: "New phone folder",
            description: "Create a folder on the phone. Fails if the name is taken.",
            inputSchema: MCPSchema.object([
                "parent": MCPSchema.string("Phone folder to create it in (\"/\" = the storage root)"),
                "name": MCPSchema.string("Name of the new folder"),
            ], required: ["parent", "name"]),
            tier: .write
        ) { _, args in
            var parent = phonePath(try args.requiredString("parent"))
            if parent == "/" { parent = BrowserPlace.storagePrefix + "/" }   // as the file browser passes it
            let name = try fileName(try args.requiredString("name"))
            let s = try phone.session()
            let made = try ffi("Creating the folder") { try s.create_directory(RustString(parent), RustString(name)).toString() }
            return MCPToolResult(text: "Created \(made).")
        }
    }

    static func renameFile(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "rename_file",
            title: "Rename a phone file",
            description: "Rename a file or folder on the phone, in place. Only available while the user allows file changes in PcsuiteMirror › Settings › Agent.",
            inputSchema: MCPSchema.object([
                "path": MCPSchema.string("The file or folder's phone path"),
                "new_name": MCPSchema.string("The new name (a name, not a path)"),
            ], required: ["path", "new_name"]),
            tier: .delete
        ) { _, args in
            let path = try changeablePath(try args.requiredString("path"))
            let name = try fileName(try args.requiredString("new_name"))
            let s = try phone.session()
            let renamed = try ffi("Renaming") { try s.rename_path(RustString(path), RustString(name)).toString() }
            return MCPToolResult(text: "Renamed to \(renamed).")
        }
    }

    static func deleteFiles(_ phone: MCPPhone) -> MCPTool {
        MCPTool(
            name: "delete_files",
            title: "Delete phone files",
            description: "Delete files or folders (with everything inside) on the phone. This can't be undone from here. Only available while the user allows file changes in PcsuiteMirror › Settings › Agent.",
            inputSchema: MCPSchema.object([
                "paths": MCPSchema.array(of: MCPSchema.string("Phone path"), "Files or folders to delete, at most 100"),
            ], required: ["paths"]),
            tier: .delete
        ) { _, args in
            let paths = try args.requiredStringArray("paths").map(changeablePath)
            guard paths.count <= 100 else { throw MCPToolError("At most 100 items per call.") }
            let s = try phone.session()
            let vec = RustVec<RustString>()
            paths.forEach { vec.push(value: RustString($0)) }
            let json = try ffi("Deleting") { try s.delete_paths(vec).toString() }
            let result = (MCPJSON.parse(Data(json.utf8)) as? MCPObject) ?? [:]
            let deleted = (result["deleted"] as? NSNumber)?.intValue ?? paths.count
            if deleted < paths.count {
                throw MCPToolError("Deleted \(deleted) of \(paths.count); the phone refused the rest. List the folder to see what is left.")
            }
            return MCPToolResult(text: "Deleted \(deleted) item(s).")
        }
    }

    // MARK: - Helpers

    private struct Listing: Decodable {
        let total: UInt64
        let entries: [PhoneFile]
    }

    private static func decodeListing(_ json: String) throws -> Listing {
        do { return try JSONDecoder().decode(Listing.self, from: Data(json.utf8)) }
        catch { throw MCPToolError("The phone's listing couldn't be read.") }
    }

    /// Every page of one phone folder.
    private static func listAll(_ s: PcSession, _ dir: String) throws -> [PhoneFile] {
        var rows: [PhoneFile] = []
        var page: UInt32 = 0
        while page < 200 {
            let l = try decodeListing(ffi("Listing \(dir)") { try s.list_dir(RustString(dir), page, 500).toString() })
            rows += l.entries
            page += 1
            if l.entries.isEmpty || UInt64(rows.count) >= l.total { break }
        }
        return rows
    }

    /// The listing entry for one phone path, from its folder's listing.
    private static func entry(_ path: String, _ s: PcSession, _ listings: inout [String: [PhoneFile]]) throws -> PhoneFile? {
        let parent = (path as NSString).deletingLastPathComponent
        // The storage root's own entries list under "/" (with its shortcuts).
        for dir in parent == BrowserPlace.storagePrefix ? [parent, "/"] : [parent] {
            if listings[dir] == nil { listings[dir] = (try? listAll(s, dir)) ?? [] }
            if let hit = listings[dir]?.first(where: { $0.path == path }) { return hit }
        }
        return nil
    }

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        // POSIX, or the user's 12-hour setting rewrites HH into "3:39 PM".
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    /// `dir  2026-10-18 14:02  /storage/emulated/0/DCIM/Camera` /
    /// `file 2026-10-18 14:02  2.3 MB  /storage/…/IMG_1.jpg`, plus the display
    /// name when it isn't the path's last part (the root's shortcuts).
    private static func line(_ f: PhoneFile) -> String {
        let date = f.date > 0 ? dateFormat.string(from: Date(timeIntervalSince1970: Double(f.date) / 1000)) : "—"
        var s = "\(f.isDir ? "dir " : "file") \(date)  "
        if !f.isDir { s += ByteCountFormatter.string(fromByteCount: Int64(clamping: f.size), countStyle: .file) + "  " }
        s += f.path
        if !f.name.isEmpty, f.name != (f.path as NSString).lastPathComponent { s += "  (\(f.name))" }
        return s
    }

    /// A phone path as the listings spell it: trimmed, no trailing slash.
    private static func phonePath(_ raw: String) -> String {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p.isEmpty ? "/" : p
    }

    /// A path that may be renamed or deleted: inside the storage, not the storage itself.
    private static func changeablePath(_ raw: String) throws -> String {
        let p = phonePath(raw)
        guard p.hasPrefix(BrowserPlace.storagePrefix + "/"), p.count > BrowserPlace.storagePrefix.count + 1 else {
            throw MCPToolError("Won't change \(p): only files and folders inside \(BrowserPlace.storagePrefix) can be renamed or deleted.")
        }
        return p
    }

    /// An absolute path on this Mac (`~` expanded).
    private static func macPath(_ raw: String) throws -> String {
        let p = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard p.hasPrefix("/") else { throw MCPToolError("\(raw) isn't an absolute path on this Mac; start it with / or ~/.") }
        return p
    }

    /// A single file name: no separators, not `.` or `..`.
    private static func fileName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
            throw MCPToolError("\"\(raw)\" can't be a file name (no slashes, not . or ..).")
        }
        return name
    }
}
