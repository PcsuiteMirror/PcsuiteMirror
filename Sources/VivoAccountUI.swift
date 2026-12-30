import SwiftUI
import AppKit
import WebKit

// MARK: - Sign-in

/// The vendor's own login page, which is what the official desktop client embeds
/// too. We load it in a hidden `WKWebView`, auto-switch it to the QR tab, and
/// surface the QR code + scan status in a native SwiftUI view (with a button to
/// reveal the full web page if needed). No password is ever seen by this app.
///
/// On success the page navigates to `redirectURL` and puts the credentials in a
/// single hidden input, `&`-separated, in this fixed order:
///
///     openid & vivotoken & deviceid & regioncode & checksum & cloudopenid & csrftoken
///
/// Only the first two are used here. See `docs/VIVO_ACCOUNT_LOGIN.md` §2.
enum VivoLogin {
    /// Login page. `client_id=130` is the desktop-client id.
    static let loginURL =
        "https://passport.vivo.com.cn/#/login?client_id=130&redirect_uri=" +
        "https%3A%2F%2Fpsuite.vivo.com.cn%2Fvbusiness%2Faccount%2Fcookie%2FgetHtml"

    /// Where the page lands once the account is authenticated.
    static let redirectURL = "https://psuite.vivo.com.cn/vbusiness/account/cookie/getHtml"

    /// JS message handler name bridging QR state from the hidden page into Swift.
    static let messageHandlerName = "vivoQR"

    /// Credentials scraped from the landing page.
    struct Result {
        var openID: String
        var token: String
    }

    /// Parse the landing page's hidden-input payload.
    static func parse(_ payload: String) -> Result? {
        let f = payload.components(separatedBy: "&")
        guard f.count >= 2 else { return nil }
        let openID = f[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let token = f[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !openID.isEmpty, !token.isEmpty else { return nil }
        return Result(openID: openID, token: token)
    }

    /// Whether a cloud-side error string indicates the vivo account token was
    /// rejected or expired and the user must sign in again.
    static func isAuthError(_ message: String) -> Bool {
        let low = message.lowercased()
        return low.contains("sign in again")
            || low.contains("(code 1002)")
            || low.contains("(code 1015)")
            || low.contains("http 401")
            || low.contains("http 403")
            || low.contains("token (401)")
            || low.contains("token (403)")
    }

    /// Injected into `passport.vivo.com.cn`: switches the login card to QR mode
    /// once, then reports QR value / scan status / expiry back to Swift.
    ///
    /// Reads the Vue component state (`scanBox.__vue__`) first so we get the raw
    /// `scanCodeNum` string and can render a crisp CoreImage QR locally; falls
    /// back to reading the rendered `<canvas>` and DOM visibility if Vue
    /// internals ever change.
    static let extractorScript = """
    (function() {
      if (window.__pcsuiteQrBridge) return;
      window.__pcsuiteQrBridge = true;
      var switched = false;
      var lastPayload = '';

      function post(obj) {
        var s = JSON.stringify(obj);
        if (s === lastPayload) return;
        lastPayload = s;
        try {
          window.webkit.messageHandlers.\(messageHandlerName).postMessage(obj);
        } catch (e) {}
      }

      function isVisible(el) {
        if (!el) return false;
        var st = window.getComputedStyle(el);
        if (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0') return false;
        var r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      }

      function findScanVm(scanBox) {
        if (!scanBox) return null;
        if (scanBox.__vue__) return scanBox.__vue__;
        var p = scanBox.parentElement;
        while (p) {
          if (p.__vue__ && p.__vue__.$refs && p.__vue__.$refs.scanBox) {
            return p.__vue__.$refs.scanBox;
          }
          p = p.parentElement;
        }
        return null;
      }

      function tick() {
        if (location.hostname.indexOf('psuite.') !== -1) return;

        var scanBox = document.querySelector('.login-scan-box');
        if (!scanBox) {
          if (!switched) {
            var sw = document.querySelector('.login-switch');
            if (sw) {
              switched = true;
              sw.click();
            }
          }
          return;
        }

        var vm = findScanVm(scanBox);
        if (vm) {
          if (vm.needRefresh) {
            post({ state: 'expired' });
            return;
          }
          if (vm.scanSuccess) {
            var nick = (vm.scanUser && vm.scanUser.nickName) ? String(vm.scanUser.nickName) : '';
            post({ state: 'scanned', nickName: nick });
            return;
          }
          if (vm.errTip) {
            post({ state: 'error', message: String(vm.errTip) });
            return;
          }
          if (vm.qrVal) {
            post({ state: 'ready', qrText: String(vm.qrVal) });
            return;
          }
        }

        // DOM fallback if Vue internals change in a future update.
        var errArea = scanBox.querySelector('.error-area-new');
        if (isVisible(errArea)) {
          post({ state: 'expired' });
          return;
        }
        var scanName = scanBox.querySelector('.scan-name');
        if (isVisible(scanName)) {
          post({ state: 'scanned', nickName: (scanName.textContent || '').trim() });
          return;
        }
        var canvas = scanBox.querySelector('.scan-code canvas') || scanBox.querySelector('canvas');
        if (canvas && canvas.width >= 64 && canvas.height >= 64) {
          try {
            var dataUrl = canvas.toDataURL('image/png');
            if (dataUrl && dataUrl.length > 200) {
              post({ state: 'ready', dataUrl: dataUrl });
              return;
            }
          } catch (e) {}
        }
      }

      window.__pcsuiteRefreshQR = function() {
        lastPayload = '';
        var scanBox = document.querySelector('.login-scan-box');
        var vm = findScanVm(scanBox);
        if (vm && typeof vm.reInit === 'function') {
          vm.reInit(1);
          return true;
        }
        var btn = document.querySelector('.login-scan-box .error-area-new .os-pc-btn')
               || document.querySelector('.login-scan-box .scan-back span');
        if (btn) {
          btn.click();
          return true;
        }
        return false;
      };

      setInterval(tick, 400);
      tick();
    })();
    """
}

/// Extracted QR login state mirrored into native SwiftUI.
enum VivoLoginQRState: Equatable {
    case loading
    case ready(qrText: String?, pngData: Data?)
    case scanned(nickName: String)
    case expired
    case failed(String)

    /// Render the QR code as an `NSImage` — preferring CoreImage from the raw
    /// `scanCodeNum` string for crisp Retina output, falling back to the canvas PNG.
    var renderedImage: NSImage? {
        guard case .ready(let text, let png) = self else { return nil }
        if let text, !text.isEmpty, let img = qrImage(from: text, px: 480) {
            return img
        }
        if let png, let img = NSImage(data: png) {
            return img
        }
        return nil
    }
}

/// Bridges a live `WKWebView` with `VivoLoginView` so the native QR card and the
/// fallback web view share one page session without reloading on toggle.
@MainActor
final class VivoLoginBridge: ObservableObject {
    @Published var qrState: VivoLoginQRState = .loading
    @Published var webError: String?

    fileprivate weak var webView: WKWebView?
    private var loadTimeout: Timer?
    /// If the QR still hasn't appeared after this long, surface a fallback prompt
    /// so the user isn't stuck on a spinner if vivo changes the page or shows a check.
    private let extractTimeoutSeconds: TimeInterval = 15

    func startTimeout() {
        cancelTimeout()
        loadTimeout = Timer.scheduledTimer(withTimeInterval: extractTimeoutSeconds, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, case .loading = self.qrState else { return }
                self.qrState = .failed(L("Couldn't extract the QR code automatically. You can retry or switch to web login."))
            }
        }
    }

    func cancelTimeout() {
        loadTimeout?.invalidate()
        loadTimeout = nil
    }

    func update(_ next: VivoLoginQRState) {
        if next != .loading { cancelTimeout() }
        if qrState != next {
            qrState = next
            switch next {
            case .loading: break
            case .ready(let t, let png):
                log("vivo login QR: ready (\(t != nil ? "text" : "canvas \(png?.count ?? 0)B"))")
            case .scanned(let nick):
                log("vivo login QR: scanned (\(nick.isEmpty ? "unnamed" : nick))")
            case .expired:
                log("vivo login QR: expired")
            case .failed(let msg):
                log("vivo login QR: failed — \(msg)")
            }
        }
    }

    /// Ask the page to mint a fresh QR code; if the scan component isn't mounted
    /// yet, reload the login URL from scratch.
    func refreshQR() {
        webError = nil
        qrState = .loading
        startTimeout()
        guard let webView else { return }
        webView.evaluateJavaScript("window.__pcsuiteRefreshQR ? window.__pcsuiteRefreshQR() : false") { [weak self] val, _ in
            let handled = (val as? Bool) ?? false
            if !handled {
                Task { @MainActor [weak self] in self?.reloadPage() }
            }
        }
    }

    func reloadPage() {
        webError = nil
        qrState = .loading
        startTimeout()
        guard let webView, let url = URL(string: VivoLogin.loginURL) else { return }
        webView.load(URLRequest(url: url))
    }

    deinit {
        loadTimeout?.invalidate()
    }
}

/// Avoids the strong retain cycle `WKUserContentController.add(_:name:)` creates.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

/// `WKWebView` wrapper that runs vivo's login page, extracts the QR code + scan
/// state for the native UI, and reads the credentials off the landing page.
struct VivoLoginWebView: NSViewRepresentable {
    let bridge: VivoLoginBridge
    var onResult: (VivoLogin.Result) -> Void
    var onFailure: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        // A non-persistent data store means signing out here really signs out:
        // no cookie survives to auto-log-in the next attempt.
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let ucc = WKUserContentController()
        ucc.add(WeakScriptMessageHandler(context.coordinator), name: VivoLogin.messageHandlerName)
        ucc.addUserScript(WKUserScript(
            source: VivoLogin.extractorScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        config.userContentController = ucc

        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 620), configuration: config)
        web.navigationDelegate = context.coordinator
        bridge.webView = web
        bridge.startTimeout()
        if let url = URL(string: VivoLogin.loginURL) {
            web.load(URLRequest(url: url))
        }
        return web
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.stopLoading()
        nsView.navigationDelegate = nil
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: VivoLogin.messageHandlerName)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private let parent: VivoLoginWebView
        /// The landing page is reached once; don't scrape it repeatedly.
        private var finished = false

        init(_ parent: VivoLoginWebView) { self.parent = parent }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.name == VivoLogin.messageHandlerName,
                  let dict = message.body as? [String: Any],
                  let state = dict["state"] as? String else { return }

            let next: VivoLoginQRState
            switch state {
            case "ready":
                let text = dict["qrText"] as? String
                let png = (dict["dataUrl"] as? String).flatMap(Self.decodeDataURL)
                guard (text?.isEmpty == false) || png != nil else { return }
                next = .ready(qrText: text, pngData: png)
            case "scanned":
                let nick = (dict["nickName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                next = .scanned(nickName: nick)
            case "expired":
                next = .expired
            case "error":
                let msg = (dict["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                next = .failed(msg.isEmpty ? L("Couldn't load the QR code.") : msg)
            default:
                return
            }

            Task { @MainActor [bridge = parent.bridge] in
                bridge.update(next)
            }
        }

        private static func decodeDataURL(_ url: String) -> Data? {
            guard let comma = url.firstIndex(of: ",") else { return nil }
            let b64 = String(url[url.index(after: comma)...])
            return Data(base64Encoded: b64)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !finished,
                  let url = webView.url?.absoluteString,
                  url.hasPrefix(VivoLogin.redirectURL) else { return }
            finished = true

            let js = "document.querySelector('input[type=\"hidden\"]')?.value ?? ''"
            webView.evaluateJavaScript(js) { [parent] value, _ in
                guard let payload = value as? String,
                      let result = VivoLogin.parse(payload) else {
                    parent.onFailure(L("Signed in, but the page did not return the expected credentials."))
                    return
                }
                parent.onResult(result)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleLoadError(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleLoadError(error)
        }

        private func handleLoadError(_ error: Error) {
            // Redirects and SPA hash changes cancel the previous navigation (-999);
            // those are normal and must not overwrite the QR card with an error.
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
            let msg = error.localizedDescription
            Task { @MainActor [bridge = parent.bridge] in
                bridge.webError = msg
                if case .loading = bridge.qrState {
                    bridge.update(.failed(msg))
                }
            }
            parent.onFailure(msg)
        }
    }
}

/// Compact native QR sign-in host backed by a hidden `WKWebView`, with a one-click
/// toggle to reveal the full vivo web page (e.g. for password/SMS login or captcha).
struct VivoLoginView: View {
    var onResult: (VivoLogin.Result) -> Void
    var onCancel: () -> Void
    @StateObject private var bridge = VivoLoginBridge()
    @State private var showWebPage = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                // Keep one live WKWebView at desktop dimensions even while hidden so
                // layout, canvas rendering, and polling timers keep running normally.
                VivoLoginWebView(
                    bridge: bridge,
                    onResult: { r in
                        DispatchQueue.main.async {
                            bridge.cancelTimeout()
                            onResult(r)
                        }
                    },
                    onFailure: { e in
                        DispatchQueue.main.async { bridge.webError = e }
                    }
                )
                .frame(width: showWebPage ? 460 : 520, height: showWebPage ? 550 : 620)
                .opacity(showWebPage ? 1 : 0.001)
                .allowsHitTesting(showWebPage)
                .accessibilityHidden(!showWebPage)

                if !showWebPage {
                    nativeQRCard
                        .frame(width: 340, height: 390)
                        .background(Color(nsColor: .windowBackgroundColor))
                }
            }
            .frame(width: showWebPage ? 460 : 340, height: showWebPage ? 550 : 390)
            .clipped()

            if showWebPage, let err = bridge.webError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }

            Divider()
            HStack {
                Button(showWebPage ? L("Back to QR code") : L("Use web login")) {
                    showWebPage.toggle()
                }
                .buttonStyle(.link)
                .font(.caption)
                Spacer()
                Button(L("Cancel")) { onCancel() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: showWebPage ? 460 : 340)
        .onDisappear { bridge.cancelTimeout() }
    }

    private var nativeQRCard: some View {
        VStack(spacing: 14) {
            Text(L("Sign in to vivo account"))
                .font(.headline)
            Text(L("On your phone, open Settings → vivo account and scan this code."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            qrBox

            statusFooter
        }
        .padding(24)
    }

    @ViewBuilder
    private var qrBox: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.white)
                .shadow(color: .black.opacity(0.06), radius: 4, y: 1)

            switch bridge.qrState {
            case .loading:
                VStack(spacing: 10) {
                    ProgressView()
                    Text(L("Loading QR code…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

            case .ready:
                if let img = bridge.qrState.renderedImage {
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .padding(12)
                } else {
                    ProgressView()
                }

            case .scanned(let nickName):
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.green)
                    if !nickName.isEmpty {
                        Text(nickName)
                            .font(.headline)
                            .foregroundStyle(.black)
                    }
                    Text(L("Scanned — confirm on your phone"))
                        .font(.callout)
                        .foregroundStyle(.black.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                }

            case .expired:
                VStack(spacing: 10) {
                    Image(systemName: "arrow.clockwise.circle")
                        .font(.system(size: 38))
                        .foregroundStyle(.secondary)
                    Text(L("QR code expired"))
                        .font(.callout)
                        .foregroundStyle(.black.opacity(0.8))
                    Button(L("Refresh")) { bridge.refreshQR() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }

            case .failed(let msg):
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 34))
                        .foregroundStyle(.orange)
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.black.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .lineLimit(4)
                    HStack(spacing: 8) {
                        Button(L("Retry")) { bridge.reloadPage() }
                            .controlSize(.small)
                        Button(L("Use web login")) { showWebPage = true }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
            }
        }
        .frame(width: 240, height: 240)
        // The QR card is always white so the phone camera gets a clean quiet zone;
        // force light appearance inside it so buttons, spinners, and text stay readable in Dark Mode.
        .environment(\.colorScheme, .light)
    }

    @ViewBuilder
    private var statusFooter: some View {
        switch bridge.qrState {
        case .ready:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(L("Waiting for scan…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .scanned:
            Button(L("Scan with another account")) { bridge.refreshQR() }
                .buttonStyle(.link)
                .font(.caption)
        default:
            Text(" ")
                .font(.caption)
        }
    }
}

/// On-demand window hosting `VivoLoginView`, used when re-signing in straight from
/// the menu bar or an expiry notification banner without opening Settings first.
final class VivoLoginWindowController: NSObject, NSWindowDelegate {
    static let shared = VivoLoginWindowController()
    private var window: NSWindow?

    func show(onResult: @escaping (VivoLogin.Result) -> Void) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let host = NSHostingController(rootView: VivoLoginView(
            onResult: { [weak self] r in
                self?.close()
                onResult(r)
            },
            onCancel: { [weak self] in
                self?.close()
            }
        ))
        host.sizingOptions = .preferredContentSize
        let w = NSWindow(contentViewController: host)
        w.title = L("Sign in to vivo account")
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        guard let w = window else { return }
        window = nil
        w.delegate = nil
        w.close()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

// MARK: - Cloud model

/// Map a raw `PcCloudPresence.status()` string to a localized, user-facing label.
func presenceStatusLabel(_ raw: String) -> String {
    switch raw {
    case "holding": return L("Discoverable — the phone can see this Mac")
    case "connecting": return L("Connecting…")
    case "reconnecting": return L("Reconnecting…")
    case "waiting": return L("Phone not reachable — retrying")
    case "stopped", "": return L("Not held")
    default:
        if raw.hasPrefix("error: ") {
            return String(format: L("Not available: %@"), String(raw.dropFirst("error: ".count)))
        }
        return raw
    }
}

/// One device as the connection centre knows it (parsed from the core's
/// tab-separated `pcsuite_cloud_devices()` output).
struct CloudDevice: Identifiable, Equatable {
    var id: String          // cloud deviceId
    var name: String
    var model: String
    var type: Int           // 3 = PC, otherwise a phone/pad
    /// When the device last reported itself. The API exposes no online flag, so
    /// this is all there is — shown as-is rather than guessed into a status dot.
    var reportTime: String
    var ip: String
    var externalId: String

    var isPhone: Bool { type != 3 }

    static func parse(_ line: String) -> CloudDevice? {
        let f = line.components(separatedBy: "\t")
        guard f.count >= 7, !f[0].isEmpty else { return nil }
        return CloudDevice(
            id: f[0], name: f[1], model: f[2], type: Int(f[3]) ?? 0,
            reportTime: f[4], ip: f[5], externalId: f[6]
        )
    }
}

/// Drives the account tab: sign-in state and registration. The phone list lives
/// on `AppModel` (it polls it for the menu). Every FFI call here blocks on the
/// network, so it runs on a background queue.
@MainActor
final class VivoCloudModel: ObservableObject {
    @Published var mode: ConnectionMode = Store.connectionMode
    @Published var signedIn: Bool = VivoAccount.isSignedIn
    @Published var registered: Bool = Store.vivoRegistered
    @Published var busy = false
    @Published var status: String = ""
    @Published var showingLogin = false

    private let queue = DispatchQueue(label: "vivo.cloud", qos: .userInitiated)
    private var accountObserver: NSObjectProtocol?

    init() {
        accountObserver = NotificationCenter.default.addObserver(
            forName: .vivoAccountDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncFromStore() }
        }
    }

    deinit {
        if let obs = accountObserver { NotificationCenter.default.removeObserver(obs) }
    }

    func syncFromStore() {
        mode = Store.connectionMode
        signedIn = VivoAccount.isSignedIn
        registered = Store.vivoRegistered
    }

    /// This Mac's cloud device id (derived locally; no network, no account).
    var deviceID: String { pcsuite_cloud_device_id().toString() }
    var clipPcID: String { pcsuite_cloud_clip_pc_id().toString() }

    func setMode(_ m: ConnectionMode) {
        mode = m
        Store.connectionMode = m
        applyAccountToCore()
        if m == .serverless { status = "" }
        NotificationCenter.default.post(name: .vivoAccountDidChange, object: nil)
    }

    func beginLogin() {
        status = ""
        showingLogin = true
    }

    /// Store what the login page returned, hand it to the core, and — because a
    /// signed-in account supplies both — fill in the openID and clipboard PC id
    /// that serverless mode makes the user type by hand.
    func finishLogin(_ r: VivoLogin.Result) {
        showingLogin = false
        VivoAccount.save(openID: r.openID, token: r.token)
        signedIn = true

        // The account openID *is* the LAN identity openID the phone checks.
        if Store.openID != r.openID { Store.openID = r.openID }
        // clipPcId = first 6 hex of this Mac's device id; previously it had to be
        // copied out of an existing official pairing.
        let derived = clipPcID
        if !derived.isEmpty && Store.clipPcId != derived { Store.clipPcId = derived }

        applyAccountToCore()
        NotificationCenter.default.post(name: .vivoAccountDidChange, object: nil)
        status = L("Signed in.")
        register()
    }

    func signOut() {
        VivoAccount.signOut()
        signedIn = false
        registered = false
        status = L("Signed out.")
        applyAccountToCore()
        NotificationCenter.default.post(name: .vivoAccountDidChange, object: nil)
    }

    /// Register this Mac so the phone's connection centre lists it.
    func register() {
        run(L("Registering…")) {
            let id = try pcsuite_cloud_register().toString()
            return { [weak self] in
                self?.registered = true
                Store.vivoRegistered = true
                self?.status = String(format: L("Registered as %@"), String(id.prefix(12)) + "…")
            }
        }
    }

    /// Remove this Mac from the account.
    func unregister() {
        run(L("Removing…")) {
            _ = try pcsuite_cloud_unregister().toString()
            return { [weak self] in
                self?.registered = false
                Store.vivoRegistered = false
                self?.status = L("This Mac is no longer registered.")
            }
        }
    }

    /// Run a blocking FFI call off the main thread; `work` returns a main-thread
    /// closure to apply its result.
    private func run(_ label: String, _ work: @escaping () throws -> () -> Void) {
        guard !busy else { return }
        busy = true
        status = label
        queue.async {
            do {
                let apply = try work()
                DispatchQueue.main.async { self.busy = false; apply() }
            } catch {
                let msg = ffiMessage(error)
                DispatchQueue.main.async {
                    self.busy = false
                    self.status = msg
                    if VivoLogin.isAuthError(msg) {
                        NotificationCenter.default.post(name: .vivoAuthDidExpire, object: nil)
                    }
                }
            }
        }
    }
}

extension Notification.Name {
    /// Posted by the account panel after the mode or the sign-in state changes,
    /// so the app model can start or stop the account phone list.
    static let vivoAccountDidChange = Notification.Name("tech.xvanturing.vi-conn.vivoAccountDidChange")
    /// Posted when any cloud API rejects the stored vivo token (expired / invalid).
    static let vivoAuthDidExpire = Notification.Name("tech.xvanturing.vi-conn.vivoAuthDidExpire")
    /// Posted when the user clicks the "vivo account session expired" notification banner.
    static let vivoReloginRequested = Notification.Name("tech.xvanturing.vi-conn.vivoReloginRequested")
}

/// Push the mode + account into the core. Called at launch and whenever either
/// changes, so a cloud call can never run with stale credentials — or in
/// serverless mode, where the core refuses them outright.
func applyAccountToCore() {
    pcsuite_set_mode(Store.connectionMode.coreValue)
    if Store.connectionMode == .vivoAccount && VivoAccount.isSignedIn {
        // "cn" is the account's region, not the user's location. Besides the
        // connection center it now also picks the 云传输 relay host, and picking
        // the wrong one comes back as "token expired" rather than anything that
        // points at the region — so an overseas account would need this wired to
        // a real value before cloud transfer works for it.
        pcsuite_cloud_set_account(VivoAccount.openID, VivoAccount.token, "cn")
    } else {
        pcsuite_cloud_set_account("", "", "")
    }
}

// MARK: - Account tab

/// The mode switch plus, in account mode, sign-in / registration and the phones
/// on the account (the same list the menu shows, owned by `AppModel`).
struct AccountTab: View {
    @ObservedObject var appModel: AppModel
    @StateObject private var model = VivoCloudModel()

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker(L("Mode"), selection: Binding(
                        get: { model.mode }, set: { model.setMode($0) }
                    )) {
                        ForEach(ConnectionMode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.radioGroup)
                    TipBanner(model.mode == .serverless ? L("Works locally without a vivo account.") : L("Adds account phones and cloud transfer."),
                              details: model.mode.blurb, kind: .info).tipFormRow()
                } header: {
                    Text(L("Connection mode"))
                }

                if model.mode == .vivoAccount {
                    Section {
                        if model.signedIn {
                            if appModel.cloudAuthExpired {
                                TipBanner(L("vivo account session expired."),
                                          details: L("Session expired — sign in again to keep cloud transfer and account sync working."),
                                          kind: .warning).tipFormRow()
                            }
                            LabeledContent(L("Account")) {
                                Text(VivoAccount.openID).textSelection(.enabled)
                            }
                            LabeledContent(L("This Mac")) {
                                Text(model.registered ? L("Registered") : L("Not registered"))
                                    .foregroundStyle(model.registered ? .green : .secondary)
                            }
                            HStack {
                                if appModel.cloudAuthExpired {
                                    Button(L("Sign in again…")) { model.beginLogin() }
                                        .buttonStyle(.borderedProminent)
                                        .disabled(model.busy)
                                } else {
                                    Button(model.registered ? L("Re-register") : L("Register this Mac")) {
                                        model.register()
                                    }
                                    .disabled(model.busy)
                                    if model.registered {
                                        Button(L("Remove")) { model.unregister() }
                                            .disabled(model.busy)
                                    }
                                }
                                Spacer()
                                Button(L("Sign out")) { model.signOut() }
                                    .disabled(model.busy)
                            }
                        } else {
                            Button(L("Sign in by QR code…")) { model.beginLogin() }
                                .disabled(model.busy)
                            Text(L("Shows a QR code to scan with your phone."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !model.status.isEmpty {
                            HStack(spacing: 6) {
                                if model.busy { ProgressView().controlSize(.small) }
                                Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        TipBanner(L("Registration lets account phones find this Mac."),
                                  details: L("Registering publishes this Mac's name, model and LAN address to vivo so your phone can list it. Signing in also fills in the openID and clipboard PC id automatically."),
                                  kind: .info).tipFormRow()
                    } header: {
                        Text(L("vivo account"))
                    }

                    if model.signedIn {
                        Section {
                            if appModel.cloudPhones.isEmpty {
                                Text(L("No phones listed yet."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(appModel.cloudPhones) { d in
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(d.name.isEmpty ? d.model : d.name)
                                        Text(d.ip.isEmpty ? L("no address reported") : d.ip)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if !d.reportTime.isEmpty {
                                            Text(String(format: L("last seen %@"), d.reportTime))
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    Spacer()
                                    Button(L("Connect")) { appModel.connectCloud(d) }
                                        .disabled(d.ip.isEmpty)
                                }
                            }
                            Button(L("Refresh")) { appModel.refreshCloudPhones() }
                            TipBanner(L("Addresses come from the vivo account."),
                                      details: L("Addresses come from the account, so a phone can be connected to without typing its IP. The phone starting the session itself is not supported yet."),
                                      kind: .info).tipFormRow()
                        } header: {
                            Text(L("Phones on this account"))
                        }

                        Section {
                            Toggle(L("Keep this Mac discoverable"), isOn: $appModel.holdPresence)
                            if appModel.holdPresence, !appModel.presenceStatus.isEmpty {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(appModel.presenceStatus == "holding" ? Color.green : .secondary)
                                        .frame(width: 7, height: 7)
                                    Text(presenceStatusLabel(appModel.presenceStatus))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            TipBanner(L("Keeps this Mac visible to your phone."),
                                      details: L("Holds a background connection to the phone so it lists this Mac as available. Turn off to stop appearing until you connect."),
                                      kind: .info).tipFormRow()
                        }
                    }

                    Section {
                        LabeledContent(L("Device id")) {
                            Text(model.deviceID.isEmpty ? "—" : model.deviceID)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                    } header: {
                        Text(L("This Mac"))
                    }
                }
            }
            .formStyle(.grouped)
        }
        .sheet(isPresented: $model.showingLogin) {
            VivoLoginView(
                onResult: { model.finishLogin($0) },
                onCancel: { model.showingLogin = false }
            )
        }
    }
}
