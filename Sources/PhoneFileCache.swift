import Foundation
import CryptoKit

/// Local copies of phone files that were previewed or opened from the file browser.
///
///     ~/Library/Caches/<bundle id>/PhoneFiles/Files/<key>/<file name>   the cache
///     ~/Library/Caches/<bundle id>/PhoneFiles/<UUID>/                   scratch (partial
///         downloads, clipboard and drag copies); never used as a cache hit
///     ~/Library/Caches/<bundle id>/PhoneThumbnails/                     thumbnails
///
/// The key covers phone, path, size and modification date, so a file that changed on
/// the phone simply misses. Cached files are read-only: an edit would never reach the
/// phone, and it must not leak into a later download served from here.
final class PhoneFileCache: ObservableObject {
    static let shared = PhoneFileCache()

    struct Usage: Equatable {
        var files: Int64 = 0
        var thumbnails: Int64 = 0
        var total: Int64 { files + thumbnails }
    }

    /// nil until first measured.
    @Published private(set) var usage: Usage?
    @Published private(set) var clearing = false
    /// Days a file may go unused before it is removed; 0 = keep.
    @Published var retentionDays = Store.cacheRetentionDays {
        didSet {
            guard retentionDays != oldValue else { return }
            Store.cacheRetentionDays = retentionDays
            purgeExpired()
        }
    }
    static let retentionChoices = [1, 7, 30, 0]

    private let queue = DispatchQueue(label: "tech.xvanturing.pcsuite.file-cache", qos: .utility)
    private var timer: Timer?
    private let lock = NSLock()
    private var activeScratch: Set<String> = []

    static let base: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "PcsuiteMirror", isDirectory: true)
    static let thumbnailsDir = base.appendingPathComponent("PhoneThumbnails", isDirectory: true)
    private static let root = base.appendingPathComponent("PhoneFiles", isDirectory: true)
    private static let filesDir = root.appendingPathComponent("Files", isDirectory: true)

    // MARK: Lookup and store

    /// `device` is nil until the phone has reported its id; such a file can be
    /// stored (and shown) but is never served again, as it can't be attributed.
    private static func entryDir(_ file: PhoneFile, device: String?) -> URL {
        let id = device ?? UUID().uuidString
        let digest = SHA256.hash(data: Data("\(id)|\(file.path)|\(file.size)|\(file.date)".utf8))
        return filesDir.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined(), isDirectory: true)
    }

    private static func localName(_ file: PhoneFile) -> String {
        file.displayName.replacingOccurrences(of: "/", with: "_")
    }

    /// The cached copy, if there is a complete one. Marks it as just used.
    func lookup(_ file: PhoneFile, device: String?) -> URL? {
        guard !file.isDir, let device, !device.isEmpty else { return nil }
        let fm = FileManager.default
        let dir = Self.entryDir(file, device: device)
        let url = dir.appendingPathComponent(Self.localName(file))
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              (attrs[.size] as? NSNumber)?.uint64Value == file.size else { return nil }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
        return url
    }

    /// Move a finished download into the cache.
    func store(_ downloaded: URL, for file: PhoneFile, device: String?) throws -> URL {
        let fm = FileManager.default
        let dir = Self.entryDir(file, device: device)
        let url = dir.appendingPathComponent(Self.localName(file))
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        try fm.moveItem(at: downloaded, to: url)
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
        return url
    }

    /// Give the user their own writable copy in `dir`, never overwriting anything
    /// (`a.jpg` → `a (1).jpg`, as the core does). A clone on the same APFS volume.
    static func copy(_ cached: URL, into dir: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = cached.lastPathComponent as NSString
        var target = dir.appendingPathComponent(name as String)
        var n = 1
        while fm.fileExists(atPath: target.path) {
            let stem = name.deletingPathExtension, ext = name.pathExtension
            target = dir.appendingPathComponent(ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)")
            n += 1
        }
        try fm.copyItem(at: cached, to: target)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        return target
    }

    // MARK: Scratch

    static func newScratchDir() -> URL {
        root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// Keep a directory a download is writing to out of `clear()`'s way.
    func setActive(_ dir: String, _ active: Bool) {
        lock.lock()
        if active { activeScratch.insert(dir) } else { activeScratch.remove(dir) }
        lock.unlock()
    }

    // MARK: Cleaning

    func startPeriodicPurge() {
        purgeExpired()
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            self?.purgeExpired()
        }
    }

    func purgeExpired() {
        let days = retentionDays
        queue.async { [weak self] in
            guard let self else { return }
            // Scratch is only good for the paste or drop it was made for.
            self.removeScratch(before: Date().addingTimeInterval(-86_400))
            if days > 0 {
                let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
                Self.removeChildren(of: Self.filesDir, before: cutoff)
                Self.removeChildren(of: Self.thumbnailsDir, before: cutoff)
            }
            self.measure()
        }
    }

    func clear() {
        clearing = true
        queue.async { [weak self] in
            guard let self else { return }
            self.removeScratch(before: .distantFuture)
            for dir in [Self.filesDir, Self.thumbnailsDir] where FileManager.default.fileExists(atPath: dir.path) {
                do { try FileManager.default.removeItem(at: dir) } catch {
                    log("file cache: clear \(dir.lastPathComponent): \(error.localizedDescription)")
                }
            }
            self.measure()
            DispatchQueue.main.async { self.clearing = false }
        }
    }

    func refreshUsage() {
        queue.async { [weak self] in self?.measure() }
    }

    private func removeScratch(before cutoff: Date) {
        lock.lock()
        let active = activeScratch
        lock.unlock()
        Self.removeChildren(of: Self.root, before: cutoff) {
            $0.lastPathComponent != Self.filesDir.lastPathComponent && !active.contains($0.path)
        }
    }

    private static func removeChildren(of dir: URL, before cutoff: Date, where eligible: (URL) -> Bool = { _ in true }) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names {
            let url = dir.appendingPathComponent(name)
            guard eligible(url),
                  let used = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  used < cutoff else { continue }
            try? fm.removeItem(at: url)
        }
    }

    private func measure() {
        let now = Usage(files: Self.size(of: Self.root), thumbnails: Self.size(of: Self.thumbnailsDir))
        DispatchQueue.main.async { [weak self] in self?.usage = now }
    }

    private static func size(of dir: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        guard let walk = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var sum: Int64 = 0
        for case let url as URL in walk {
            guard let v = try? url.resourceValues(forKeys: keys), v.isRegularFile == true else { continue }
            sum += Int64(v.totalFileAllocatedSize ?? 0)
        }
        return sum
    }
}
