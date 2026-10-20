import Foundation

/// The MCP protocol layer: JSON-RPC 2.0, the `initialize` handshake, sessions and
/// method dispatch. Foundation only and no networking — `dispatch` is
/// "(session, request bytes) → answer".
///
/// Synchronous on purpose (UniReader's is `async`): the tools here park their
/// thread on blocking FFI calls — a screenshot waits for a frame, a download for
/// the whole transfer — which must not happen on Swift concurrency's small
/// cooperative pool. `MCPServer` runs each request on its own work queue instead.
enum MCPVersions {
    /// The versions we answer (none of their differences touch the methods we use).
    static let supported = ["2025-11-25", "2025-06-18", "2025-03-26"]
    static let latest = "2025-11-25"

    /// The client's version if we have it, else our latest (the client may then hang up).
    static func negotiate(_ requested: String?) -> String {
        if let requested, supported.contains(requested) { return requested }
        return latest
    }
}

enum JSONRPCCode {
    static let parseError = -32700
    static let invalidRequest = -32600
    static let methodNotFound = -32601
    static let invalidParams = -32602
    static let internalError = -32603
}

/// One client we have handed an `Mcp-Session-Id`.
struct MCPSession {
    let id: String
    var protocolVersion: String
    var clientName: String
    var clientVersion: String
    let createdAt: Date
    var lastSeen: Date

    /// 32 random bytes as hex; the protocol only asks for visible ASCII.
    static func makeID() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}

/// The sessions we know of — bookkeeping for the settings panel, **not a gate**.
///
/// The protocol lets a server expire a session and answer `404` to its next
/// request, after which the client is supposed to send `initialize` again. Real
/// clients don't: the official TypeScript SDK (what Claude Code is built on)
/// only throws on that 404, so the server reads as "disconnected" until the user
/// reconnects it by hand. That is the long-idle drop seen with UniReader, whose
/// store clears a session after 30 quiet minutes — and loses all of them on an
/// app restart (an update, a crash), with the same result.
///
/// So an id we don't know is adopted, never refused: nothing here depends on a
/// session (the token is the access control), and the only cost of adopting is a
/// panel row reading "unknown" until that client next initializes.
final class MCPSessionStore {
    private let lock = NSLock()
    private var sessions: [String: MCPSession] = [:]
    /// How long a quiet session still counts as connected on the panel.
    static let activeWindow: TimeInterval = 30 * 60
    /// How long before a quiet session is forgotten altogether (memory only:
    /// a client coming back after that is simply adopted again).
    static let forgetAfter: TimeInterval = 7 * 24 * 3600

    func create(protocolVersion: String, clientName: String, clientVersion: String) -> MCPSession {
        let s = MCPSession(id: MCPSession.makeID(), protocolVersion: protocolVersion,
                           clientName: clientName, clientVersion: clientVersion,
                           createdAt: Date(), lastSeen: Date())
        lock.lock(); defer { lock.unlock() }
        sessions[s.id] = s
        prune()
        return s
    }

    /// The session for `id` with its last-seen time refreshed — adopting an id we
    /// don't know (see the type comment).
    func touch(_ id: String) -> MCPSession {
        lock.lock(); defer { lock.unlock() }
        var s = sessions[id] ?? MCPSession(id: id, protocolVersion: MCPVersions.latest,
                                           clientName: "unknown", clientVersion: "",
                                           createdAt: Date(), lastSeen: Date())
        s.lastSeen = Date()
        sessions[id] = s
        return s
    }

    func remove(_ id: String) {
        lock.lock(); sessions.removeValue(forKey: id); lock.unlock()
    }

    func removeAll() {
        lock.lock(); sessions.removeAll(); lock.unlock()
    }

    /// Sessions heard from within `activeWindow`, oldest first.
    var active: [MCPSession] {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        return sessions.values
            .filter { now.timeIntervalSince($0.lastSeen) < Self.activeWindow }
            .sorted { $0.createdAt < $1.createdAt }
    }

    private func prune() {   // lock held
        let now = Date()
        sessions = sessions.filter { now.timeIntervalSince($0.value.lastSeen) < Self.forgetAfter }
    }
}

/// `serverInfo` + `instructions` for the `initialize` answer.
struct MCPServerInfo {
    var name: String
    var version: String
    /// Usage notes for the model (English).
    var instructions: String
}

enum MCPDispatchOutcome {
    /// A JSON-RPC response object (HTTP 200).
    case response(MCPObject)
    /// A notification (no `id`): nothing to answer (HTTP 202, empty body).
    case accepted
    /// `initialize` succeeded: a new session plus the answer (HTTP 200 + `Mcp-Session-Id`).
    case initialized(MCPSession, response: MCPObject)
}

struct MCPDispatcher {
    let catalog: MCPCatalog
    let info: MCPServerInfo
    let sessions: MCPSessionStore
    /// Asked on every call: the settings can change at any time.
    let fileChangesAllowed: () -> Bool

    /// Handle one request body. `session` is what the HTTP layer found for the
    /// `Mcp-Session-Id` header, nil when the request carried none — served all the
    /// same, so a stateless client (or curl) needs no handshake.
    func dispatch(body: Data, session: MCPSession?) -> MCPDispatchOutcome {
        guard let parsed = MCPJSON.parse(body) else {
            return .response(Self.error(id: nil, code: JSONRPCCode.parseError, message: "parse error: body is not valid JSON"))
        }
        if parsed is [Any] {
            // Batching was dropped from the protocol in 2025-06-18.
            return .response(Self.error(id: nil, code: JSONRPCCode.invalidRequest, message: "JSON-RPC batches are not supported"))
        }
        guard let obj = parsed as? MCPObject, obj["jsonrpc"] as? String == "2.0",
              let method = obj["method"] as? String else {
            return .response(Self.error(id: (parsed as? MCPObject)?["id"], code: JSONRPCCode.invalidRequest,
                                        message: "invalid request: need jsonrpc \"2.0\" and a method"))
        }
        let params = (obj["params"] as? MCPObject) ?? [:]
        guard let id = obj["id"], !(id is NSNull) else {
            // notifications/initialized, notifications/cancelled …: taken, nothing to do.
            return .accepted
        }

        let ctx = MCPCallContext(clientName: session?.clientName ?? "unknown",
                                 fileChangesAllowed: fileChangesAllowed())
        switch method {
        case "initialize":
            return initialize(id: id, params: params)
        case "ping":
            return .response(Self.result(id: id, [:]))
        case "tools/list":
            return .response(Self.result(id: id, ["tools": catalog.listing(ctx)]))
        case "tools/call":
            guard let name = params["name"] as? String else {
                return .response(Self.error(id: id, code: JSONRPCCode.invalidParams, message: "tools/call needs params.name"))
            }
            let args = (params["arguments"] as? MCPObject) ?? [:]
            do {
                return .response(Self.result(id: id, try catalog.call(name: name, arguments: args, context: ctx)))
            } catch let e as MCPInvalidParams {
                return .response(Self.error(id: id, code: JSONRPCCode.invalidParams, message: e.message))
            } catch {
                return .response(Self.error(id: id, code: JSONRPCCode.internalError, message: "\(error)"))
            }
        // Some clients probe every list method regardless of the capabilities we declare.
        case "resources/list":
            return .response(Self.result(id: id, ["resources": [MCPObject]()]))
        case "resources/templates/list":
            return .response(Self.result(id: id, ["resourceTemplates": [MCPObject]()]))
        case "prompts/list":
            return .response(Self.result(id: id, ["prompts": [MCPObject]()]))
        default:
            return .response(Self.error(id: id, code: JSONRPCCode.methodNotFound, message: "method not found: \(method)"))
        }
    }

    private func initialize(id: Any, params: MCPObject) -> MCPDispatchOutcome {
        let version = MCPVersions.negotiate(params["protocolVersion"] as? String)
        let client = (params["clientInfo"] as? MCPObject) ?? [:]
        let session = sessions.create(protocolVersion: version,
                                      clientName: (client["name"] as? String) ?? "unknown",
                                      clientVersion: (client["version"] as? String) ?? "")
        let result: MCPObject = [
            "protocolVersion": version,
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": info.name, "version": info.version],
            "instructions": info.instructions,
        ]
        return .initialized(session, response: Self.result(id: id, result))
    }

    static func result(id: Any, _ result: MCPObject) -> MCPObject {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func error(id: Any?, code: Int, message: String) -> MCPObject {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }
}
