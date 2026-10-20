import AppKit
import Foundation
import Network
import Security

/// The MCP access token. Clients send it as `Authorization: Bearer <token>`.
/// Kept in the keychain like the vivo-account token, not in UserDefaults.
enum MCPToken {
    private static let service = "tech.xvanturing.vi-conn.mcp-token"

    private enum Lookup {
        case found(String)
        case missing
        case failed(OSStatus)
    }

    /// The token, made on first use. nil only when the keychain itself failed
    /// (locked, access denied) — and then nothing is generated: writing a fresh
    /// token over one we merely couldn't read would lock every configured client
    /// out for good.
    static func current() -> String? {
        switch lookup() {
        case .found(let t): return t
        case .missing: return regenerate()
        case .failed(let status):
            log("[MCP] keychain read failed (OSStatus \(status))")
            return nil
        }
    }

    /// A new token, replacing the old one (every client then needs the new one).
    @discardableResult
    static func regenerate() -> String? {
        let t = generate()
        return store(t) ? t : nil
    }

    static func remove() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    /// 32 random bytes, base64url (no `+/=`, so it pastes into a shell or JSON as is).
    private static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service]
    }

    private static func lookup() -> Lookup {
        var q = baseQuery
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let t = String(data: data, encoding: .utf8), !t.isEmpty else { return .missing }
            return .found(t)
        case errSecItemNotFound:
            return .missing
        default:
            return .failed(status)
        }
    }

    private static func store(_ token: String) -> Bool {
        SecItemDelete(baseQuery as CFDictionary)
        var add = baseQuery
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        if status != errSecSuccess { log("[MCP] keychain write failed (OSStatus \(status))") }
        return status == errSecSuccess
    }
}

/// One row of the panel's "Recent Calls".
struct MCPCallRecord: Identifiable {
    let id = UUID()
    let at: Date
    let client: String
    /// The method, or the tool name for tools/call.
    let what: String
    let ms: Int
    let ok: Bool
    /// The error, when it failed.
    let summary: String
}

/// One row of the panel's "Connected Clients".
struct MCPClientRecord: Identifiable, Equatable {
    var id: String
    var name: String
    var version: String
    var protocolVersion: String
    var since: Date
}

/// The MCP server: listener → minimal HTTP → token / Origin checks → sessions →
/// `MCPDispatcher`. Loopback only: a phone remote control has no business
/// being reachable from the network.
///
/// It is built to stay up for days, because a client that loses it doesn't come
/// back on its own (it has to be reconnected by hand — see `MCPSessionStore`):
/// - sessions are never refused (`MCPSessionStore`), so an idle hour, a sleep or
///   an app restart costs the client nothing;
/// - a listener that fails is reopened with backoff for as long as the server is
///   switched on, instead of staying down until someone notices;
/// - after a wake from sleep, and every few minutes, the server connects to
///   itself, and reopens the listener if nothing answers — the case a state
///   callback would never report.
final class MCPServer: ObservableObject {
    static let defaultPort = 8775

    // Panel state (main thread).
    @Published private(set) var isRunning = false
    @Published private(set) var listeningPort = Store.mcpPort
    @Published private(set) var lastError: String?
    @Published private(set) var recentCalls: [MCPCallRecord] = []
    @Published private(set) var clients: [MCPClientRecord] = []
    static let recentLimit = 50

    let catalog = MCPCatalog()
    let sessions = MCPSessionStore()
    private let dispatcher: MCPDispatcher

    private let netQueue = DispatchQueue(label: "tech.xvanturing.mcp.net")
    /// Tool calls run here, several at once, and may block for a long time (a
    /// download, waiting for a frame) — never on `netQueue`, which only parses
    /// and answers.
    private let workQueue = DispatchQueue(label: "tech.xvanturing.mcp.work", qos: .userInitiated, attributes: .concurrent)

    // Lifecycle (main thread).
    /// The user has the server switched on; while this holds, a lost listener is reopened.
    private var wanted = false
    private var listener: NWListener?
    /// Bumped whenever the listener is replaced, so a late callback from an old one is ignored.
    private var listenerGen = 0
    private var retryDelay: TimeInterval = 1
    private var retryWork: DispatchWorkItem?
    private var healthTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private static let healthInterval: TimeInterval = 300

    /// `netQueue`'s copy of the token, set whenever a listener opens.
    private var token = ""
    /// Where the token comes from: the keychain, or a fixed value in a test
    /// harness that must not touch the user's keychain.
    var tokenProvider: () -> String? = { MCPToken.current() }

    var endpointURL: String { "http://127.0.0.1:\(listeningPort)/mcp" }

    init() {
        dispatcher = MCPDispatcher(
            catalog: catalog,
            info: MCPServerInfo(name: "PcsuiteMirror", version: Self.appVersion, instructions: MCPTools.instructions),
            sessions: sessions,
            fileChangesAllowed: { Store.mcpAllowFileChanges })
    }

    static var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
    }

    // MARK: - Lifecycle (main thread)

    func start() {
        wanted = true
        retryDelay = 1
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                // Give the network stack a moment to come back first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.checkHealth(reason: "wake") }
            }
        }
        open()
    }

    func stop() {
        wanted = false
        retryWork?.cancel(); retryWork = nil
        if let o = wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); wakeObserver = nil }
        closeListener()
        sessions.removeAll()
        clients = []
        lastError = nil
        log("[MCP] stopped")
    }

    /// After a port or token change. Clients keep working across it (sessions are
    /// adopted), except that a new token or port has to reach their configuration.
    func restart() {
        let was = wanted
        stop()
        if was { start() }
    }

    private func open() {
        guard wanted, listener == nil else { return }
        retryWork?.cancel(); retryWork = nil
        let port = Store.mcpPort
        listeningPort = port
        guard let tok = tokenProvider() else {
            // Most likely a locked keychain; it will unlock.
            lastError = L("Can't read the access token from the keychain.")
            scheduleRetry()
            return
        }
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return }
        let params = NWParameters.tcp
        // Reopening right after a close would otherwise hit the old socket's TIME_WAIT.
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: nwPort)
        let l: NWListener
        do {
            // The port is already in requiredLocalEndpoint; passing it again via
            // NWListener(using:on:) fails with EINVAL (seen in Perch).
            l = try NWListener(using: params)
        } catch {
            lastError = String(format: L("Cannot listen on port %d: %@"), port, error.localizedDescription)
            log("[MCP] can't create the listener: \(error)")
            scheduleRetry()
            return
        }
        listenerGen += 1
        let gen = listenerGen
        netQueue.async { self.token = tok }
        l.newConnectionHandler = { [weak self] conn in self?.serve(conn) }
        l.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async { self?.listenerChanged(state, gen: gen, port: port) }
        }
        l.start(queue: netQueue)
        listener = l
    }

    private func listenerChanged(_ state: NWListener.State, gen: Int, port: Int) {
        guard gen == listenerGen else { return }
        switch state {
        case .ready:
            isRunning = true
            lastError = nil
            retryDelay = 1
            startHealthTimer()
            log("[MCP] listening on 127.0.0.1:\(port)")
        case .failed(let e):
            // A failed listener never accepts again; only a new one does.
            log("[MCP] listener failed: \(e)")
            lastError = String(format: L("Cannot listen on port %d: %@"), port, e.localizedDescription)
            closeListener()
            scheduleRetry()
        case .waiting(let e):
            log("[MCP] listener waiting: \(e)")
        default:
            break
        }
    }

    private func closeListener() {
        listenerGen += 1
        listener?.cancel()
        listener = nil
        healthTimer?.invalidate(); healthTimer = nil
        isRunning = false
    }

    /// Try again later, backing off to a retry every 30 s.
    private func scheduleRetry() {
        guard wanted else { return }
        retryWork?.cancel()
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        let work = DispatchWorkItem { [weak self] in self?.open() }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        log("[MCP] reopening the listener in \(Int(delay))s")
    }

    private func startHealthTimer() {
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: Self.healthInterval, repeats: true) { [weak self] _ in
            self?.checkHealth(reason: "periodic")
        }
    }

    /// Connect to our own port; if nothing answers within a few seconds, the
    /// listener is gone whatever its state says — reopen it.
    private func checkHealth(reason: String) {
        guard wanted else { return }
        guard listener != nil, isRunning else {
            if listener == nil, retryWork == nil { open() }
            return
        }
        let port = listeningPort
        let gen = listenerGen
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return }
        let conn = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        var settled = false   // netQueue only
        let finish: (Bool) -> Void = { [weak self] ok in
            guard !settled else { return }
            settled = true
            conn.cancel()
            guard !ok else { return }
            DispatchQueue.main.async {
                guard let self, self.wanted, gen == self.listenerGen else { return }
                log("[MCP] health check (\(reason)): nothing answers on 127.0.0.1:\(port) — reopening the listener")
                self.closeListener()
                self.open()
            }
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(true)
            // A refused connect parks in .waiting(ECONNREFUSED) rather than failing.
            case .waiting, .failed: finish(false)
            default: break
            }
        }
        conn.start(queue: netQueue)
        netQueue.asyncAfter(deadline: .now() + 3) { finish(false) }
    }

    // MARK: - Connections (netQueue)

    private func serve(_ conn: NWConnection) {
        conn.start(queue: netQueue)
        receive(conn, buffer: Data())
    }

    /// Collect bytes until a whole request is in (head and body can arrive in pieces).
    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if error != nil { conn.cancel(); return }
            switch MCPHTTP.parse(buf) {
            case .incomplete:
                if isComplete { conn.cancel() } else { self.receive(conn, buffer: buf) }
            case let .invalid(status, message):
                self.send(.text(status, message), on: conn)
            case let .complete(req):
                self.handle(req, on: conn)
            }
        }
    }

    private func send(_ r: MCPHTTP.Response, on conn: NWConnection) {
        conn.send(content: MCPHTTP.serialize(r), completion: .contentProcessed { _ in conn.cancel() })
    }

    private func handle(_ req: MCPHTTP.Request, on conn: NWConnection) {
        switch req.path {
        case "/health":
            send(.text(200, "ok"), on: conn)
            return
        case "/mcp":
            break
        default:
            send(.text(404, "not found; the MCP endpoint is /mcp"), on: conn)
            return
        }
        guard MCPHTTP.originAllowed(req.header("origin")) else {
            send(.text(403, "origin not allowed"), on: conn)
            return
        }
        guard MCPHTTP.tokenMatches(MCPHTTP.bearer(req.headers), expected: token) else {
            send(.json(401, ["error": "missing or wrong bearer token; copy it from PcsuiteMirror › Settings › Agent"]), on: conn)
            return
        }
        if let v = req.header("mcp-protocol-version"), !MCPVersions.supported.contains(v) {
            send(.json(400, ["error": "unsupported MCP-Protocol-Version \(v); supported: \(MCPVersions.supported.joined(separator: ", "))"]), on: conn)
            return
        }
        let sessionID = req.header("mcp-session-id")
        switch req.method {
        case "POST":
            break
        case "DELETE":
            if let sessionID { sessions.remove(sessionID) }
            DispatchQueue.main.async { self.refreshClients() }
            send(.empty(200), on: conn)
            return
        case "GET":
            // No server-to-client stream: everything we say is an answer to a POST.
            send(.text(405, "GET is not supported; this server does not open server-to-client streams"), on: conn)
            return
        default:
            send(.text(405, "method not allowed"), on: conn)
            return
        }
        workQueue.async { [weak self] in
            guard let self else { conn.cancel(); return }
            let t0 = CFAbsoluteTimeGetCurrent()
            let session = sessionID.map { self.sessions.touch($0) }
            let outcome = self.dispatcher.dispatch(body: req.body, session: session)
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            let response: MCPHTTP.Response
            switch outcome {
            case .accepted:
                response = .empty(202)
            case let .response(obj):
                self.record(req.body, obj, client: session?.clientName ?? "-", ms: ms)
                response = .json(200, obj)
            case let .initialized(s, obj):
                self.record(req.body, obj, client: s.clientName, ms: ms)
                response = .json(200, obj, extra: [("Mcp-Session-Id", s.id)])
            }
            self.netQueue.async { self.send(response, on: conn) }
        }
    }

    // MARK: - Panel bookkeeping

    /// One log line and one panel row per answered request: method or tool, time,
    /// outcome. Never the arguments or the result — typed text and file names
    /// stay out of the log.
    private func record(_ body: Data, _ response: MCPObject, client: String, ms: Int) {
        let req = (MCPJSON.parse(body) as? MCPObject) ?? [:]
        var what = (req["method"] as? String) ?? "?"
        if what == "tools/call", let name = (req["params"] as? MCPObject)?["name"] as? String { what = name }
        var ok = true
        var summary = ""
        if let err = response["error"] as? MCPObject {
            ok = false
            summary = (err["message"] as? String) ?? ""
        } else if let res = response["result"] as? MCPObject, res["isError"] as? Bool == true {
            ok = false
            summary = ((res["content"] as? [MCPObject])?.first?["text"] as? String) ?? ""
        }
        log("[MCP] \(client) \(what) \(ms)ms \(ok ? "ok" : "failed: \(summary)")")
        let rec = MCPCallRecord(at: Date(), client: client, what: what, ms: ms, ok: ok, summary: summary)
        DispatchQueue.main.async {
            self.recentCalls.insert(rec, at: 0)
            if self.recentCalls.count > Self.recentLimit {
                self.recentCalls.removeLast(self.recentCalls.count - Self.recentLimit)
            }
            self.refreshClients()
        }
    }

    private func refreshClients() {
        let list = sessions.active.map {
            MCPClientRecord(id: $0.id, name: $0.clientName, version: $0.clientVersion,
                            protocolVersion: $0.protocolVersion, since: $0.createdAt)
        }
        if list != clients { clients = list }
    }
}
