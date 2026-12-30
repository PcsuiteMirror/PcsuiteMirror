import SwiftUI
import AppKit

struct PendingMainSheet: Identifiable, Equatable {
    enum Kind: Equatable {
        case sendFiles
        case pairing(PairingMethod?)
    }

    let id = UUID()
    let kind: Kind
}

enum MainDestination: Hashable {
    case overview
    case transfers
    case connect
    case browser(BrowserPlace)
}

struct MainWindowView: View {
    static let windowID = "main-workspace"

    @ObservedObject var app: AppModel
    @StateObject private var browser: FileBrowserModel

    @State private var selection: MainDestination = .overview
    @State private var didInitialize = false
    @State private var showTransferPanel = false
    @State private var activeSheet: PendingMainSheet?
    @State private var showDevicePopover = false

    @AppStorage("mainSidebar.locations") private var locationsExpanded = true
    @AppStorage("mainSidebar.categories") private var categoriesExpanded = true
    @AppStorage("mainSidebar.albums") private var albumsExpanded = false

    init(app: AppModel) {
        self.app = app
        _browser = StateObject(wrappedValue: FileBrowserModel(app: app))
    }

    private var selectionBinding: Binding<MainDestination> {
        Binding(
            get: { selection },
            set: { newValue in
                selection = newValue
                if newValue == .transfers { showTransferPanel = false }
                if case .browser(let place) = newValue {
                    if browser.place == place { browser.reload() } else { browser.go(place) }
                }
            }
        )
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 205, ideal: 230, max: 280)
        } detail: {
            HStack(spacing: 0) {
                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showTransferPanel {
                    Divider()
                    TransferSidePanel(app: app, transfers: app.transfers, showAll: Binding(
                        get: { false },
                        set: { _ in
                            selection = .transfers
                            showTransferPanel = false
                        }
                    )) { showTransferPanel = false }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .navigationTitle(L("PcsuiteMirror"))
        .frame(minWidth: 940, minHeight: 580)
        .background(MainWindowPolicyBridge())
        .onAppear { initialize() }
        .onDisappear { WindowActivationPolicy.shared.setWindow("main", active: false) }
        .onChange(of: app.isConnected) { connected in
            if connected {
                if selection == .connect { selection = .browser(browser.place) }
                browser.reload()
                browser.reloadAlbums()
            }
        }
        .onChange(of: browser.place) { newPlace in
            if selection != .browser(newPlace) { selection = .browser(newPlace) }
        }
        .onChange(of: app.pendingMainSheet) { _ in consumePendingSheet() }
        .onChange(of: app.requestedMainPage) { _ in consumePendingPage() }
        .onReceive(NotificationCenter.default.publisher(for: .openMainWindowRequested)) { note in
            handleOpenNote(note)
            DispatchQueue.main.async { consumePendingRequests() }
        }
        .sheet(item: $activeSheet) { request in
            switch request.kind {
            case .sendFiles:
                SendFilesSheet(app: app, isPresented: Binding(
                    get: { activeSheet != nil },
                    set: { if !$0 { activeSheet = nil } }
                )) {
                    showTransferPanel = true
                }
            case .pairing(let method):
                PairingWizardView(app: app, isPresented: Binding(
                    get: { activeSheet != nil },
                    set: { if !$0 { activeSheet = nil } }
                ), initialMethod: method) {
                    activeSheet = nil
                    selection = .browser(browser.place)
                    browser.reload()
                }
            }
        }
    }

    private func initialize() {
        if !didInitialize {
            didInitialize = true
            selection = app.isConnected ? .browser(browser.place) : .connect
            if app.isConnected {
                browser.reload()
                browser.reloadAlbums()
            }
        }
        consumePendingRequests()
        WindowActivationPolicy.shared.setWindow("main", active: true)
    }

    private func consumePendingRequests() {
        consumePendingPage()
        consumePendingSheet()
    }

    private func consumePendingPage() {
        guard let page = app.requestedMainPage else { return }
        app.requestedMainPage = nil
        applyMainPage(page)
    }

    private func consumePendingSheet() {
        guard activeSheet == nil, let pending = app.pendingMainSheet else { return }
        activeSheet = pending
        app.pendingMainSheet = nil
    }

    private func handleOpenNote(_ note: Notification) {
        guard let page = note.userInfo?["page"] as? String else { return }
        applyMainPage(page)
    }

    private func applyMainPage(_ page: String) {
        switch page {
        case "connect": selection = .connect
        case "overview": selection = app.isConnected ? .overview : .connect
        case "transfers":
            selection = .transfers
            showTransferPanel = false
        case "browser":
            let folder = BrowserPlace.folder(BrowserPlace.storageRoot)
            selection = .browser(folder)
            browser.selectPlace(folder)
        default: break
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            deviceHeader
            Divider()
            List(selection: selectionBinding) {
                Section(L("Phone")) {
                    if app.isConnected {
                        Label(L("Overview"), systemImage: "rectangle.grid.2x2").tag(MainDestination.overview)
                    }
                    if app.transfers.activeCount > 0 {
                        Label(L("Transfers"), systemImage: "arrow.up.arrow.down")
                            .badge(app.transfers.activeCount)
                            .tag(MainDestination.transfers)
                    } else {
                        Label(L("Transfers"), systemImage: "arrow.up.arrow.down").tag(MainDestination.transfers)
                    }
                    Label(L("Connect Phone"), systemImage: "iphone").tag(MainDestination.connect)
                }

                if app.isConnected {
                    MainSidebarSection(title: L("Locations"), expanded: $locationsExpanded) {
                        ForEach(locationItems) { item in
                            Label(item.title, systemImage: item.symbol).tag(MainDestination.browser(item.place))
                        }
                    }
                    MainSidebarSection(title: L("Categories"), expanded: $categoriesExpanded) {
                        ForEach(categoryItems) { item in
                            Label(item.title, systemImage: item.symbol).tag(MainDestination.browser(item.place))
                        }
                    }
                    if !browser.albums.isEmpty {
                        MainSidebarSection(title: L("Albums"), expanded: $albumsExpanded) {
                            ForEach(browser.albums) { album in
                                Label(album.name, systemImage: "photo.on.rectangle")
                                    .badge(Int(album.count))
                                    .tag(MainDestination.browser(.album(album)))
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()
            HStack(spacing: 8) {
                Button {
                    activeSheet = PendingMainSheet(kind: .pairing(nil))
                } label: {
                    Label(L("Add or Pair Device…"), systemImage: "plus")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                Spacer()
                Button {
                    PreferencesWindowController.shared.show(model: app)
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help(L("Settings…"))
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
        }
    }

    private var deviceHeader: some View {
        Button { showDevicePopover.toggle() } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(app.isConnected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.12))
                    Image(systemName: app.isConnected ? "iphone" : "iphone.slash")
                        .font(.system(size: 21))
                        .foregroundStyle(app.isConnected ? Color.accentColor : Color.secondary)
                }
                .frame(width: 36, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.lastDevice?.displayName ?? L("No Phone Connected"))
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                        Text(app.isConnected ? routeText : modelStateText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 2)
            }
            .padding(.horizontal, 10)
            .frame(height: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showDevicePopover, arrowEdge: .bottom) {
            DeviceSwitcherPopover(app: app, onBrowse: {
                showDevicePopover = false
                selection = .browser(browser.place)
            }, onPair: {
                showDevicePopover = false
                activeSheet = PendingMainSheet(kind: .pairing(nil))
            })
        }
    }

    private var statusColor: Color {
        if app.isConnected { return .green }
        if app.isBusy || app.isReconnecting { return .orange }
        return .secondary
    }

    private var routeText: String {
        if let route = app.lastDevice?.routeLabel { return route }
        return L("Connected")
    }

    private var modelStateText: String {
        if case .failed = app.state { return L("Connection failed") }
        return app.statusText
    }

    // MARK: Detail

    @ViewBuilder private var detailContent: some View {
        switch selection {
        case .overview:
            if app.isConnected {
                OverviewPage(app: app, onBrowse: { place in
                    selection = .browser(place)
                    browser.selectPlace(place)
                }, onPair: {
                    activeSheet = PendingMainSheet(kind: .pairing(nil))
                }, onSend: {
                    activeSheet = PendingMainSheet(kind: .sendFiles)
                }, showTransferPanel: $showTransferPanel)
            } else {
                ConnectionHomePage(app: app, onPair: { method in
                    activeSheet = PendingMainSheet(kind: .pairing(method))
                })
            }
        case .transfers:
            TransferCenterPage(app: app, transfers: app.transfers, onSend: {
                activeSheet = PendingMainSheet(kind: .sendFiles)
            })
        case .connect:
            ConnectionHomePage(app: app, onPair: { method in
                activeSheet = PendingMainSheet(kind: .pairing(method))
            })
        case .browser(let place):
            FileBrowserContentView(app: app, model: browser, showTransferPanel: $showTransferPanel)
                .onAppear {
                    if browser.place != place { browser.selectPlace(place) }
                }
        }
    }
}

private struct DeviceSwitcherPopover: View {
    @ObservedObject var app: AppModel
    let onBrowse: () -> Void
    let onPair: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if app.isConnected {
                Button(app.pictureShowing ? L("Stop mirroring") : L("Start mirroring")) {
                    if app.pictureShowing { app.closeMirror() } else { app.openMirror() }
                }
                Button(L("Browse Files")) { onBrowse() }
                Button(L("Disconnect")) { app.disconnect() }
            }
            if !app.knownDevices.isEmpty {
                Divider().padding(.vertical, 4)
                Text(L("Saved Phones")).font(.caption).foregroundStyle(.secondary)
                ForEach(app.knownDevices) { dev in
                    Button {
                        if !(app.isConnected && app.activeDeviceId == dev.id) { app.connectAuto(dev) }
                    } label: {
                        HStack {
                            Text(dev.menuLabel)
                            Spacer()
                            if app.isConnected && app.activeDeviceId == dev.id {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 4)
                }
            }
            Divider().padding(.vertical, 4)
            Button(L("Add or Pair Device…")) { onPair() }
        }
        .padding(14)
        .frame(width: 250, alignment: .leading)
    }
}

private struct MainSidebarSection<Content: View>: View {
    let title: String
    @Binding var expanded: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if #available(macOS 14.0, *) {
            Section(isExpanded: $expanded) { content } header: { Text(title) }
        } else {
            Section { content } header: { Text(title) }
        }
    }
}

// MARK: - Overview page

struct OverviewPage: View {
    @ObservedObject var app: AppModel
    let onBrowse: (BrowserPlace) -> Void
    let onPair: () -> Void
    let onSend: () -> Void
    @Binding var showTransferPanel: Bool

    private var storageValues: (available: Double, total: Double)? {
        guard let info = app.deviceInfo,
              let a = Double(info.availableStorageGB),
              let t = Double(info.totalStorageGB), t > 0 else { return nil }
        return (a, t)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(L("Overview")).font(.title2.weight(.semibold))
                    Spacer()
                    Button(L("Send Files"), action: onSend)
                        .buttonStyle(.borderedProminent)
                }
                deviceCard

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    quickButton(L("Browse Files"), symbol: "folder") {
                        onBrowse(.folder(BrowserPlace.storageRoot))
                    }
                    quickButton(L("Send Files"), symbol: "square.and.arrow.up", action: onSend)
                    quickButton(app.pictureShowing ? L("Stop Mirroring") : L("Start Mirroring"),
                                symbol: app.pictureShowing ? "stop.circle" : "play.rectangle") {
                        if app.pictureShowing { app.closeMirror() } else { app.openMirror() }
                    }
                    quickButton(L("Pair Another Phone"), symbol: "plus.circle", action: onPair)
                }

                if app.clipboardLink == .down && !app.audioOnly {
                    TipBanner(L("Clipboard currently syncs text only; image sync is unavailable."),
                              details: L("The phone did not connect back to the image clipboard relay on this session. Reconnecting the phone usually restores image sync."),
                              kind: .warning)
                }
                if app.cloudAccountActive && app.cloudAuthExpired {
                    VStack(alignment: .leading, spacing: 8) {
                        TipBanner(L("vivo account session expired."),
                                  details: L("Sign in again to refresh the account phone list and receive cloud transfers."),
                                  kind: .warning)
                        Button(L("Sign in Again")) { app.reloginVivoAccount() }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(L("Transfers")).font(.headline)
                        Spacer()
                        Button(L("See All")) { showTransferPanel = true }
                            .buttonStyle(.borderless).font(.callout)
                    }
                    if app.transfers.items.isEmpty {
                        TipBanner(L("Drop files on the menu bar icon or into this window to send them."),
                                  details: L("Files sent from the phone via Quick Share, EasyShare or Cloud Transfer are saved automatically to ") + Store.fileSaveDir,
                                  kind: .info)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(app.transfers.items.prefix(5)) { item in
                                TransferRowView(item: item, center: app.transfers)
                                    .padding(.horizontal, 10)
                                Divider()
                            }
                        }
                        .background(Color.secondary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            .padding(22)
        }
    }

    private var deviceCard: some View {
        HStack(spacing: 16) {
            Image(systemName: "iphone.gen3")
                .font(.system(size: 40))
                .foregroundStyle(Color.accentColor)
                .frame(width: 58, height: 66)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 6) {
                Text(app.deviceInfo?.name ?? app.lastDevice?.displayName ?? L("Phone"))
                    .font(.title3.weight(.semibold))
                if let info = app.deviceInfo, info.osVersion.isEmpty == false {
                    Text("Android \(info.androidVersion) · \(info.osVersion)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let s = storageValues {
                    ProgressView(value: max(0, min(1, (s.total - s.available) / s.total)))
                        .frame(maxWidth: 260)
                    Text(String(format: L("Available %.2f GB of %.0f GB"), s.available, s.total))
                        .font(.caption).foregroundStyle(.secondary)
                } else if let info = app.deviceInfo {
                    Text(info.storageSummary).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if app.connectedOverUSB {
                Button(L("Back Up Phone…")) { app.openPhoneBackup() }
            }
            Button(L("Disconnect")) { app.disconnect() }
        }
        .padding(16)
        .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }

    private func quickButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.title2).foregroundStyle(Color.accentColor)
                Text(title).font(.callout).lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 72)
            .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Connect / saved phones page

struct ConnectionHomePage: View {
    @ObservedObject var app: AppModel
    let onPair: (PairingMethod?) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Connect a phone")).font(.title2.weight(.semibold))
                    Text(app.isConnected
                         ? String(format: L("Currently connected to %@"), app.lastDevice?.displayName ?? L("Phone"))
                         : L("Choose a way to connect, or pick a phone you have used before."))
                        .font(.callout).foregroundStyle(.secondary)
                }

                if app.isBusy || app.isReconnecting || app.isWaitingForPhone {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(app.statusText).font(.callout).lineLimit(1)
                        Spacer()
                        Button(L("Cancel")) { app.cancelConnect() }
                    }
                    .padding(10)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                }

                if case .failed(let message) = app.state {
                    TipBanner(L("The last connection attempt failed."),
                              details: message, kind: .error)
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    entryButton(L("Scan QR Code"), subtitle: L("Same Wi-Fi, no account needed"), symbol: "qrcode") {
                        onPair(.qr)
                    }
                    entryButton(L("USB Cable"), subtitle: L("Plug in and authorize"), symbol: "cable.connector") {
                        onPair(.usb)
                    }
                    entryButton(L("vivo Account"), subtitle: L("Optional · device list and cloud transfer"), symbol: "person.crop.circle") {
                        onPair(.account)
                    }
                    entryButton(L("Manual IP"), subtitle: L("Advanced · known phone address"), symbol: "network") {
                        onPair(.ip)
                    }
                }

                TipBanner(L("You can still receive files sent to this Mac in the background."),
                          details: L("EasyShare and cloud transfer receivers run for the whole app lifetime. Files are saved to ") + Store.fileSaveDir,
                          kind: .info)

                if !app.knownDevices.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Saved Phones")).font(.headline)
                        VStack(spacing: 0) {
                            ForEach(app.knownDevices) { dev in
                                deviceRow(dev)
                                if dev.id != app.knownDevices.last?.id { Divider().padding(.leading, 46) }
                            }
                        }
                        .background(Color.secondary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                    }
                }

                if app.cloudAccountActive {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(L("Phones on this account")).font(.headline)
                            Spacer()
                            Button(L("Refresh")) { app.refreshCloudPhones() }
                                .buttonStyle(.borderless)
                        }
                        if app.cloudPhones.isEmpty {
                            Text(L("No phones listed yet.")).font(.callout).foregroundStyle(.secondary)
                        } else {
                            ForEach(app.cloudPhones) { phone in
                                HStack {
                                    Image(systemName: "iphone").foregroundStyle(Color.accentColor)
                                    VStack(alignment: .leading) {
                                        Text(phone.name.isEmpty ? phone.model : phone.name)
                                        Text(phone.ip).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button(L("Connect")) { app.connectCloud(phone) }
                                        .disabled(phone.ip.isEmpty)
                                }
                                .padding(.vertical, 5)
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private func entryButton(_ title: String, subtitle: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.title2).foregroundStyle(Color.accentColor).frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).foregroundStyle(.primary)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
            }
            .padding(14)
            .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    private func deviceRow(_ dev: KnownDevice) -> some View {
        let active = app.isConnected && app.activeDeviceId == dev.id
        return HStack(spacing: 12) {
            Image(systemName: "iphone.circle").font(.title2).foregroundStyle(active ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(dev.menuLabel).font(.callout.weight(.medium))
                Text(deviceAddressText(dev)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if active {
                Text(L("Connected")).font(.caption).foregroundStyle(.green)
            } else {
                Button(L("Connect")) { app.connectAuto(dev) }
            }
        }
        .padding(12)
        .contentShape(Rectangle())
        .onTapGesture { if !active { app.connectAuto(dev) } }
        .contextMenu {
            Button(L("Connect")) { app.connectAuto(dev) }
            Divider()
            Button(dev.tailscale == nil ? L("Set Tailscale address…") : L("Change Tailscale address…")) {
                if let ip = promptForTailscaleIP(default: dev.tailscale ?? "") { app.setTailscaleIP(dev, ip) }
            }
            Button(L("Forget this device"), role: .destructive) { app.forget(dev) }
        }
    }

    private func deviceAddressText(_ dev: KnownDevice) -> String {
        var parts: [String] = []
        if let ip = dev.lastIP, !ip.isEmpty { parts.append(ip) }
        if let ts = dev.tailscale { parts.append("Tailscale " + ts) }
        return parts.isEmpty ? (dev.lastTransport == .usb ? L("Last connected via USB") : dev.id) : parts.joined(separator: " · ")
    }
}
