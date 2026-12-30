import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct TransferRowView: View {
    @ObservedObject var item: TransferItem
    let center: TransferCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: symbol)
                    .font(.body)
                    .foregroundStyle(iconColor)
                    .frame(width: 20, height: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    if item.status.isActive && item.kind != .receive {
                        Button { center.cancel(item) } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .buttonStyle(.borderless)
                        .help(item.kind == .upload && item.status == .running
                              ? L("Stop remaining items after the current one finishes")
                              : L("Cancel"))
                    }
                    if !item.status.isActive, !item.localPaths.isEmpty || !item.targetDir.isEmpty {
                        Button { center.reveal(item) } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.borderless)
                        .help(L("Show in Finder"))
                    }
                    if center.canRetry(item) {
                        Button { center.retry(item) } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help(L("Retry"))
                    }
                    if !item.status.isActive {
                        Button { center.dismiss(item) } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.borderless)
                        .help(L("Remove from list"))
                    }
                }
            }
            if item.status.isActive {
                if let p = item.progressFraction {
                    ProgressView(value: p)
                        .padding(.leading, 29)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .padding(.leading, 29)
                }
            }
            if item.status == .failed, !item.error.isEmpty {
                TipBanner(L("Transfer failed — see details"), details: item.error, kind: .error)
                    .padding(.leading, 29)
            }
        }
        .padding(.vertical, 4)
    }

    private var symbol: String {
        switch item.kind {
        case .download: return "arrow.down.circle"
        case .upload: return "arrow.up.circle"
        case .receive: return item.origin == .cloud ? "icloud.and.arrow.down" : "iphone.and.arrow.forward"
        }
    }

    private var iconColor: Color {
        switch item.status {
        case .done: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        case .waiting, .running: return .accentColor
        }
    }

    private var subtitle: String {
        let source = item.origin.label
        switch item.status {
        case .waiting:
            return item.kind == .upload
                ? String(format: L("Queued · %@"), source)
                : String(format: L("Preparing · %@"), source)
        case .running:
            if item.kind == .upload {
                let n = min(item.itemCount, item.completedItems + 1)
                if item.itemCount > 1 {
                    return String(format: L("Sending %lld of %lld · %@"), n, item.itemCount, item.currentName)
                }
                return String(format: L("Sending · %@"), item.currentName.isEmpty ? source : item.currentName)
            }
            if item.totalBytes > 0 {
                return "\(source) · \(byteString(item.bytes)) / \(byteString(item.totalBytes))"
            }
            return "\(source) · \(byteString(item.bytes))"
        case .done:
            if item.kind == .upload {
                return String(format: L("Sent to %@"), item.targetDir.isEmpty ? L("Phone") : item.targetDir)
            }
            return String(format: L("Saved to %@"), item.targetDir)
        case .failed:
            return String(format: L("Failed · %@"), source)
        case .cancelled:
            return String(format: L("Cancelled · %@"), source)
        }
    }

    private func byteString(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file)
    }
}

struct TransferSidePanel: View {
    @ObservedObject var app: AppModel
    @ObservedObject var transfers: TransferCenter
    @Binding var showAll: Bool
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("Transfers")).font(.headline)
                if transfers.activeCount > 0 {
                    Text("\(transfers.activeCount)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                }
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help(L("Close"))
            }
            .padding(12)
            Divider()

            if transfers.items.isEmpty {
                ContentUnavailableViewCompat(
                    title: L("No transfers yet"),
                    symbol: "arrow.up.arrow.down",
                    detail: L("Send files from this Mac or browse phone files.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(transfers.items.prefix(30)) { item in
                            TransferRowView(item: item, center: transfers)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }

            Divider()
            HStack {
                Button(L("Receive Folder")) { openReceiveFolder() }
                    .buttonStyle(.borderless)
                Spacer()
                Button(L("Open Transfer Center")) { showAll = true }
                    .buttonStyle(.borderless)
            }
            .font(.caption)
            .padding(10)
        }
        .frame(width: 330)
        .background(.regularMaterial)
    }

    private func openReceiveFolder() {
        let dir = Store.fileSaveDir
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
    }
}

struct TransferCenterPage: View {
    @ObservedObject var app: AppModel
    @ObservedObject var transfers: TransferCenter
    let onSend: () -> Void

    private enum Filter: String, CaseIterable {
        case all, active, received, sent
        var title: String {
            switch self {
            case .all: return L("All")
            case .active: return L("Active")
            case .received: return L("Received")
            case .sent: return L("Sent")
            }
        }
    }

    @State private var filter: Filter = .all

    private var filtered: [TransferItem] {
        transfers.items.filter { item in
            switch filter {
            case .all: return true
            case .active: return item.status.isActive
            case .received: return item.kind.isIncomingToMac
            case .sent: return item.kind == .upload
            }
        }
    }

    private var hasFinishedItems: Bool {
        transfers.items.contains { !$0.status.isActive }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(L("Transfers"))
                    .font(.headline)
                Picker(L("Filter"), selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)
                Spacer(minLength: 8)
                if transfers.activeCount > 0 {
                    Label(String(format: L("%lld active"), transfers.activeCount),
                          systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button(L("Clear Finished")) { transfers.clearHistory() }
                    .controlSize(.small)
                    .disabled(!hasFinishedItems)
                Button(action: onSend) {
                    Label(L("Send Files"), systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!app.isConnected)
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            .background(.bar)
            Divider()

            List {
                ForEach(filtered) { item in
                    TransferRowView(item: item, center: transfers)
                }
            }
            .listStyle(.inset)
            .overlay {
                if filtered.isEmpty {
                    ContentUnavailableViewCompat(
                        title: L("Nothing here"),
                        symbol: "tray",
                        detail: L("Files you send, download or receive appear here.")
                    )
                }
            }

            Divider()
            HStack {
                Button(L("Open Receive Folder")) {
                    let dir = Store.fileSaveDir
                    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(URL(fileURLWithPath: dir))
                }
                .controlSize(.small)
                Spacer()
                Text(String(format: L("%lld item(s)"), filtered.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 36)
            .background(.bar)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SendFilesSheet: View {
    @ObservedObject var app: AppModel
    @Binding var isPresented: Bool
    var initialURLs: [URL] = []
    var initialPhoneDir: String = ""
    var onSent: () -> Void = {}

    @State private var urls: [URL] = []
    @State private var phoneDir = ""
    @State private var dropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("Send Files to Phone")).font(.title3.weight(.semibold))

            VStack(spacing: 8) {
                Image(systemName: "square.and.arrow.up.on.square")
                    .font(.system(size: 30))
                    .foregroundStyle(dropTargeted ? Color.accentColor : Color.secondary)
                Text(L("Drop files or folders here"))
                    .font(.headline)
                Button(L("Choose Files…")) { chooseFiles() }
            }
            .frame(maxWidth: .infinity, minHeight: 120)
            .background(dropTargeted ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(dropTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                              style: StrokeStyle(lineWidth: 1.5, dash: [6])))
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                loadFileURLs(providers) { dropped in
                    urls.append(contentsOf: dropped)
                }
                return true
            }

            if !urls.isEmpty {
                List {
                    ForEach(urls, id: \.self) { url in
                        HStack {
                            Image(systemName: "doc")
                            Text(url.lastPathComponent).lineLimit(1)
                            Spacer()
                            Button { urls.removeAll { $0 == url } } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                .listStyle(.inset)
                .frame(height: min(CGFloat(urls.count) * 26 + 10, 140))
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(L("Phone destination folder")).font(.callout.weight(.medium))
                TextField(L("Leave blank for phone default"), text: $phoneDir)
                    .textFieldStyle(.roundedBorder)
            }

            TipBanner(L("Files are sent in order; same-name files are renamed on the phone."),
                      details: L("Uploads run one top-level item at a time. Progress shows the current item and completed item count; byte-level progress and cancelling the item already in flight require a core upgrade. If left blank, the phone's default folder is used."),
                      kind: .info)

            HStack {
                if !urls.isEmpty {
                    Text(String(format: L("%lld item(s)"), urls.count)).foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                Button(L("Cancel")) { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button(L("Send")) { send() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(urls.isEmpty || !app.isConnected)
            }
        }
        .padding(20)
        .frame(width: 540)
        .onAppear {
            if urls.isEmpty { urls = initialURLs }
            if phoneDir.isEmpty { phoneDir = initialPhoneDir }
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = L("Choose")
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { urls.append(contentsOf: panel.urls) }
    }

    private func send() {
        let target = phoneDir.trimmingCharacters(in: .whitespacesAndNewlines)
        app.pushFiles(urls, phoneDir: target, origin: .menu)
        isPresented = false
        onSent()
    }

    private func loadFileURLs(_ providers: [NSItemProvider], _ done: @escaping ([URL]) -> Void) {
        let group = DispatchGroup()
        var result: [URL] = []
        let lock = NSLock()
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { lock.lock(); result.append(url); lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) { done(result) }
    }
}
