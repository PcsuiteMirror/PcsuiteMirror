import AppKit
import SwiftUI

/// Settings › Agent: the MCP server's switch, the file-change permission, port,
/// token, ready-to-paste client configuration, and what has been calling.
/// Same layout as UniReader's and Perch's Agent tabs.
struct AgentTab: View {
    @ObservedObject var model: AppModel
    @ObservedObject var mcp: MCPServer
    /// The port being typed; applied on Return.
    @State private var portDraft: Int
    /// A mirror of the keychain token for display.
    @State private var token: String?

    init(model: AppModel) {
        self.model = model
        self.mcp = model.mcp
        _portDraft = State(initialValue: model.mcpPort)
        _token = State(initialValue: MCPToken.current())
    }

    private var portValid: Bool { (1024...65535).contains(portDraft) }
    private var url: String { "http://127.0.0.1:\(model.mcpPort)/mcp" }

    private var cliSnippet: String {
        "claude mcp add --transport http pcsuite \(url) --header \"Authorization: Bearer \(token ?? "<token>")\""
    }

    private var jsonSnippet: String {
        let server: MCPObject = ["type": "http", "url": url,
                                 "headers": ["Authorization": "Bearer \(token ?? "<token>")"]]
        return MCPJSON.string(["mcpServers": ["pcsuite": server]], pretty: true)
    }

    var body: some View {
        Form {
            Section {
                Toggle(L("Enable MCP server"), isOn: $model.mcpEnabled)
                LabeledContent(L("Status")) {
                    if mcp.isRunning {
                        Text(String(format: L("Running at %@"), mcp.endpointURL)).textSelection(.enabled)
                    } else {
                        Text(model.mcpEnabled ? L("Starting…") : L("Stopped"))
                    }
                }
                if let err = mcp.lastError {
                    TipBanner(L("MCP server error"), details: err, kind: .error).tipFormRow()
                }
                TipBanner(L("Local AI agent access, protected by token."),
                          details: L("Lets AI agents on this Mac (Claude Code, Codex, …) see and operate the connected phone through the Model Context Protocol: screenshots, taps and typing, phone files. Only programs on this Mac can connect, and only with the token below. With no mirror window open, an agent that uses the screen starts a background stream — the phone shows it is being cast — which stops 60 seconds after its last screen action."),
                          kind: .info).tipFormRow()
            } header: {
                Text(L("Agent (MCP) Service"))
            }

            Section {
                Toggle(L("Allow renaming and deleting phone files"), isOn: $model.mcpAllowFileChanges)
                TipBanner(L("Destructive file actions need permission."),
                          details: L("Agents can always browse, download and upload files and create folders. A file deleted on the phone can't be restored from here. Clients read the list of tools when they connect, so reconnect them after changing this (in Claude Code: /mcp)."),
                          kind: .warning).tipFormRow()
            } header: {
                Text(L("Permissions"))
            }

            Section {
                TextField(L("Port"), value: $portDraft, format: .number.grouping(.never))
                    .onSubmit { if portValid, portDraft != model.mcpPort { model.mcpPort = portDraft } }
                if !portValid {
                    Text(L("Port must be between 1024 and 65535.")).foregroundStyle(.red)
                } else if portDraft != model.mcpPort {
                    Text(L("Press Return to apply a port change.")).font(.callout)
                }
            } header: {
                Text(L("Network"))
            }

            Section {
                if let token {
                    LabeledContent(L("Token")) {
                        Text(token).font(.body.monospaced()).textSelection(.enabled).lineLimit(1)
                    }
                    HStack {
                        Button(L("Copy")) { copy(token) }
                        Button(L("Reset Token")) { confirmReset() }
                    }
                } else {
                    Text(L("Can't read the access token from the keychain.")).foregroundStyle(.red)
                }
                TipBanner(L("Resetting the token disconnects old clients."),
                          details: L("Clients send it as “Authorization: Bearer <token>”. Resetting it locks out every client until it is given the new one."),
                          kind: .warning).tipFormRow()
            } header: {
                Text(L("Token"))
            }

            Section {
                DisclosureGroup(L("Claude Code command")) {
                    snippetContent(cliSnippet)
                }
                DisclosureGroup(L("Generic JSON (mcpServers)")) {
                    snippetContent(jsonSnippet)
                }
                TipBanner(L("Other clients use the same URL and token header."),
                          details: L("Other clients need the same URL and token header; see their documentation for the exact syntax."),
                          kind: .info).tipFormRow()
            } header: {
                Text(L("Client Configuration"))
            }

            Section {
                if mcp.clients.isEmpty {
                    Text(L("No client connected."))
                } else {
                    ForEach(mcp.clients) { c in
                        LabeledContent(c.name.isEmpty ? "?" : c.name) {
                            Text("\(c.version) · MCP \(c.protocolVersion) · \(c.since.formatted(date: .omitted, time: .shortened))")
                        }
                    }
                }
            } header: {
                Text(L("Connected Clients"))
            }

            Section {
                if mcp.recentCalls.isEmpty {
                    Text(L("No calls yet."))
                } else {
                    ForEach(mcp.recentCalls) { r in
                        LabeledContent {
                            Text(r.ok ? "\(r.ms) ms" : r.summary)
                                .foregroundStyle(r.ok ? Color.primary : Color.red)
                                .lineLimit(2)
                        } label: {
                            Text("\(r.at.formatted(date: .omitted, time: .standard)) · \(r.client) · \(r.what)")
                        }
                    }
                }
            } header: {
                Text(L("Recent Calls"))
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private func snippetContent(_ snippet: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(snippet)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L("Copy")) { copy(snippet) }
            }
        }
        .padding(.top, 4)
    }

    /// Ask first: every configured client stops working until it gets the new token.
    private func confirmReset() {
        let alert = NSAlert()
        alert.messageText = L("Reset the token?")
        alert.informativeText = L("Every client set up with the current token loses access until you give it the new one.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Reset")).hasDestructiveAction = true
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        token = MCPToken.regenerate()
        mcp.restart()
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}
