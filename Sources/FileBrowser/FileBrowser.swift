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
        if file.isDir { go(.folder(file.path)) } else { openFile(file) }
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

    private func openFile(_ file: PhoneFile) {
        app.transfers.openFromPhone(file) { [weak self] in self?.report($0, file: file) }
    }

    private func report(_ failure: Error, file: PhoneFile) {
        guard !(failure is CancellationError) else { return }
        error = String(format: L("Couldn't download “%@”: %@"), file.displayName, failure.localizedDescription)
    }

    // MARK: Quick Look

    func cachedCopy(of file: PhoneFile) -> URL? { app.transfers.cachedCopy(of: file) }

    /// Get a file for the preview panel. Returns how to give up on it (unless
    /// someone has asked to open the same file meanwhile).
    func fetchForPreview(_ file: PhoneFile, done: @escaping (Result<URL, Error>) -> Void) -> () -> Void {
        let item = app.transfers.fetchToCache(file, pinned: false) { [weak self] result in
            if case .failure(let e) = result { self?.report(e, file: file) }
            done(result)
        }
        return { [weak self] in
            guard let item, item.status.isActive,
                  case .cache(let fetch) = item.action, !fetch.pinned else { return }
            self?.app.transfers.cancel(item)
        }
    }

    func copyToPasteboard(_ files: [PhoneFile]) {
        guard !files.isEmpty else { return }
        app.transfers.startDownload(files, into: PhoneFileCache.newScratchDir(), action: .pasteboard, origin: .copyToFinder)
    }

    /// Files dragged out and dropped somewhere: download them to a scratch folder.
    func downloadForDrop(_ files: [PhoneFile], done: @escaping (Result<[URL], Error>) -> Void) -> TransferItem? {
        app.transfers.startDownload(files, into: PhoneFileCache.newScratchDir(), action: .drag(done), origin: .dragToFinder)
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

    private static let fileURLsOnly: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    static var pasteboardHasFiles: Bool {
        NSPasteboard.general.canReadObject(forClasses: [NSURL.self], options: fileURLsOnly)
    }

    /// Upload the files copied in Finder (or here) to the current folder. False when
    /// the pasteboard has none; beeps where there is no folder to put them in.
    func pasteFiles() -> Bool {
        let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: Self.fileURLsOnly) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        if isFolderView { upload(urls, origin: .fileBrowser) } else { NSSound.beep() }
        return true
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

    private static var cacheDir: URL { PhoneFileCache.thumbnailsDir }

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
