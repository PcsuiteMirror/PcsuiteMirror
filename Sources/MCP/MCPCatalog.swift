import Foundation

/// The tool registry: name → description / input schema / tier / handler. The
/// tools themselves register in `MCPTools*.swift`.

/// Who is calling, plus the settings that gate tools, as of this call.
struct MCPCallContext {
    var clientName: String
    /// Settings › Agent › "Allow renaming and deleting phone files".
    var fileChangesAllowed: Bool
}

/// How much a tool can change. Drives the protocol `annotations` (clients use
/// them to decide what to confirm with the user) and the one settings gate.
enum MCPToolTier {
    /// Looks only: state, screenshots, listings.
    case read
    /// Operates the phone — taps, keys, typing, starting an app. Changes what is
    /// on its screen, which can be anything an app does next, but no files here.
    case act
    /// Adds files (uploads, downloads, a new folder); never replaces or removes one.
    case write
    /// Renames or deletes phone files. Only listed, and only callable, while the
    /// user allows it in Settings › Agent.
    case delete

    var annotations: MCPObject {
        switch self {
        case .read:   return ["readOnlyHint": true, "openWorldHint": false]
        case .act:    return ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": false, "openWorldHint": true]
        case .write:  return ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": false, "openWorldHint": false]
        case .delete: return ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": false, "openWorldHint": false]
        }
    }
}

/// What a tool hands back: `text` for the model, plus an optional image (a
/// screenshot). Deliberately no `structuredContent`: Claude Code gives the model
/// that instead of the text when both are present (seen 2026-10-20 — it reported
/// get_state as "JSON fields"), and the text is where the guidance is.
struct MCPToolResult {
    var text: String
    var image: (data: Data, mime: String)? = nil
    var isError = false

    static func failure(_ message: String) -> MCPToolResult {
        MCPToolResult(text: message, isError: true)
    }

    /// The `result` object of `tools/call`.
    func json() -> MCPObject {
        var content: [MCPObject] = []
        if let image {
            content.append(["type": "image", "data": image.data.base64EncodedString(), "mimeType": image.mime])
        }
        if !text.isEmpty || content.isEmpty {
            content.append(["type": "text", "text": text])
        }
        return ["content": content, "isError": isError]
    }
}

/// Runs on one of the server's work threads and may block (see `MCPDispatcher`).
typealias MCPToolHandler = (MCPCallContext, MCPArgs) throws -> MCPToolResult

struct MCPTool {
    var name: String
    var title: String
    var description: String
    var inputSchema: MCPObject
    var tier: MCPToolTier
    var handler: MCPToolHandler

    func listing() -> MCPObject {
        ["name": name, "title": title, "description": description,
         "inputSchema": inputSchema, "annotations": tier.annotations]
    }
}

/// Registered once at launch, then only read — safe from any thread.
final class MCPCatalog {
    private(set) var tools: [MCPTool] = []
    private var byName: [String: MCPTool] = [:]

    func register(_ tool: MCPTool) {
        precondition(byName[tool.name] == nil, "duplicate MCP tool: \(tool.name)")
        tools.append(tool)
        byName[tool.name] = tool
    }

    /// `tools/list`. The delete tier is left out while it is switched off, so an
    /// agent doesn't even consider it. Clients read the list once per
    /// connection, which is why the setting tells the user to reconnect.
    func listing(_ ctx: MCPCallContext) -> [MCPObject] {
        tools.filter { $0.tier != .delete || ctx.fileChangesAllowed }.map { $0.listing() }
    }

    /// Run a tool. Two kinds of failure, kept apart:
    /// - unknown tool / bad arguments → `MCPInvalidParams` (JSON-RPC -32602);
    /// - the tool ran and failed → an `isError: true` result the model reads and acts on.
    func call(name: String, arguments: MCPObject, context: MCPCallContext) throws -> MCPObject {
        guard let tool = byName[name] else { throw MCPInvalidParams("unknown tool '\(name)'") }
        try Self.checkRequired(tool.inputSchema, arguments)
        if tool.tier == .delete, !context.fileChangesAllowed {
            return MCPToolResult.failure("Renaming and deleting phone files is turned off in PcsuiteMirror › Settings › Agent. Ask the user to allow it there.").json()
        }
        do {
            return try tool.handler(context, MCPArgs(arguments)).json()
        } catch let e as MCPInvalidParams {
            throw e
        } catch let e as MCPToolError {
            return MCPToolResult.failure(e.message).json()
        } catch {
            return MCPToolResult.failure("\(tool.name) failed: \(error.localizedDescription)").json()
        }
    }

    /// Only the `required` list; types are checked by each tool's `MCPArgs` reads.
    private static func checkRequired(_ schema: MCPObject, _ args: MCPObject) throws {
        guard let required = schema["required"] as? [String] else { return }
        for key in required where args[key] == nil || args[key] is NSNull {
            throw MCPInvalidParams("argument '\(key)' is required")
        }
    }
}
