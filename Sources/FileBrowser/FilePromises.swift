import AppKit
import UniformTypeIdentifiers

/// Dragging phone files out: each row is a file promise, and nothing is downloaded
/// until the drop. Promises called in together (one drop of several files) become a
/// single transfer. Main thread only, apart from the delegate callbacks.
final class PhoneFilePromises: NSObject, NSFilePromiseProviderDelegate {
    private struct Request {
        let file: PhoneFile
        let destination: URL
        let done: (Error?) -> Void
    }

    private weak var model: FileBrowserModel?
    private var pending: [Request] = []
    private let queue = OperationQueue()

    init(model: FileBrowserModel) { self.model = model }

    func provider(for file: PhoneFile) -> NSFilePromiseProvider {
        // AppKit raises on a type that is neither data nor a directory.
        let type = file.type.conforms(to: .data) || file.type.conforms(to: .directory) ? file.type : .data
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
        provider.userInfo = file
        return provider
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (provider.userInfo as? PhoneFile)?.displayName.replacingOccurrences(of: "/", with: "_") ?? "file"
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { queue }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        guard let file = provider.userInfo as? PhoneFile else {
            completionHandler(FileBrowserError(L("Download failed")))
            return
        }
        DispatchQueue.main.async {
            self.pending.append(Request(file: file, destination: url, done: completionHandler))
            guard self.pending.count == 1 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.flush() }
        }
    }

    private func flush() {
        // Results are matched by name, so two files of one name (an album can span
        // folders) go in separate transfers.
        var names = Set<String>()
        var batch: [Request] = [], rest: [Request] = []
        for r in pending {
            if names.insert(r.file.displayName.lowercased()).inserted { batch.append(r) } else { rest.append(r) }
        }
        pending = []
        start(batch)
        if !rest.isEmpty { pending = rest; flush() }
    }

    private func start(_ batch: [Request]) {
        guard let model else {
            batch.forEach { $0.done(FileBrowserError(L("The file browser was closed."))) }
            return
        }
        var item: TransferItem?
        item = model.downloadForDrop(batch.map(\.file)) { result in
            DispatchQueue.global(qos: .userInitiated).async {
                var landed: [String] = []
                for r in batch {
                    do {
                        let local = try result.get().first { $0.lastPathComponent == r.file.displayName }
                        guard let local else { throw FileBrowserError(L("Download failed")) }
                        try FileManager.default.moveItem(at: local, to: r.destination)
                        landed.append(r.destination.path)
                        r.done(nil)
                    } catch {
                        r.done(error)
                    }
                }
                guard let first = landed.first else { return }
                DispatchQueue.main.async {
                    // "Show in Finder" should lead to where the files ended up.
                    item?.localPaths = landed
                    item?.targetDir = (first as NSString).deletingLastPathComponent
                }
            }
        }
    }
}
