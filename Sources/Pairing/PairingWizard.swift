import SwiftUI
import AppKit
import Darwin

enum PairingMethod: String, Identifiable {
    case qr, usb, account, ip
    var id: String { rawValue }

    var title: String {
        switch self {
        case .qr: return L("Scan QR Code")
        case .usb: return L("USB Cable")
        case .account: return L("vivo Account")
        case .ip: return L("Manual IP")
        }
    }
}

enum PairStage: Equatable {
    case idle
    case qrLoading
    case qrWaiting
    case phoneFound(String, String)
    case connecting
    case succeeded
    case qrExpired
    case failed(String)
}

final class PairingWizardModel: ObservableObject {
    let app: AppModel

    @Published var stage: PairStage = .idle
    @Published var qrURL = ""
    @Published var qrSecondsLeft = 180
    @Published var localIP = ""
    @Published var ipText = Store.lanIP

    @Published var usbReady = 0
    @Published var usbUnauthorized = 0
    @Published var usbOther = 0
    @Published var usbError = ""

    private var qrDeadline: Date?
    private var qrTimer: Timer?
    private var usbTimer: Timer?
    private var attemptActive = false
    private var usbProbeInFlight = false

    init(app: AppModel) {
        self.app = app
    }

    deinit {
        qrTimer?.invalidate()
        usbTimer?.invalidate()
    }

    var isConnectingStage: Bool {
        switch stage {
        case .phoneFound, .connecting: return true
        default: return false
        }
    }

    func beginQR() {
        stopQRTimer()
        stage = .qrLoading
        qrURL = ""
        qrSecondsLeft = 180
        qrDeadline = nil
        attemptActive = true
        let chosen = localIP
        app.pairQRInline(localIP: chosen, onQR: { [weak self] url in
            guard let self, self.attemptActive else { return }
            self.qrURL = url
            self.qrDeadline = Date().addingTimeInterval(180)
            self.qrSecondsLeft = 180
            if self.stage == .qrLoading { self.stage = .qrWaiting }
            self.startQRTimer()
        }, onPhoneFound: { [weak self] name, ip in
            guard let self, self.attemptActive else { return }
            self.qrStageFound(name: name, ip: ip)
        })
    }


    private func qrStageFound(name: String, ip: String) {
        guard attemptActive else { return }
        stopQRTimer()
        stage = .phoneFound(name.isEmpty ? L("Phone") : name, ip)
    }

    func beginUSB() {
        stage = .connecting
        attemptActive = true
        app.connectUSB()
    }

    func beginIP() {
        let value = ipText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        ipText = value
        app.lanIP = value
        stage = .connecting
        attemptActive = true
        app.connectLAN()
    }

    func beginAccountPhone(_ phone: CloudDevice) {
        stage = .connecting
        attemptActive = true
        app.connectCloud(phone)
    }

    func handleAppState(_ state: ConnState) {
        guard attemptActive else { return }
        switch state {
        case .connected:
            attemptActive = false
            stopQRTimer()
            stage = .succeeded
        case .failed(let message):
            attemptActive = false
            stopQRTimer()
            stage = .failed(message)
        default:
            break
        }
    }

    func cancelActive() {
        attemptActive = false
        stopQRTimer()
        stopUSBMonitoring()
        if !app.isConnected {
            app.cancelConnect()
        } else if isConnectingStage {
            app.cancelConnect()
        }
        stage = .idle
    }

    func startUSBMonitoring() {
        stopUSBMonitoring()
        probeUSBNow()
        usbTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.probeUSBNow()
        }
    }

    func stopUSBMonitoring() {
        usbTimer?.invalidate()
        usbTimer = nil
    }

    private func probeUSBNow() {
        guard !usbProbeInFlight else { return }
        usbProbeInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try ADB.deviceSummary() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.usbProbeInFlight = false
                switch result {
                case .success(let s):
                    self.usbReady = s.ready
                    self.usbUnauthorized = s.unauthorized
                    self.usbOther = s.other
                    self.usbError = ""
                case .failure(let error):
                    self.usbReady = 0
                    self.usbUnauthorized = 0
                    self.usbError = error.localizedDescription
                }
            }
        }
    }

    private func startQRTimer() {
        stopQRTimer()
        qrTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let deadline = self.qrDeadline else { return }
            let left = Int(ceil(deadline.timeIntervalSinceNow))
            self.qrSecondsLeft = max(0, left)
            if left <= 0 {
                self.stopQRTimer()
                self.attemptActive = false
                self.stage = .qrExpired
                self.app.cancelConnect()
            }
        }
    }

    private func stopQRTimer() {
        qrTimer?.invalidate()
        qrTimer = nil
        qrDeadline = nil
    }

    static var localIPv4Addresses: [String] {
        var results: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            defer { cur = p.pointee.ifa_next }
            let flags = Int32(p.pointee.ifa_flags)
            guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  (flags & IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(MemoryLayout<sockaddr_in>.size)
            if getnameinfo(addr, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let s = String(cString: host)
                if !results.contains(s) { results.append(s) }
            }
        }
        return results.sorted()
    }
}

struct PairingWizardView: View {
    @ObservedObject var app: AppModel
    @Binding var isPresented: Bool
    var initialMethod: PairingMethod? = nil
    var onOpenFiles: () -> Void

    @StateObject private var model: PairingWizardModel
    @StateObject private var accountCloud: VivoCloudModel
    @State private var method: PairingMethod? = nil
    @State private var accountSignedIn = VivoAccount.isSignedIn
    @State private var showReplaceConfirm = false
    @State private var pendingStart: (() -> Void)?

    init(app: AppModel, isPresented: Binding<Bool>, initialMethod: PairingMethod? = nil,
         onOpenFiles: @escaping () -> Void) {
        self._app = ObservedObject(wrappedValue: app)
        self._isPresented = isPresented
        self.initialMethod = initialMethod
        self.onOpenFiles = onOpenFiles
        _model = StateObject(wrappedValue: PairingWizardModel(app: app))
        _accountCloud = StateObject(wrappedValue: VivoCloudModel())
    }

    private var stepIndex: Int {
        if method == nil { return 1 }
        if model.stage == .succeeded { return 3 }
        return 2
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if method != nil && method != .account && model.stage != .succeeded {
                Divider()
                footer
            }
        }
        .frame(width: 720, height: 640)
        .onAppear {
            accountSignedIn = VivoAccount.isSignedIn
            if let initialMethod { select(initialMethod) }
        }
        .onChange(of: app.state) { model.handleAppState($0) }
        .onReceive(NotificationCenter.default.publisher(for: .vivoAccountDidChange)) { _ in
            accountSignedIn = VivoAccount.isSignedIn
        }
        .onDisappear {
            if model.stage != .succeeded { model.cancelActive() }
        }
        .alert(L("Disconnect current phone?"), isPresented: $showReplaceConfirm) {
            Button(L("Continue")) {
                let action = pendingStart
                pendingStart = nil
                action?()
            }
            Button(L("Cancel"), role: .cancel) { pendingStart = nil }
        } message: {
            Text(String(format: L("Starting a new connection will disconnect %@."), app.lastDevice?.displayName ?? L("the current phone")))
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if method != nil {
                Button { goBack() } label: {
                    Label(L("Back"), systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            } else {
                Text(L("Connect Phone")).font(.headline)
            }
            Spacer()
            HStack(spacing: 6) {
                stepPill(1, L("Choose Method"))
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                stepPill(2, L("Confirm on Phone"))
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                stepPill(3, L("Connected"))
            }
            Spacer()
            Button { dismissWizard() } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .help(L("Close"))
        }
        .padding(.horizontal, 18)
        .frame(height: 52)
    }

    private func stepPill(_ index: Int, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text("\(index)")
                .font(.caption2.weight(.bold))
                .frame(width: 18, height: 18)
                .background(stepIndex >= index ? Color.accentColor : Color.secondary.opacity(0.2), in: Circle())
                .foregroundStyle(stepIndex >= index ? Color.white : Color.secondary)
            Text(label)
                .font(.caption)
                .foregroundStyle(stepIndex == index ? .primary : .secondary)
        }
    }

    @ViewBuilder private var content: some View {
        if let method {
            switch method {
            case .qr: qrPane
            case .usb: usbPane
            case .account: accountPane
            case .ip: ipPane
            }
        } else {
            choicePane
        }
    }

    private var choicePane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("How do you want to connect?"))
                        .font(.title3.weight(.semibold))
                    Text(L("Local connection needs no vivo account."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible())], spacing: 12) {
                    methodCard(.qr, symbol: "qrcode", badge: L("Recommended")) {
                        select(.qr)
                    }
                    methodCard(.usb, symbol: "cable.connector", badge: nil) {
                        select(.usb)
                    }
                    methodCard(.account, symbol: "person.crop.circle.badge.checkmark", badge: L("Optional")) {
                        select(.account)
                    }
                    methodCard(.ip, symbol: "network", badge: L("Advanced")) {
                        select(.ip)
                    }
                }

                TipBanner(L("Not sure which one to pick? Scan the QR code over Wi-Fi."),
                          details: L("Local QR pairing works on the same Wi-Fi without signing in to a vivo account. USB is useful when Wi-Fi is unavailable or isolated. Signing in to a vivo account adds the account phone list and cloud transfer, which also works across different networks."),
                          kind: .info)
            }
            .padding(24)
        }
    }

    private func methodCard(_ m: PairingMethod, symbol: String, badge: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 26))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(m.title).font(.headline).foregroundStyle(.primary)
                        if let badge {
                            Text(badge)
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                    }
                    Text(methodSubtitle(m))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.1)))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    private func methodSubtitle(_ m: PairingMethod) -> String {
        switch m {
        case .qr: return L("Same Wi-Fi, scan with vivo Office Suite on the phone")
        case .usb: return L("Plug in a cable and allow USB debugging")
        case .account: return L("Account phone list and cloud transfer")
        case .ip: return L("Enter a known phone IP on your network")
        }
    }

    private var qrPane: some View {
        VStack(spacing: 14) {
            HStack(alignment: .center, spacing: 26) {
                qrVisual
                    .frame(width: 248, height: 248)

                VStack(alignment: .leading, spacing: 12) {
                    switch model.stage {
                    case .qrLoading:
                        statusLine(L("Generating QR code…"), active: true)
                        TipBanner(L("Preparing a local pairing service on this Mac."),
                                  details: L("Keep this window open. Once the code appears, scan it with vivo Office Suite on your phone."),
                                  kind: .info)
                    case .qrWaiting:
                        statusLine(String(format: L("Waiting for scan · %lld s"), model.qrSecondsLeft), active: true)
                        TipBanner(L("Open vivo Office Suite → Scan to connect on your phone."),
                                  details: L("Make sure this Mac and the phone are on the same Wi-Fi. Point the phone camera or the in-app scanner at this QR code and confirm on the phone. Do not close this sheet while pairing."),
                                  kind: .info)
                    case .phoneFound(let name, let ip):
                        statusLine(String(format: L("Found %@, connecting…"), name), active: true)
                        TipBanner(L("Phone responded and is signing in."),
                                  details: "\(name) · \(ip)",
                                  kind: .info)
                    case .connecting:
                        statusLine(L("Connecting…"), active: true)
                        TipBanner(L("Session is starting up."),
                                  details: L("The phone and Mac are exchanging keys and opening the control and file channels."),
                                  kind: .info)
                    case .qrExpired:
                        TipBanner(L("The QR code has expired."),
                                  details: L("Each pairing code is valid for about 3 minutes. Generate a fresh code and scan again."),
                                  kind: .warning)
                    case .failed(let message):
                        TipBanner(L("Pairing didn't finish. You can refresh the code and try again."),
                                  details: message, kind: .error)
                    case .idle, .succeeded:
                        statusLine(L("Ready"), active: false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            DisclosureGroup(L("Network address on this Mac")) {
                HStack {
                    Picker(L("Local IP"), selection: $model.localIP) {
                        Text(L("Automatic (recommended)")).tag("")
                        ForEach(PairingWizardModel.localIPv4Addresses, id: \.self) { ip in
                            Text(ip).tag(ip)
                        }
                    }
                    .labelsHidden()
                    if model.stage != .qrLoading {
                        Button(L("Apply")) { guardedStart { model.beginQR() } }
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if model.stage == .qrExpired || isFailure {
                Button(L("Refresh QR Code")) { guardedStart { model.beginQR() } }
                    .buttonStyle(.borderedProminent)
            } else if model.stage == .idle {
                Button(L("Generate QR Code")) { guardedStart { model.beginQR() } }
                    .buttonStyle(.borderedProminent)
            }
            Spacer(minLength: 0)
        }
        .padding(22)
    }

    private var qrVisual: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(Color.white)
                .shadow(color: .black.opacity(0.08), radius: 5, y: 2)
            if case .phoneFound = model.stage {
                VStack(spacing: 8) {
                    Image(systemName: "iphone.gen3").font(.system(size: 44)).foregroundStyle(.blue)
                    ProgressView().controlSize(.small)
                }
            } else if case .connecting = model.stage {
                ProgressView().controlSize(.large)
            } else if model.qrURL.isEmpty || model.stage == .qrLoading {
                ProgressView()
            } else if model.stage == .qrExpired {
                VStack(spacing: 10) {
                    Image(systemName: "qrcode").font(.system(size: 64)).foregroundStyle(.tertiary)
                    Text(L("Expired")).font(.caption).foregroundStyle(.secondary)
                }
            } else if let img = qrImage(from: model.qrURL, px: 480) {
                Image(nsImage: img)
                    .interpolation(.none)
                    .resizable()
                    .padding(12)
            }
        }
    }

    private var usbPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 10) {
                usbCheckRow(L("Phone connected over USB"), ok: usbTotal > 0, active: usbTotal == 0)
                usbCheckRow(L("USB debugging allowed on phone"), ok: model.usbReady > 0, active: model.usbReady == 0)
                usbCheckRow(L("Session connected"), ok: model.stage == .succeeded, active: model.stage == .connecting)
            }
            .padding(14)
            .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))

            if !model.usbError.isEmpty {
                TipBanner(L("Couldn't run adb to inspect the USB connection."), details: model.usbError, kind: .error)
            } else if model.usbReady > 1 {
                TipBanner(L("More than one authorized Android device was found."),
                          details: L("USB connection currently picks the device on the default adb path and cannot choose by serial number. Please leave only the phone you want connected, then try again."),
                          kind: .warning)
            } else if model.usbUnauthorized > 0 {
                TipBanner(L("Unlock the phone and allow USB debugging in its prompt."),
                          details: L("On the phone dialog choose Allow (optionally Always allow from this computer). If no dialog appears, toggle USB debugging off and on in Developer options, then reconnect the cable."),
                          kind: .warning)
            } else if model.usbReady == 1 {
                TipBanner(L("USB is ready."), details: L("Click Connect USB to start the session. File browsing, mirroring and clipboard features all use this connection."),
                          kind: .success)
            } else {
                TipBanner(L("Connect your phone with a USB cable."),
                          details: L("Make sure the phone has the vivo Office Suite app installed, USB debugging is enabled in Developer options, and the cable supports data."),
                          kind: .info)
            }

            if case .failed(let msg) = model.stage {
                TipBanner(L("USB connection failed."), details: msg, kind: .error)
            }

            HStack {
                Button(L("Check Again")) { model.startUSBMonitoring() }
                Spacer()
                Button(L("Connect USB")) { guardedStart { model.beginUSB() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.usbReady != 1 || model.stage == .connecting)
            }
            Spacer()
        }
        .padding(24)
        .onAppear { model.startUSBMonitoring() }
        .onDisappear { model.stopUSBMonitoring() }
    }

    private var usbTotal: Int { model.usbReady + model.usbUnauthorized + model.usbOther }

    private func usbCheckRow(_ title: String, ok: Bool, active: Bool) -> some View {
        HStack {
            if ok {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else if active && (title == L("Session connected") || model.stage == .connecting) {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "circle.dashed").foregroundStyle(.secondary)
            }
            Text(title).font(.callout)
            Spacer()
        }
    }

    private var accountPane: some View {
        VStack(spacing: 10) {
            if !accountSignedIn {
                TipBanner(L("Sign in with your phone's vivo account app."),
                          details: L("This switches the app to vivo account mode, fills in the account openID and clipboard id, and registers this Mac. Local USB/QR pairing does not require signing in."),
                          kind: .info)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                VivoLoginView(
                    onResult: { result in
                        accountCloud.finishLogin(result)
                    },
                    onCancel: { goBack() }
                )
                .frame(maxWidth: .infinity, alignment: .center)
            } else {
                AccountPhoneListPane(app: app, cloud: accountCloud, onConnect: { phone in
                    guardedStart { model.beginAccountPhone(phone) }
                }, onDone: { dismissWizard() })

                if case .failed(let message) = model.stage {
                    TipBanner(L("Connection failed."), details: message, kind: .error)
                        .padding(.horizontal, 20)
                } else if model.stage == .connecting {
                    TipBanner(L("Connecting to phone…"), details: app.statusText, kind: .info)
                        .padding(.horizontal, 20)
                }
            }
        }
    }

    private var ipPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Phone IP address")).font(.headline)
            TextField("192.168.x.x", text: $model.ipText)
                .textFieldStyle(.roundedBorder)
                .font(.title3)

            TipBanner(L("Manual IP works best for a phone that has already paired with this Mac."),
                      details: L("Typing an IP only tells the Mac where to dial. A brand-new phone may still need an account openID or pairing token; use QR code pairing or USB first in that case. Tailscale addresses for remembered phones can be set from the device menu."),
                      kind: Store.openID.isEmpty ? .warning : .info)

            if case .failed(let message) = model.stage {
                TipBanner(L("Couldn't connect to that address."), details: message, kind: .error)
            }

            HStack {
                Spacer()
                Button(L("Connect")) { guardedStart { model.beginIP() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.ipText.trimmingCharacters(in: .whitespaces).isEmpty || model.stage == .connecting)
            }
            Spacer()
        }
        .padding(26)
    }

    private var isFailure: Bool {
        if case .failed = model.stage { return true }
        return false
    }

    private var footer: some View {
        HStack {
            if model.stage == .qrWaiting || model.isConnectingStage {
                Button(L("Cancel Connection")) { model.cancelActive(); goBack() }
            }
            Spacer()
            Text(L("You can also connect later from the menu bar icon."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .frame(height: 44)
    }

    private func statusLine(_ text: String, active: Bool) -> some View {
        HStack(spacing: 7) {
            if active { ProgressView().controlSize(.small) }
            Text(text).font(.headline)
        }
    }

    private func select(_ m: PairingMethod) {
        model.cancelActive()
        method = m
        switch m {
        case .qr: guardedStart { model.beginQR() }
        case .usb: model.startUSBMonitoring()
        case .account:
            if accountCloud.mode != .vivoAccount { accountCloud.setMode(.vivoAccount) }
            accountCloud.syncFromStore()
            accountSignedIn = accountCloud.signedIn
        default: break
        }
    }

    private func goBack() {
        if model.stage == .succeeded {
            dismissWizard()
            return
        }
        model.cancelActive()
        method = nil
    }

    private func dismissWizard() {
        if model.stage != .succeeded { model.cancelActive() }
        isPresented = false
    }

    private func guardedStart(_ action: @escaping () -> Void) {
        if app.isConnected {
            pendingStart = action
            showReplaceConfirm = true
        } else {
            action()
        }
    }
}

private struct AccountPhoneListPane: View {
    @ObservedObject var app: AppModel
    @ObservedObject var cloud: VivoCloudModel
    let onConnect: (CloudDevice) -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Phones on your account")).font(.headline)
                    Text(VivoAccount.openID).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button(L("Refresh")) { app.refreshCloudPhones() }
            }
            .padding(.horizontal, 22).padding(.top, 16)

            if app.cloudAuthExpired {
                TipBanner(L("vivo account session expired. Sign in again."),
                          details: L("Open Settings → Account to sign in again."),
                          kind: .warning)
                    .padding(.horizontal, 22)
            }

            if cloud.busy || (!cloud.registered && !cloud.status.isEmpty) {
                TipBanner(cloud.status, details: cloud.busy ? L("This Mac is being registered with the connection centre. You can also wait a moment and refresh the list.") : "",
                          kind: cloud.busy ? .info : .warning)
                    .padding(.horizontal, 22)
            }

            if app.cloudPhones.isEmpty {
                Spacer()
                ContentUnavailableViewCompat(
                    title: L("No phones listed yet"),
                    symbol: "iphone",
                    detail: L("Open vivo Office Suite on a phone signed into the same account, then tap Refresh.")
                )
                Spacer()
            } else {
                List {
                    ForEach(app.cloudPhones) { phone in
                        HStack {
                            Image(systemName: "iphone").foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(phone.name.isEmpty ? phone.model : phone.name)
                                Text(phone.ip.isEmpty ? L("No address reported") : phone.ip)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(L("Connect")) { onConnect(phone) }
                                .disabled(phone.ip.isEmpty)
                        }
                        .padding(.vertical, 4)
                    }
                }
                .listStyle(.inset)
            }

            Divider()
            HStack {
                Button(L("Finish for Now")) { onDone() }
                Spacer()
                Text(L("Cloud transfer works in the background once signed in."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 22).padding(.bottom, 12)
        }
    }
}
