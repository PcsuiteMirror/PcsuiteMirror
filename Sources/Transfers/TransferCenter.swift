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

enum DownloadAction {
    case save
    case open
    case pasteboard
    case drag(Progress, (URL?, Error?) -> Void)

    var progress: Progress? {
        if case .drag(let p, _) = self { return p }
        return nil
    }

    func fail(_ error: Error) {
        if case .drag(_, let completion) = self { completion(nil, error) }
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

    func startDownload(_ files: [PhoneFile], into dir: URL, action: DownloadAction, origin: TransferOrigin) {
        guard !files.isEmpty else { return }
        guard let session = app?.fileSession() else {
            action.fail(FileBrowserError(L("Phone not connected.")))
            return
        }
        let title = files.count == 1 ? files[0].displayName : String(format: L("%lld items"), files.count)
        let item = TransferItem(kind: .download, origin: origin, title: title, status: .waiting)
        item.itemCount = files.count
        item.targetDir = dir.path
        item.sourceFiles = files
        item.action = action
        register(item)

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
                    if item.status != .cancelled {
                        item.status = .cancelled
                        action.fail(FileBrowserError(L("Cancelled")))
                        self.persistHistory()
                    }
                }
                return
            }
            let payload: [[String: Any]] = files.map { ["path": $0.path, "isDir": $0.isDir, "size": $0.size] }
            let json = (try? JSONSerialization.data(withJSONObject: payload))
                .map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            let handle = session.start_download(RustString(json), RustString(destination))
            DispatchQueue.main.async {
                item.handle = handle
                item.totalBytes = known ? total : 0
                item.progressIfNeeded(total: total)
                item.action?.progress?.totalUnitCount = Int64(max(total, 1))
                if item.isCancelRequested {
                    handle.cancel()
                } else if item.status == .waiting {
                    item.status = .running
                }
            }
        }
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
            item.action?.progress?.completedUnitCount = Int64(bytes)
            switch status["state"] as? String {
            case "done":
                let paths = (status["paths"] as? [String] ?? [])
                item.localPaths = paths
                if item.totalBytes == 0 { item.totalBytes = bytes }
                item.status = .done
                finishDownload(item)
            case "failed":
                item.status = .failed
                item.error = status["error"] as? String ?? L("Download failed")
                item.action?.fail(FileBrowserError(item.error))
                persistHistory()
            case "cancelled":
                item.status = .cancelled
                item.action?.fail(FileBrowserError(L("Cancelled")))
                persistHistory()
            default:
                break
            }
        }
        if dirty { objectWillChange.send() }
    }

    private func finishDownload(_ item: TransferItem) {
        persistHistory()
        guard let action = item.action else { return }
        switch action {
        case .save:
            let urls = item.localURLs
            if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        case .open:
            let urls = item.localURLs
            if let first = urls.first { NSWorkspace.shared.open(first) }
        case .pasteboard:
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects(item.localURLs as [NSURL])
        case .drag(_, let completion):
            completion(item.localURLs.first, nil)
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
