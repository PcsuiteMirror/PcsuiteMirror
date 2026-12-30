import SwiftUI
import AppKit
import CryptoKit
import UniformTypeIdentifiers

// Phone file browsing rides the session's mdfs HTTP plane (pcsuite-core mdfs.rs).
// FileBrowserModel handles listings and phone-side file operations; all download
// and upload queue state lives in AppModel.transfers so closing or navigating
// away from the window never hides an active transfer.

struct PhoneFile: Identifiable, Hashable, Decodable {
    let name: String
    let path: String
    let size: UInt64
    let isDir: Bool
    let mime: String
    let date: Int64
    let duration: Int64

    var id: String { path }
    var displayName: String { name.isEmpty ? (path as NSString).lastPathComponent : name }
    var ext: String { (displayName as NSString).pathExtension.lowercased() }
    var type: UTType {
        if isDir { return .folder }
        return UTType(filenameExtension: ext) ?? .data
    }
    var hasThumbnail: Bool { !isDir && (type.conforms(to: .image) || type.conforms(to: .movie)) }
}

private struct PhoneListing: Decodable {
    let total: UInt64
    let entries: [PhoneFile]
}

struct PhoneAlbum: Hashable, Decodable, Identifiable {
    let keyId: String
    let name: String
    let count: UInt64
    let bucketIds: [String]
    let cover: String

    var id: String { keyId }
}

enum BrowserPlace: Hashable {
    case folder(String)
    case category(String)
    case album(PhoneAlbum)

    static let storageRoot = "/"
    static let storagePrefix = "/storage/emulated/0"

    var uploadDir: String? {
        guard case .folder(let dir) = self else { return nil }
        return dir == Self.storageRoot ? Self.storagePrefix + "/" : dir
    }
}

struct SidebarItem: Identifiable {
    let place: BrowserPlace
    let title: String
    let symbol: String
    var id: BrowserPlace { place }
}

let locationItems = [
    SidebarItem(place: .folder(BrowserPlace.storageRoot), title: L("Phone Storage"), symbol: "internaldrive"),
    SidebarItem(place: .folder(BrowserPlace.storagePrefix + "/DCIM/Camera"), title: L("Camera"), symbol: "camera"),
    SidebarItem(place: .folder(BrowserPlace.storagePrefix + "/Download"), title: L("Downloads"), symbol: "arrow.down.circle"),
]

let categoryItems = [
    SidebarItem(place: .category("recent"), title: L("Recent"), symbol: "clock"),
    SidebarItem(place: .category("image"), title: L("Photos"), symbol: "photo"),
    SidebarItem(place: .category("video"), title: L("Videos"), symbol: "film"),
    SidebarItem(place: .category("audio"), title: L("Audio"), symbol: "waveform"),
    SidebarItem(place: .category("doc"), title: L("Documents"), symbol: "doc.text"),
]

// MARK: - Model

final class FileBrowserModel: ObservableObject {
    let app: AppModel

    @Published private(set) var place: BrowserPlace = .folder(BrowserPlace.storageRoot)
    @Published private(set) var files: [PhoneFile] = []
    @Published private(set) var albums: [PhoneAlbum] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?

    private var backStack: [BrowserPlace] = []
    private var forwardStack: [BrowserPlace] = []
    private var loadGen = 0

    let thumbnails: ThumbnailStore

    init(app: AppModel) {
        self.app = app
        self.thumbnails = ThumbnailStore(session: { [weak app] in app?.fileSession() })
        purgeOldScratch()
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var isFolderView: Bool { place.uploadDir != nil }

    func go(_ to: BrowserPlace) {
        guard to != place else { return }
        backStack.append(place)
        forwardStack.removeAll()
        place = to
        reload()
    }

    func selectPlace(_ to: BrowserPlace) {
        guard to != place else { reload(); return }
        backStack.removeAll()
        forwardStack.removeAll()
        place = to
        reload()
    }

    func goBack() {
        guard let prev = backStack.popLast() else { return }
        forwardStack.append(place)
        place = prev
        reload()
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(place)
        place = next
        reload()
    }

    func open(_ file: PhoneFile) {
        if file.isDir { go(.folder(file.path)) } else { downloadAndOpen([file]) }
    }

    func reload() {
        loadGen += 1
        let gen = loadGen
        let place = self.place
        guard let session = app.fileSession() else {
            files = []
            error = nil
            loading = false
            return
        }
        loading = true
        error = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Self.fetch(place, session: session) }
            DispatchQueue.main.async {
                guard let self, self.loadGen == gen else { return }
                self.loading = false
                switch result {
                case .success(let rows): self.files = rows
                case .failure(let e):
                    self.files = []
                    self.error = ffiMessage(e)
                }
            }
        }
    }


    func reloadAlbums() {
        guard let session = app.fileSession() else {
            albums = []
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let json = try session.list_albums().toString()
                let list = try JSONDecoder().decode([PhoneAlbum].self, from: Data(json.utf8))
                DispatchQueue.main.async { self?.albums = list }
            } catch {
                log("file browser: albums: \(ffiMessage(error))")
            }
        }
    }

    private static let pageSize: UInt32 = 500

    private static func fetch(_ place: BrowserPlace, session: PcSession) throws -> [PhoneFile] {
        switch place {
        case .category(let kind):
            return try decode(session.list_category(RustString(kind)).toString()).entries
        case .album(let album):
            let ids = RustVec<RustString>()
            album.bucketIds.forEach { ids.push(value: RustString($0)) }
            return try decode(session.list_album(RustString(album.keyId), ids).toString()).entries
        case .folder(let dir):
            var rows: [PhoneFile] = []
            var page: UInt32 = 0
            while true {
                let listing = try decode(session.list_dir(RustString(dir), page, pageSize).toString())
                rows += listing.entries
                page += 1
                if listing.entries.isEmpty || UInt64(rows.count) >= listing.total { break }
            }
            if dir == BrowserPlace.storageRoot {
                let virtualShortcuts = [
                    BrowserPlace.storagePrefix + "/我的文档",
                    BrowserPlace.storagePrefix + "/下载",
                    BrowserPlace.storagePrefix + "/音乐",
                ]
                rows.removeAll { virtualShortcuts.contains($0.path) }
            }
            return rows
        }
    }

    private static func decode(_ json: String) throws -> PhoneListing {
        try JSONDecoder().decode(PhoneListing.self, from: Data(json.utf8))
    }

    var breadcrumbs: [(title: String, place: BrowserPlace)] {
        switch place {
        case .category(let kind):
            let title = categoryItems.first { $0.place == .category(kind) }?.title ?? kind
            return [(title, place)]
        case .album(let album):
            return [(album.name, place)]
        case .folder(let dir):
            let rootCrumb: (title: String, place: BrowserPlace) = (L("Phone Storage"), .folder(BrowserPlace.storageRoot))
            if dir == BrowserPlace.storageRoot || dir == BrowserPlace.storagePrefix {
                return [rootCrumb]
            }
            var crumbs: [(title: String, place: BrowserPlace)] = [rootCrumb]
            var base = ""
            var rest = dir
            if dir.hasPrefix(BrowserPlace.storagePrefix + "/") {
                base = BrowserPlace.storagePrefix
                rest = String(dir.dropFirst(base.count))
            }
            for part in rest.split(separator: "/") {
                base += "/" + part
                crumbs.append((String(part), .folder(base)))
            }
            return crumbs
        }
    }

    // MARK: Downloads

    var defaultDownloadDir: URL {
        if let p = UserDefaults.standard.string(forKey: Self.lastDownloadDirKey) {
            return URL(fileURLWithPath: p)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
    }

    func downloadToFolder(_ files: [PhoneFile]) {
        guard !files.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L("Download")
        panel.message = String(format: L("Download %lld item(s) from the phone to:"), files.count)
        panel.directoryURL = defaultDownloadDir
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        UserDefaults.standard.set(dir.path, forKey: Self.lastDownloadDirKey)
        app.transfers.startDownload(files, into: dir, action: .save, origin: .fileBrowser)
    }

    func downloadAndOpen(_ files: [PhoneFile]) {
        guard !files.isEmpty else { return }
        let dir = defaultDownloadDir
        app.transfers.startDownload(files, into: dir, action: .open, origin: .fileBrowser)
    }

    func copyToPasteboard(_ files: [PhoneFile]) {
        guard !files.isEmpty else { return }
        app.transfers.startDownload(files, into: Self.newScratchDir(), action: .pasteboard, origin: .copyToFinder)
    }

    func dragProvider(_ file: PhoneFile) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = file.displayName
        provider.registerFileRepresentation(forTypeIdentifier: file.type.identifier,
                                            fileOptions: [],
                                            visibility: .all) { [weak self] completion in
            let progress = Progress(totalUnitCount: Int64(max(file.size, 1)))
            DispatchQueue.main.async {
                guard let self else {
                    completion(nil, false, FileBrowserError(L("The file browser was closed.")))
                    return
                }
                let dir = Self.newScratchDir()
                self.app.transfers.startDownload(
                    [file], into: dir,
                    action: .drag(progress, { url, err in completion(url, false, err) }),
                    origin: .dragToFinder
                )
            }
            return progress
        }
        return provider
    }

    // MARK: Phone-side changes

    private func change(_ what: String, _ body: @escaping (PcSession) throws -> Void) {
        guard let session = app.fileSession() else {
            error = L("Phone not connected.")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var failure: String?
            do { try body(session) } catch { failure = ffiMessage(error) }
            DispatchQueue.main.async {
                guard let self else { return }
                if let failure {
                    log("file browser: \(what) failed: \(failure)")
                    self.error = failure.contains("already exists")
                        ? L("An item with that name already exists.")
                        : String(format: L("%@ failed: %@"), what, failure)
                }
                self.reload()
            }
        }
    }

    func createFolder(named name: String) {
        guard let parent = place.uploadDir, let name = Self.validName(name) else { return }
        change(L("New Folder")) { _ = try $0.create_directory(RustString(parent), RustString(name)) }
    }

    func rename(_ file: PhoneFile, to newName: String) {
        guard let name = Self.validName(newName), name != file.displayName else { return }
        change(L("Rename")) { _ = try $0.rename_path(RustString(file.path), RustString(name)) }
    }

    func delete(_ files: [PhoneFile]) {
        guard !files.isEmpty else { return }
        change(L("Delete")) { session in
            let paths = RustVec<RustString>()
            files.forEach { paths.push(value: RustString($0.path)) }
            let json = try session.delete_paths(paths).toString()
            let result = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
            let deleted = (result?["deleted"] as? NSNumber)?.intValue ?? files.count
            if deleted < files.count {
                throw FileBrowserError(String(format: L("%lld of %lld items could not be deleted."),
                                              files.count - deleted, files.count))
            }
        }
    }

    private static func validName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        return name
    }

    // MARK: Uploads

    func upload(_ urls: [URL], origin: TransferOrigin = .dragDrop) {
        guard let dir = place.uploadDir, !urls.isEmpty else { return }
        app.pushFiles(urls, phoneDir: dir, origin: origin)
    }

    func pickAndUpload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = L("Upload")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        upload(panel.urls, origin: .fileBrowser)
    }

    private static let lastDownloadDirKey = "fileBrowser.downloadDir"

    private static var scratchRoot: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "PcsuiteMirror")
            .appendingPathComponent("PhoneFiles", isDirectory: true)
    }

    private static func newScratchDir() -> URL {
        scratchRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func purgeOldScratch() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-86_400)
        guard let dirs = try? fm.contentsOfDirectory(at: Self.scratchRoot, includingPropertiesForKeys: [.creationDateKey]) else { return }
        for d in dirs {
            let created = (try? d.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if created < cutoff { try? fm.removeItem(at: d) }
        }
    }
}

struct FileBrowserError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Thumbnails

final class ThumbnailStore: ObservableObject {
    @Published private(set) var images: [String: NSImage] = [:]

    private let session: () -> PcSession?
    private var pending: [PhoneFile] = []
    private var requested: Set<String> = []
    private var flushScheduled = false
    private let queue = DispatchQueue(label: "com.pcsuite.thumbnails")
    private static let batchSize = 40

    private static var cacheDir: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "PcsuiteMirror")
            .appendingPathComponent("PhoneThumbnails", isDirectory: true)
    }

    init(session: @escaping () -> PcSession?) {
        self.session = session
    }

    func request(_ file: PhoneFile) {
        guard file.hasThumbnail, !requested.contains(file.path) else { return }
        requested.insert(file.path)
        pending.append(file)
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.flush() }
    }

    private func flush() {
        flushScheduled = false
        let batch = pending
        pending.removeAll()
        let s = session()
        queue.async { [weak self] in self?.load(batch, session: s) }
    }

    private static func key(_ f: PhoneFile) -> String {
        let digest = SHA256.hash(data: Data("\(f.path)|\(f.size)|\(f.date)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func load(_ batch: [PhoneFile], session: PcSession?) {
        let fm = FileManager.default
        var found: [String: NSImage] = [:]
        var missing: [PhoneFile] = []
        for f in batch {
            let file = Self.cacheDir.appendingPathComponent(Self.key(f) + ".jpg")
            if let img = NSImage(contentsOf: file) {
                found[f.path] = img
            } else if !fm.fileExists(atPath: file.appendingPathExtension("none").path) {
                missing.append(f)
            }
        }
        publish(found)
        guard !missing.isEmpty, let s = session else {
            DispatchQueue.main.async { [weak self] in
                missing.forEach { self?.requested.remove($0.path) }
            }
            return
        }
        try? fm.createDirectory(at: Self.cacheDir, withIntermediateDirectories: true)
        for start in stride(from: 0, to: missing.count, by: Self.batchSize) {
            let chunk = Array(missing[start..<min(start + Self.batchSize, missing.count)])
            let paths = RustVec<RustString>()
            let outs = RustVec<RustString>()
            let files = chunk.map { Self.cacheDir.appendingPathComponent(Self.key($0) + ".jpg") }
            for (f, out) in zip(chunk, files) {
                paths.push(value: RustString(f.path))
                outs.push(value: RustString(out.path))
            }
            do {
                _ = try s.fetch_thumbnails(paths, outs)
            } catch {
                log("thumbnails: \(ffiMessage(error))")
                DispatchQueue.main.async { [weak self] in
                    chunk.forEach { self?.requested.remove($0.path) }
                }
                continue
            }
            var got: [String: NSImage] = [:]
            for (f, out) in zip(chunk, files) {
                if let img = NSImage(contentsOf: out) {
                    got[f.path] = img
                } else {
                    fm.createFile(atPath: out.appendingPathExtension("none").path, contents: nil)
                }
            }
            publish(got)
        }
    }

    private func publish(_ imgs: [String: NSImage]) {
        guard !imgs.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            self?.images.merge(imgs) { _, new in new }
        }
    }
}

// MARK: - File browser content (embedded in MainWindowView)

struct FileBrowserContentView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var model: FileBrowserModel
    @Binding var showTransferPanel: Bool

    private enum SortField { case name, size, date }

    @State private var selection = Set<PhoneFile.ID>()
    @State private var sortField: SortField = .name
    @State private var sortAscending = true
    @State private var filter = ""
    @AppStorage("fileBrowser.viewMode") private var viewMode = "list"
    @State private var dropTargeted = false
    @State private var namePromptShown = false
    @State private var renaming: PhoneFile?
    @State private var nameText = ""
    @State private var pendingDelete: [PhoneFile] = []
    @State private var deleteConfirmShown = false

    private var shown: [PhoneFile] {
        let q = filter.trimmingCharacters(in: .whitespaces)
        let rows = q.isEmpty ? model.files : model.files.filter { $0.displayName.localizedCaseInsensitiveContains(q) }
        return rows.filter(\.isDir).sorted(by: sortBefore) + rows.filter { !$0.isDir }.sorted(by: sortBefore)
    }

    private func sortBefore(_ a: PhoneFile, _ b: PhoneFile) -> Bool {
        switch sortField {
        case .name:
            let order = a.displayName.localizedStandardCompare(b.displayName)
            if order == .orderedSame { return a.path < b.path }
            return sortAscending ? order == .orderedAscending : order == .orderedDescending
        case .size:
            if a.size != b.size { return sortAscending ? a.size < b.size : a.size > b.size }
        case .date:
            if a.date != b.date { return sortAscending ? a.date < b.date : a.date > b.date }
        }
        return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
    }

    private var selectedFiles: [PhoneFile] {
        model.files.filter { selection.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            actionBar
            Divider()
            content
            Divider()
            statusBar
        }
        .onAppear {
            if model.files.isEmpty { model.reload() }
            if model.albums.isEmpty { model.reloadAlbums() }
        }
        .onChange(of: app.isConnected) { _ in
            selection.removeAll()
            model.reload()
            model.reloadAlbums()
        }
        .onChange(of: app.pushGeneration) { _ in model.reload() }
        .onChange(of: model.place) { _ in selection.removeAll() }
        .alert(renaming == nil ? L("New Folder") : L("Rename"), isPresented: $namePromptShown) {
            TextField(L("Name"), text: $nameText)
            Button(renaming == nil ? L("Create") : L("Rename")) {
                if let file = renaming { model.rename(file, to: nameText) } else { model.createFolder(named: nameText) }
            }
            .keyboardShortcut(.defaultAction)
            Button(L("Cancel"), role: .cancel) {}
        }
        .alert(deleteTitle, isPresented: $deleteConfirmShown) {
            Button(L("Delete"), role: .destructive) { model.delete(pendingDelete) }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("This deletes them on the phone. It can't be undone here."))
        }
    }

    private var deleteTitle: String {
        pendingDelete.count == 1
            ? String(format: L("Delete “%@”?"), pendingDelete[0].displayName)
            : String(format: L("Delete %lld items?"), pendingDelete.count)
    }

    private func promptNewFolder() {
        renaming = nil
        nameText = L("untitled folder")
        namePromptShown = true
    }

    private func promptRename(_ file: PhoneFile) {
        renaming = file
        nameText = file.displayName
        namePromptShown = true
    }

    private func confirmDelete(_ files: [PhoneFile]) {
        guard !files.isEmpty else { return }
        pendingDelete = files
        deleteConfirmShown = true
    }

    private var actionBar: some View {
        HStack(spacing: 12) {
            iconButton(L("Refresh"), symbol: "arrow.clockwise", enabled: app.isConnected) { model.reload() }
                .keyboardShortcut("r")
            iconButton(L("New Folder"), symbol: "folder.badge.plus", enabled: model.isFolderView && app.isConnected) { promptNewFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            iconButton(L("Copy (paste in Finder)"), symbol: "doc.on.doc", enabled: !selection.isEmpty && app.isConnected) {
                model.copyToPasteboard(selectedFiles)
            }
            .keyboardShortcut("c")
            iconButton(L("Download to a chosen folder…"), symbol: "arrow.down.circle", enabled: !selection.isEmpty && app.isConnected) {
                model.downloadToFolder(selectedFiles)
            }
            Button { model.pickAndUpload() } label: {
                Label(L("Send Files"), systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .disabled(model.place.uploadDir == nil || !app.isConnected)
            .help(model.place.uploadDir == nil ? L("Choose a folder to upload into") : L("Upload to this folder…"))

            Spacer(minLength: 8)

            iconButton(L("Delete"), symbol: "trash", enabled: !selection.isEmpty && app.isConnected) {
                confirmDelete(selectedFiles)
            }
            .keyboardShortcut(.delete, modifiers: .command)
            iconButton(L("Transfers"), symbol: app.transfers.activeCount > 0 ? "arrow.triangle.2.circlepath.circle" : "arrow.up.arrow.down",
                       enabled: true) { showTransferPanel.toggle() }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(.bar)
    }

    private func iconButton(_ help: String, symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 20, height: 20) }
            .buttonStyle(.borderless)
            .disabled(!enabled)
            .help(help)
            .accessibilityLabel(help)
    }

    private var pathBar: some View {
        HStack(spacing: 8) {
            Button { model.goBack() } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.borderless)
                .disabled(!model.canGoBack)
                .help(L("Back"))
                .keyboardShortcut("[")
            Button { model.goForward() } label: { Image(systemName: "chevron.right") }
                .buttonStyle(.borderless)
                .disabled(!model.canGoForward)
                .help(L("Forward"))
                .keyboardShortcut("]")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(model.breadcrumbs.enumerated()), id: \.offset) { i, crumb in
                        if i > 0 {
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Button { model.go(crumb.place) } label: {
                            Label(crumb.title, systemImage: i == 0 ? "internaldrive" : "folder")
                        }
                        .buttonStyle(.borderless)
                        .font(.callout)
                        .foregroundStyle(i == model.breadcrumbs.count - 1 ? .primary : .secondary)
                    }
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(L("Filter current folder"), text: $filter)
                    .textFieldStyle(.plain)
                if !filter.isEmpty {
                    Button { filter = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 8)
            .frame(width: 186, height: 24)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))

            Picker(L("View"), selection: $viewMode) {
                Image(systemName: "list.bullet").tag("list")
                Image(systemName: "square.grid.2x2").tag("grid")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 72)
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(.bar)
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let info = app.deviceInfo {
                Text(String(format: L("Available %@ / %@ GB"), info.availableStorageGB, info.totalStorageGB))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let active = app.transfers.activeItems.first {
                Button { showTransferPanel = true } label: {
                    HStack(spacing: 6) {
                        if let p = active.progressFraction {
                            ProgressView(value: p).frame(width: 70)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Text(active.currentName.isEmpty ? active.title : active.currentName)
                            .lineLimit(1)
                            .frame(maxWidth: 180)
                        if app.transfers.activeCount > 1 {
                            Text("+\(app.transfers.activeCount - 1)")
                        }
                    }
                    .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(L("Open transfers"))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(.bar)
    }

    @ViewBuilder private var content: some View {
        if !app.isConnected {
            List {}
                .listStyle(.inset)
                .overlay {
                    VStack(spacing: 12) {
                        ContentUnavailableViewCompat(
                            title: L("Phone not connected"),
                            symbol: "iphone.slash",
                            detail: L("Connect a phone to browse and send files.")
                        )
                        Button(L("Connect Phone")) {
                            app.requestMainWindow(page: "connect")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                }
        } else if let error = model.error, model.files.isEmpty {
            List {}
                .listStyle(.inset)
                .overlay {
                    VStack(spacing: 12) {
                        TipBanner(L("Couldn't load this folder"), details: error, kind: .error)
                            .frame(maxWidth: 520)
                        HStack {
                            Button(L("Retry")) { model.reload() }
                            if model.canGoBack { Button(L("Go Back")) { model.goBack() } }
                        }
                    }
                    .padding()
                }
        } else {
            VStack(spacing: 0) {
                Group {
                    if viewMode == "grid" { grid } else { table }
                }
            .overlay {
                if model.loading && model.files.isEmpty { ProgressView() }
                else if !model.loading && model.files.isEmpty {
                    Text(L("Empty")).foregroundStyle(.secondary)
                }
            }
            .overlay {
                if dropTargeted {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12))
                        RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 3)
                        Label(String(format: L("Upload to %@"), model.breadcrumbs.last?.title ?? L("Phone Storage")),
                              systemImage: "square.and.arrow.up")
                            .font(.headline)
                            .padding(12)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    }
                    .padding(4)
                    .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                guard model.place.uploadDir != nil else { return false }
                loadURLs(providers) { model.upload($0) }
                return true
            }
                if let error = model.error, !model.files.isEmpty {
                    TipBanner(error, kind: .error).padding(8)
                }
            }
        }
    }

    private var table: some View {
        List(selection: $selection) {
            Section {
                ForEach(shown) { file in
                    HStack(spacing: 8) {
                        FileNameCell(file: file, thumbnails: model.thumbnails)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(file.isDir ? "—" : ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .frame(width: 96, alignment: .trailing)
                        Text(file.date > 0 ? Self.dateFormatter.string(from: Date(timeIntervalSince1970: Double(file.date) / 1000)) : "—")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 176, alignment: .leading)
                    }
                    .padding(.vertical, 2)
                    .tag(file.id)
                    .onDrag { model.dragProvider(file) }
                    .simultaneousGesture(TapGesture(count: 2).onEnded { model.open(file) })
                    .contextMenu {
                        let files = selection.contains(file.id) ? selectedFiles : [file]
                        contextButtons(files)
                    }
                }
            } header: {
                sortHeader
            }
        }
        .listStyle(.inset)
    }

    private var sortHeader: some View {
        HStack(spacing: 8) {
            sortButton(L("Name"), field: .name)
                .frame(maxWidth: .infinity, alignment: .leading)
            sortButton(L("Size"), field: .size)
                .frame(width: 96, alignment: .trailing)
            sortButton(L("Date Modified"), field: .date)
                .frame(width: 176, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
    }

    private func sortButton(_ title: String, field: SortField) -> some View {
        Button {
            if sortField == field { sortAscending.toggle() } else {
                sortField = field
                sortAscending = true
            }
        } label: {
            HStack(spacing: 3) {
                if field != .name { Spacer(minLength: 0) }
                Text(title)
                if sortField == field {
                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112, maximum: 140), spacing: 14)], spacing: 16) {
                ForEach(shown) { file in
                    let selected = selection.contains(file.id)
                    VStack(spacing: 6) {
                        thumbnailView(file, size: 64)
                            .frame(width: 76, height: 68)
                        Text(file.displayName)
                            .font(.callout)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .frame(maxWidth: 116, minHeight: 32, alignment: .top)
                    }
                    .padding(6)
                    .background(selected ? Color.accentColor.opacity(0.2) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { model.open(file) }
                    .onTapGesture {
                        if NSEvent.modifierFlags.contains(.command) {
                            if selected { selection.remove(file.id) } else { selection.insert(file.id) }
                        } else {
                            selection = [file.id]
                        }
                    }
                    .onDrag { model.dragProvider(file) }
                    .contextMenu { contextButtons([file]) }
                }
            }
            .padding(14)
        }
    }

    private func thumbnailView(_ file: PhoneFile, size: CGFloat) -> some View {
        Group {
            if let img = model.thumbnails.images[file.path] {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(nsImage: NSWorkspace.shared.icon(for: file.type)).resizable().aspectRatio(contentMode: .fit)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .onAppear { model.thumbnails.request(file) }
    }

    @ViewBuilder private func contextButtons(_ files: [PhoneFile]) -> some View {
        if files.count == 1, files[0].isDir {
            Button(L("Open")) { model.open(files[0]) }
        } else if files.count == 1 {
            Button(L("Download and Open")) { model.downloadAndOpen(files) }
        }
        Button(L("Download to Folder…")) { model.downloadToFolder(files) }
            .disabled(files.isEmpty || !app.isConnected)
        Button(L("Copy (paste in Finder)")) { model.copyToPasteboard(files) }
            .disabled(files.isEmpty || !app.isConnected)
        Divider()
        if files.count == 1 {
            Button(L("Rename…")) { promptRename(files[0]) }
                .disabled(!app.isConnected)
        }
        if model.isFolderView {
            Button(L("New Folder…")) { promptNewFolder() }
                .disabled(!app.isConnected)
        }
        if !files.isEmpty {
            Divider()
            Button(L("Delete…"), role: .destructive) { confirmDelete(files) }
                .disabled(!app.isConnected)
        }
    }

    private var summary: String {
        if !selection.isEmpty {
            return String(format: L("%lld of %lld selected"), selection.count, model.files.count)
        }
        return String(format: L("%lld items"), model.files.count)
    }

    private func loadURLs(_ providers: [NSItemProvider], _ done: @escaping ([URL]) -> Void) {
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { lock.lock(); urls.append(url); lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) { done(urls) }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
}

/// `ContentUnavailableView` is macOS 14+; keep macOS 13 support.
struct ContentUnavailableViewCompat: View {
    let title: String
    let symbol: String
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
    }
}

private struct FileNameCell: View {
    let file: PhoneFile
    @ObservedObject var thumbnails: ThumbnailStore

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let img = thumbnails.images[file.path] {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 24, height: 24)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                } else {
                    Image(nsImage: NSWorkspace.shared.icon(for: file.type))
                        .resizable()
                        .frame(width: 24, height: 24)
                }
            }
            .frame(width: 24, height: 24)
            Text(file.displayName)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .help(file.path)
        .onAppear { thumbnails.request(file) }
    }
}
