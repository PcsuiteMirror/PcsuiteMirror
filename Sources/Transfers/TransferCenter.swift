import Foundation
import AppKit
import Combine

// Global file-transfer state shared by the main window, the file browser and the
// menu-bar drop panel. Download progress uses PcDownload handles directly;
// uploads run one top-level item at a time on a serial worker so the UI can show
// item counts and stop items that have not started yet.

enum TransferKind: String, Codable {
    case download, upload, receive

    var isIncomingToMac: Bool { self == .download || self == .receive }
}

enum TransferOrigin: String, Codable {
    case fileBrowser, menu, dragDrop, copyToFinder, dragToFinder, quickShare, easyShare, cloud

    var label: String {
        switch self {
        case .fileBrowser: return L("File Browser")
        case .menu: return L("Manual Send")
        case .dragDrop: return L("Drag & Drop")
        case .copyToFinder: return L("Copy to Finder")
        case .dragToFinder: return L("Drag to Finder")
        case .quickShare: return L("Quick Share")
        case .easyShare: return L("EasyShare")
        case .cloud: return L("Cloud Transfer")
        }
    }
}

enum TransferStatus: String, Codable {
    case waiting, running, done, failed, cancelled

    var isActive: Bool { self == .waiting || self == .running }
}

/// One phone file on its way into `PhoneFileCache`, and who is waiting for it.
final class CacheFetch {
    let file: PhoneFile
    let device: String?
    var waiters: [(Result<URL, Error>) -> Void] = []
    /// Someone asked to open the file, so closing the preview must not cancel it.
    var pinned = false

    init(file: PhoneFile, device: String?) {
        self.file = file
        self.device = device
    }

    func finish(_ result: Result<URL, Error>) {
        let all = waiters
        waiters = []
        all.forEach { $0(result) }
    }
}

enum DownloadAction {
    case save
    case cache(CacheFetch)
    case pasteboard
    case drag((Result<[URL], Error>) -> Void)

    func fail(_ error: Error) {
        switch self {
        case .drag(let completion): completion(.failure(error))
        case .cache(let fetch): fetch.finish(.failure(error))
        case .save, .pasteboard: break
        }
    }
}

final class TransferItem: ObservableObject, Identifiable {
    let id: UUID
    let kind: TransferKind
    let origin: TransferOrigin
    @Published var title: String
    let createdAt: Date
    let phoneDir: String

    @Published var status: TransferStatus
    @Published var bytes: UInt64
    @Published var totalBytes: UInt64
    @Published var itemCount: Int
    @Published var completedItems: Int
    @Published var currentName: String
    @Published var error: String
    @Published var targetDir: String
    @Published var fileNames: [String]
    @Published var localPaths: [String]

    var handle: PcDownload?
    var sourceFiles: [PhoneFile] = []
    /// Cached copies that stand in for part (or all) of the download.
    var cachedURLs: [URL] = []
    var sourceURLs: [URL] = []
    var action: DownloadAction?
    private let cancelLock = NSLock()
    private var cancelFlag = false

    init(id: UUID = UUID(), kind: TransferKind, origin: TransferOrigin, title: String,
         phoneDir: String = "", status: TransferStatus = .waiting) {
        self.id = id
        self.kind = kind
        self.origin = origin
        self.title = title
        self.phoneDir = phoneDir
        self.createdAt = Date()
        self.status = status
        self.bytes = 0
        self.totalBytes = 0
        self.itemCount = 0
        self.completedItems = 0
        self.currentName = ""
        self.error = ""
        self.targetDir = phoneDir
        self.fileNames = []
        self.localPaths = []
    }

    var progressFraction: Double? {
        if totalBytes > 0 { return min(1, max(0, Double(bytes) / Double(totalBytes))) }
        if kind == .upload, itemCount > 1 { return Double(completedItems) / Double(itemCount) }
        return nil
    }

    var localURLs: [URL] { localPaths.map { URL(fileURLWithPath: $0) } }

    func requestCancel() {
        cancelLock.lock()
        cancelFlag = true
        cancelLock.unlock()
    }

    var isCancelRequested: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelFlag
    }
}

private struct TransferRecord: Codable {
    var id: UUID
    var kind: TransferKind
    var origin: TransferOrigin
    var title: String
    var createdAt: Date
    var phoneDir: String
    var status: TransferStatus
    var bytes: UInt64
    var totalBytes: UInt64
    var itemCount: Int
    var completedItems: Int
    var error: String
    var targetDir: String
    var fileNames: [String]
    var localPaths: [String]

    init(_ item: TransferItem) {
        id = item.id
        kind = item.kind
        origin = item.origin
        title = item.title
        createdAt = item.createdAt
        phoneDir = item.phoneDir
        status = item.status
        bytes = item.bytes
        totalBytes = item.totalBytes
        itemCount = item.itemCount
        completedItems = item.completedItems
        error = item.error
        targetDir = item.targetDir
        fileNames = item.fileNames
        localPaths = item.localPaths
    }

    func makeItem() -> TransferItem {
        let item = TransferItem(id: id, kind: kind, origin: origin, title: title,
                                phoneDir: phoneDir, status: status)
        item.bytes = bytes
        item.totalBytes = totalBytes
        item.itemCount = itemCount
        item.completedItems = completedItems
        item.error = error
        item.targetDir = targetDir
        item.fileNames = fileNames
        item.localPaths = localPaths
        return item
    }
}

final class TransferCenter: ObservableObject {
    weak var app: AppModel?
    @Published private(set) var items: [TransferItem] = []

    var onUploadFinished: ((Int, String) -> Void)?

    private var itemSubscriptions: [UUID: AnyCancellable] = [:]
    private var pollTimer: Timer?
    private var incomingActive: [String: UUID] = [:]
    private let historyQueue = DispatchQueue(label: "tech.xvanturing.pcsuite.transfer-history")

    private let uploadLock = NSLock()
    private var uploadQueue: [UUID] = []
    private var uploadRunning = false
    private var uploadItems: [UUID: TransferItem] = [:]
    private var uploadSessions: [UUID: PcSession] = [:]

    init(app: AppModel) {
        self.app = app
        loadHistory()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.pollDownloads()
        }
    }

    deinit {
        pollTimer?.invalidate()
    }

    var activeItems: [TransferItem] {
        items.filter { $0.status.isActive }.sorted { $0.createdAt < $1.createdAt }
    }

    var activeCount: Int { activeItems.count }

    func register(_ item: TransferItem, insertFirst: Bool = true) {
        if items.contains(where: { $0.id == item.id }) == false {
            if insertFirst { items.insert(item, at: 0) } else { items.append(item) }
        }
        itemSubscriptions[item.id] = item.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }


    // MARK: - Downloads

    /// The connected phone's own id; nil until it has reported one. Deliberately not
    /// `activeDeviceId`, which is a guess from the roster until then.
    private var cacheDevice: String? {
        guard let id = app?.deviceInfo?.deviceId, !id.isEmpty else { return nil }
        return id
    }

    func cachedCopy(of file: PhoneFile) -> URL? {
        PhoneFileCache.shared.lookup(file, device: cacheDevice)
    }

    /// Get one file into the cache and hand its local URL to `done` (main thread).
    /// Joins a fetch of the same file that is already running. Returns the transfer,
    /// or nil when `done` has already been called.
    @discardableResult
    func fetchToCache(_ file: PhoneFile, pinned: Bool,
                      done: @escaping (Result<URL, Error>) -> Void) -> TransferItem? {
        if let hit = cachedCopy(of: file) {
            done(.success(hit))
            return nil
        }
        let device = cacheDevice
        for item in items where item.status.isActive && !item.isCancelRequested {
            if case .cache(let fetch) = item.action, fetch.file == file, fetch.device == device {
                fetch.waiters.append(done)
                if pinned { fetch.pinned = true }
                return item
            }
        }
        let fetch = CacheFetch(file: file, device: device)
        fetch.waiters = [done]
        fetch.pinned = pinned
        return startDownload([file], into: PhoneFileCache.newScratchDir(), action: .cache(fetch), origin: .fileBrowser)
    }

    @discardableResult
    func startDownload(_ files: [PhoneFile], into dir: URL, action: DownloadAction, origin: TransferOrigin) -> TransferItem? {
        guard !files.isEmpty else { return nil }
        var cached: [URL] = []
        var missing = files
        if case .cache = action {} else {
            missing = files.filter { file in
                guard let hit = cachedCopy(of: file) else { return true }
                cached.append(hit)
                return false
            }
        }
        let session = app?.fileSession()
        if session == nil, !missing.isEmpty {
            action.fail(FileBrowserError(L("Phone not connected.")))
            return nil
        }
        let title = files.count == 1 ? files[0].displayName : String(format: L("%lld items"), files.count)
        let item = TransferItem(kind: .download, origin: origin, title: title, status: .waiting)
        item.itemCount = files.count
        item.targetDir = dir.path
        item.sourceFiles = files
        item.action = action
        item.cachedURLs = cached
        register(item)
        PhoneFileCache.shared.setActive(dir.path, true)

        guard let session, !missing.isEmpty else {
            item.totalBytes = files.reduce(0) { $0 + $1.size }
            item.status = .running
            completeDownload(item, downloaded: [])
            return item
        }

        let destination = dir.path
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak item] in
            guard let self, let item else { return }
            var total: UInt64 = 0
            var known = true
            for f in files {
                if f.isDir {
                    let size = session.directory_size(RustString(f.path))
                    if size == 0 { known = false }
                    total += size
                } else {
                    total += f.size
                }
            }
            if item.isCancelRequested {
                DispatchQueue.main.async {
                    if item.status != .cancelled { self.endDownload(item, .cancelled) }
                }
                return
            }
            let payload: [[String: Any]] = missing.map { ["path": $0.path, "isDir": $0.isDir, "size": $0.size] }
            let json = (try? JSONSerialization.data(withJSONObject: payload))
                .map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            let handle = session.start_download(RustString(json), RustString(destination))
            DispatchQueue.main.async {
                item.handle = handle
                item.totalBytes = known ? total : 0
                item.progressIfNeeded(total: total)
                if item.isCancelRequested {
                    handle.cancel()
                } else if item.status == .waiting {
                    item.status = .running
                }
            }
        }
        return item
    }

    func cancel(_ item: TransferItem) {
        switch item.kind {
        case .download:
            item.requestCancel()
            item.handle?.cancel()
        case .upload:
            item.requestCancel()
            uploadLock.lock()
            uploadQueue.removeAll { $0 == item.id }
            uploadLock.unlock()
            if item.status == .waiting {
                item.status = .cancelled
                persistHistory()
            }
        case .receive:
            break
        }
    }

    func dismiss(_ item: TransferItem) {
        guard !item.status.isActive else { return }
        items.removeAll { $0.id == item.id }
        itemSubscriptions.removeValue(forKey: item.id)
        persistHistory()
    }

    func clearHistory() {
        items.removeAll { !$0.status.isActive }
        itemSubscriptions = itemSubscriptions.filter { id, _ in items.contains { $0.id == id } }
        persistHistory()
    }

    func resetAll() {
        for item in items where item.status.isActive { cancel(item) }
        uploadLock.lock()
        uploadQueue.removeAll()
        uploadLock.unlock()
        items.removeAll()
        itemSubscriptions.removeAll()
        incomingActive.removeAll()
        persistHistory()
    }

    func retry(_ item: TransferItem) {
        switch item.kind {
        case .download where !item.sourceFiles.isEmpty:
            if case .cache(let fetch) = item.action {
                // Whoever wanted it is gone by now; asking again means "open it".
                dismiss(item)
                openFromPhone(fetch.file)
                return
            }
            startDownload(item.sourceFiles, into: URL(fileURLWithPath: item.targetDir), action: .save, origin: item.origin)
        case .upload where !item.sourceURLs.isEmpty:
            _ = enqueueUpload(item.sourceURLs, phoneDir: item.phoneDir, origin: item.origin)
        default:
            break
        }
    }

    func canRetry(_ item: TransferItem) -> Bool {
        guard item.status == .failed || item.status == .cancelled else { return false }
        switch item.kind {
        case .download: return !item.sourceFiles.isEmpty && app?.isConnected == true
        case .upload:
            return !item.sourceURLs.isEmpty
                && item.sourceURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
                && app?.isConnected == true
        case .receive: return false
        }
    }

    func reveal(_ item: TransferItem) {
        let fm = FileManager.default
        let existing = item.localURLs.filter { fm.fileExists(atPath: $0.path) }
        if !existing.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(existing)
            return
        }
        let folder = item.targetDir.isEmpty ? item.phoneDir : item.targetDir
        if !folder.isEmpty, fm.fileExists(atPath: folder) {
            NSWorkspace.shared.open(URL(fileURLWithPath: folder))
        }
    }

    private func pollDownloads() {
        var dirty = false
        for item in items where item.kind == .download && item.status.isActive {
            guard let handle = item.handle else { dirty = true; continue }
            dirty = true
            guard let data = handle.status().toString().data(using: .utf8),
                  let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let bytes = (status["bytes"] as? NSNumber)?.uint64Value ?? item.bytes
            item.bytes = bytes
            switch status["state"] as? String {
            case "done":
                item.handle = nil
                completeDownload(item, downloaded: status["paths"] as? [String] ?? [])
            case "failed":
                endDownload(item, .failed, error: status["error"] as? String ?? L("Download failed"))
            case "cancelled":
                endDownload(item, .cancelled)
            default:
                break
            }
        }
        if dirty { objectWillChange.send() }
    }

    /// The phone's part is on disk: add the copies the cache already had, or move
    /// the file into the cache, off the main thread (another volume means a real copy).
    private func completeDownload(_ item: TransferItem, downloaded: [String]) {
        let dir = URL(fileURLWithPath: item.targetDir)
        let cached = item.cachedURLs
        var fetch: CacheFetch?
        if case .cache(let f) = item.action { fetch = f }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var paths = downloaded
            var copies: [URL] = []
            var failure: String?
            do {
                if let fetch {
                    guard let first = downloaded.first else { throw FileBrowserError(L("Download failed")) }
                    paths = [try PhoneFileCache.shared.store(URL(fileURLWithPath: first),
                                                             for: fetch.file, device: fetch.device).path]
                }
                for url in cached {
                    if item.isCancelRequested { break }
                    copies.append(try PhoneFileCache.copy(url, into: dir))
                }
                paths += copies.map(\.path)
            } catch {
                failure = error.localizedDescription
            }
            let cancelled = item.isCancelRequested
            if cancelled || failure != nil {
                copies.forEach { try? FileManager.default.removeItem(at: $0) }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if cancelled {
                    self.endDownload(item, .cancelled)
                } else if let failure {
                    self.endDownload(item, .failed, error: failure)
                } else {
                    item.localPaths = paths
                    if item.totalBytes == 0 { item.totalBytes = item.bytes }
                    item.bytes = item.totalBytes
                    self.endDownload(item, .done)
                }
            }
        }
    }

    /// Every download ends here, once.
    private func endDownload(_ item: TransferItem, _ status: TransferStatus, error: String = "") {
        PhoneFileCache.shared.setActive(item.targetDir, false)
        item.handle = nil
        item.error = error
        item.status = status
        if case .cache = item.action {
            try? FileManager.default.removeItem(atPath: item.targetDir)
            item.targetDir = ""
            // Previews aren't transfers the user needs a record of, unless one failed.
            if status != .failed { dismiss(item) }
        }
        switch status {
        case .done: finishDownload(item)
        case .cancelled: item.action?.fail(CancellationError())
        default: item.action?.fail(FileBrowserError(error))
        }
        persistHistory()
    }

    /// Open a phone file in its default app, by way of the cache.
    func openFromPhone(_ file: PhoneFile, failed: @escaping (Error) -> Void = { _ in }) {
        fetchToCache(file, pinned: true) { result in
            switch result {
            case .success(let url):
                // No app for this type: at least show where it is.
                if !NSWorkspace.shared.open(url) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            case .failure(let error):
                failed(error)
            }
        }
    }

    private func finishDownload(_ item: TransferItem) {
        guard let action = item.action else { return }
        switch action {
        case .save:
            let urls = item.localURLs
            if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        case .cache(let fetch):
            if let url = item.localURLs.first { fetch.finish(.success(url)) }
        case .pasteboard:
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects(item.localURLs as [NSURL])
        case .drag(let completion):
            completion(.success(item.localURLs))
        }
    }

    // MARK: - Uploads

    static var defaultPhoneUploadDir: String {
        BrowserPlace.storagePrefix + "/Download/vivo办公套件"
    }

    func enqueueUpload(_ urls: [URL], phoneDir: String = "", origin: TransferOrigin = .menu) -> UUID? {
        let usable = urls.filter {
            let v = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            return v?.isRegularFile == true || v?.isDirectory == true
        }
        guard !usable.isEmpty else { return nil }
        guard let session = app?.fileSession() else {
            app?.reportUploadFailure(L("Phone not connected."))
            return nil
        }
        let title = usable.count == 1 ? usable[0].lastPathComponent : String(format: L("%lld items"), usable.count)
        let item = TransferItem(kind: .upload, origin: origin, title: title, phoneDir: phoneDir)
        item.itemCount = usable.count
        item.sourceURLs = usable
        register(item)

        uploadLock.lock()
        uploadItems[item.id] = item
        uploadSessions[item.id] = session
        uploadQueue.append(item.id)
        let shouldStart = !uploadRunning
        if shouldStart { uploadRunning = true }
        uploadLock.unlock()

        if shouldStart { startUploadWorker() }
        return item.id
    }

    private func startUploadWorker() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            while true {
                self.uploadLock.lock()
                guard !self.uploadQueue.isEmpty else {
                    self.uploadRunning = false
                    self.uploadLock.unlock()
                    return
                }
                let nextID = self.uploadQueue.removeFirst()
                guard let item = self.uploadItems[nextID], let session = self.uploadSessions[nextID] else {
                    self.uploadLock.unlock()
                    continue
                }
                self.uploadLock.unlock()

                if item.isCancelRequested {
                    DispatchQueue.main.async {
                        item.status = .cancelled
                        self.persistHistory()
                    }
                    self.cleanupUpload(id: nextID)
                    continue
                }

                DispatchQueue.main.async {
                    item.status = .running
                    item.currentName = item.sourceURLs.first?.lastPathComponent ?? item.title
                }
                var landedDir = item.phoneDir
                var failure: String?
                var completedCount = 0
                for url in item.sourceURLs {
                    if item.isCancelRequested {
                        failure = "__cancelled__"
                        break
                    }
                    DispatchQueue.main.async { item.currentName = url.lastPathComponent }
                    let vec = RustVec<RustString>()
                    vec.push(value: RustString(url.path))
                    do {
                        let landed = try session.push_files(vec, RustString(item.phoneDir)).toString()
                        if !landed.isEmpty { landedDir = landed }
                        completedCount += 1
                        let doneNow = completedCount
                        DispatchQueue.main.async {
                            item.completedItems = doneNow
                            item.targetDir = landedDir
                        }
                    } catch {
                        failure = ffiMessage(error)
                        break
                    }
                }

                self.cleanupUpload(id: nextID)
                DispatchQueue.main.async {
                    if failure == "__cancelled__" {
                        item.status = .cancelled
                        self.persistHistory()
                    } else if let failure {
                        item.status = .failed
                        item.error = failure
                        item.targetDir = landedDir
                        self.app?.reportUploadFailure(failure)
                        self.persistHistory()
                    } else {
                        item.status = .done
                        item.targetDir = landedDir
                        self.persistHistory()
                        self.onUploadFinished?(item.itemCount, landedDir)
                    }
                }
            }
        }
    }

    private func cleanupUpload(id: UUID) {
        uploadLock.lock()
        uploadItems.removeValue(forKey: id)
        uploadSessions.removeValue(forKey: id)
        uploadLock.unlock()
    }

    // MARK: - Incoming phone → Mac batches

    func handleIncoming(type: String, files: [String], dir: String, error: String, source: String) {
        let isCloud = source == "cloud"
        let key = isCloud ? "cloud" : "lan"
        let origin: TransferOrigin = isCloud ? .cloud : (files.isEmpty ? .easyShare : .quickShare)
        let folder = dir.isEmpty ? SessionController.fileSaveDir : dir

        switch type {
        case "started":
            let title: String
            if isCloud {
                title = String(format: L("Cloud transfer: %lld file(s)"), files.count)
            } else {
                title = files.isEmpty ? L("Receiving via EasyShare…") : String(format: L("Receiving %lld file(s)…"), files.count)
            }
            let item = TransferItem(kind: .receive, origin: origin, title: title, phoneDir: folder, status: .running)
            item.targetDir = folder
            item.fileNames = files
            item.itemCount = files.count
            incomingActive[key] = item.id
            register(item)

        case "done":
            let item = takeIncoming(key: key) ?? {
                let created = TransferItem(kind: .receive, origin: origin, title: String(format: L("Received %lld file(s)"), files.count), phoneDir: folder, status: .done)
                register(created)
                return created
            }()
            item.targetDir = folder
            item.fileNames = files
            item.itemCount = files.count
            item.title = String(format: L("Received %lld file(s)"), files.count)
            item.localPaths = files.map { $0.hasPrefix("/") ? $0 : URL(fileURLWithPath: folder).appendingPathComponent($0).path }
            item.status = .done
            item.error = ""
            persistHistory()

        case "failed":
            let item = takeIncoming(key: key) ?? {
                let created = TransferItem(kind: .receive, origin: origin, title: L("File transfer failed"), phoneDir: folder, status: .failed)
                register(created)
                return created
            }()
            item.targetDir = folder
            item.status = .failed
            item.error = error
            persistHistory()

        case "cancelled":
            guard let item = takeIncoming(key: key) else { return }
            item.status = .cancelled
            persistHistory()

        default:
            break
        }
    }

    private func takeIncoming(key: String) -> TransferItem? {
        guard let id = incomingActive.removeValue(forKey: key) else { return nil }
        return items.first { $0.id == id }
    }

    // MARK: - History persistence

    private var historyURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "PcsuiteMirror", isDirectory: true)
            .appendingPathComponent("Transfers", isDirectory: true)
        return dir.appendingPathComponent("history.json")
    }

    private func loadHistory() {
        guard let url = historyURL,
              let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([TransferRecord].self, from: data) else { return }
        for record in records.sorted(by: { $0.createdAt > $1.createdAt }).prefix(200) {
            var record = record
            if record.status == .running || record.status == .waiting {
                record.status = .failed
                if record.error.isEmpty { record.error = L("App exited before the transfer finished.") }
            }
            register(record.makeItem(), insertFirst: false)
        }
    }

    private func persistHistory() {
        guard let url = historyURL else { return }
        let records = items.filter { !$0.status.isActive }.prefix(200).map(TransferRecord.init)
        historyQueue.async {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(records)
                try data.write(to: url, options: .atomic)
            } catch {
                log("transfer history save failed: \(error.localizedDescription)")
            }
        }
    }
}

private extension TransferItem {
    func progressIfNeeded(total: UInt64) {
        if total > 0 { totalBytes = total }
    }
}
