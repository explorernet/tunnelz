import Foundation
import Observation
import SwiftData

/// MCP server that lets local agents (Claude Code, Cursor…) list tunnels, read captured
/// requests, start/stop/create tunnels and replay requests. Off by default; see Settings.
@MainActor
@Observable
final class MCPService {
    static let shared = MCPService()
    static let enabledKey = "mcp.enabled"
    static let port = 47_821

    private(set) var isRunning = false
    private(set) var errorMessage: String?

    @ObservationIgnored private var server: MCPHTTPServer?
    @ObservationIgnored private var processManager: TunnelProcessManager?
    @ObservationIgnored private var modelContainer: ModelContainer?

    private static let tokenService = "dev.tunnelz.mcp"
    private static let protocolVersion = "2025-06-18"

    func configure(processManager: TunnelProcessManager, modelContainer: ModelContainer) {
        self.processManager = processManager
        self.modelContainer = modelContainer
        apply()
    }

    /// Starts or stops the server to match the Settings toggle.
    func apply() {
        let enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        if enabled, server == nil {
            let server = MCPHTTPServer()
            do {
                try server.start(port: Self.port, token: Self.token) { request in
                    await MCPService.shared.handle(request)
                }
                self.server = server
                isRunning = true
                errorMessage = nil
            } catch {
                errorMessage = "Could not listen on port \(Self.port): \(error.localizedDescription)"
            }
        } else if !enabled {
            server?.stop()
            server = nil
            isRunning = false
            errorMessage = nil
        }
    }

    /// Generated once and kept in the keychain; agents send it as a bearer token.
    static var token: String {
        if let saved = Keychain.string(service: tokenService, account: "token") { return saved }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        Keychain.set(token, service: tokenService, account: "token")
        return token
    }

    static var url: String { "http://127.0.0.1:\(port)/mcp" }

    /// Setup snippets shown in Settings › Agents: (client, where it goes, text to copy).
    static var setupSnippets: [(client: String, hint: String, text: String)] {
        [
            ("Claude Code", "Run once in a terminal.",
             "claude mcp add --scope user --transport http tunnelz \(url) --header \"Authorization: Bearer \(token)\""),
            ("Codex", "Add to ~/.codex/config.toml.",
             """
             [mcp_servers.tunnelz]
             url = "\(url)"
             http_headers = { "Authorization" = "Bearer \(token)" }
             """),
            ("Cursor", "Add to ~/.cursor/mcp.json (or .cursor/mcp.json in a project), merging with any servers already there.",
             """
             {
               "mcpServers": {
                 "tunnelz": {
                   "url": "\(url)",
                   "headers": { "Authorization": "Bearer \(token)" }
                 }
               }
             }
             """),
            ("Other", "Any MCP client with the Streamable HTTP transport.",
             """
             URL: \(url)
             Transport: Streamable HTTP (JSON responses)
             Header: Authorization: Bearer \(token)
             """),
        ]
    }

    // MARK: - JSON-RPC

    func handle(_ data: Data) async -> Data? {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = message["method"] as? String else {
            return encode(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
        }
        // Notifications (no id) need no answer.
        guard let id = message["id"] else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]

        let result: [String: Any]
        switch method {
        case "initialize":
            result = [
                "protocolVersion": params["protocolVersion"] as? String ?? Self.protocolVersion,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": [
                    "name": "tunnelz",
                    "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0",
                ],
                "instructions": "Tunnelz exposes local apps through public tunnels and records every request that goes through them. Use list_tunnels first, then list_requests/get_request to inspect traffic.",
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": Self.tools]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            do {
                let output = try await callTool(name, arguments)
                result = ["content": [["type": "text", "text": text(output)]]]
            } catch {
                result = ["content": [["type": "text", "text": error.localizedDescription]], "isError": true]
            }
        default:
            return encode(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
        return encode(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data()
    }

    private func text(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ) else { return String(describing: object) }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Tools

    struct ToolError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static let tunnelArgument: [String: Any] = [
        "type": "string",
        "description": "Tunnel name (case-insensitive) or id, from list_tunnels.",
    ]

    private static let tools: [[String: Any]] = [
        [
            "name": "list_tunnels",
            "description": "List tunnels with their status, public URL, local port, routes and number of captured requests.",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
            "annotations": ["readOnlyHint": true],
        ],
        [
            "name": "list_requests",
            "description": "List captured requests, newest first. Returns summaries; use get_request for headers and bodies.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "tunnel": tunnelArgument,
                    "method": ["type": "string", "description": "HTTP method, e.g. POST."],
                    "status": ["type": "string", "description": "Exact status (\"404\") or class (\"4xx\", \"5xx\")."],
                    "path": ["type": "string", "description": "Text the path must contain."],
                    "limit": ["type": "integer", "description": "Maximum results (default 50, max 500)."],
                ],
            ],
            "annotations": ["readOnlyHint": true],
        ],
        [
            "name": "get_request",
            "description": "Full details of a captured request: request and response headers and bodies.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "Request id from list_requests."],
                    "max_body_bytes": ["type": "integer", "description": "Truncate each body to this size (default 20000)."],
                ],
                "required": ["id"],
            ],
            "annotations": ["readOnlyHint": true],
        ],
        [
            "name": "start_tunnel",
            "description": "Start a tunnel and wait (up to 20 s) for its public URL.",
            "inputSchema": ["type": "object", "properties": ["tunnel": tunnelArgument], "required": ["tunnel"]],
        ],
        [
            "name": "stop_tunnel",
            "description": "Stop a running tunnel. Its public URL stops working.",
            "inputSchema": ["type": "object", "properties": ["tunnel": tunnelArgument], "required": ["tunnel"]],
            "annotations": ["destructiveHint": true],
        ],
        [
            "name": "create_tunnel",
            "description": "Create a tunnel to a local port and start it. 'quick' gives a temporary trycloudflare.com URL; 'relay' a permanent <subdomain> on the user's relay.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "Display name."],
                    "port": ["type": "integer", "description": "Local port of the app to expose."],
                    "provider": ["type": "string", "enum": ["quick", "relay"], "description": "Default quick."],
                    "subdomain": ["type": "string", "description": "Required for relay: lowercase letters, digits and hyphens."],
                    "start": ["type": "boolean", "description": "Start right away (default true)."],
                    "local_https": ["type": "boolean", "description": "The local app only accepts HTTPS (self-signed certificates are fine). Default false."],
                ],
                "required": ["name", "port"],
            ],
        ],
        [
            "name": "replay_request",
            "description": "Send a captured request again through its tunnel (which must be running). Optionally override method, path, headers or body. The new exchange shows up in list_requests.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "Request id from list_requests."],
                    "method": ["type": "string"],
                    "path": ["type": "string", "description": "Path with query, starting with /."],
                    "headers": ["type": "object", "description": "Replaces all request headers.", "additionalProperties": ["type": "string"]],
                    "body": ["type": "string", "description": "Replaces the request body."],
                ],
                "required": ["id"],
            ],
        ],
    ]

    private func callTool(_ name: String, _ arguments: [String: Any]) async throws -> Any {
        guard let processManager, let context = modelContainer?.mainContext else {
            throw ToolError("Tunnelz is still starting.")
        }
        // The history loads with the first window; agents may come before that.
        processManager.configurePersistence(context)
        let tunnels = try context.fetch(FetchDescriptor<Tunnel>(sortBy: [SortDescriptor(\.createdAt)]))

        func tunnel(_ value: Any?) throws -> Tunnel {
            guard let value = value as? String, !value.isEmpty else { throw ToolError("Missing 'tunnel'.") }
            if let match = tunnels.first(where: {
                $0.id.uuidString.caseInsensitiveCompare(value) == .orderedSame
                    || $0.name.caseInsensitiveCompare(value) == .orderedSame
            }) {
                return match
            }
            throw ToolError("No tunnel named '\(value)'. Known: \(tunnels.map(\.name).joined(separator: ", ")).")
        }

        func request(_ value: Any?) throws -> CapturedRequest {
            guard let value = value as? String, let id = UUID(uuidString: value) else { throw ToolError("Missing or invalid 'id'.") }
            for tunnel in tunnels {
                if let match = processManager.requests(for: tunnel.id).first(where: { $0.id == id }) { return match }
            }
            throw ToolError("No captured request with id \(value).")
        }

        switch name {
        case "list_tunnels":
            return tunnels.map { summary(of: $0, processManager: processManager) }

        case "list_requests":
            let scope = try arguments["tunnel"].map { [try tunnel($0)] } ?? tunnels
            let method = (arguments["method"] as? String)?.uppercased()
            let status = (arguments["status"] as? String)?.lowercased()
            let path = arguments["path"] as? String
            let limit = min(max(arguments["limit"] as? Int ?? 50, 1), 500)
            let matches = scope
                .flatMap { processManager.requests(for: $0.id) }
                .filter { request in
                    (method == nil || request.method.uppercased() == method)
                        && (path == nil || request.path.localizedCaseInsensitiveContains(path!))
                        && Self.status(request.status, matches: status)
                }
                .sorted { $0.startedAt > $1.startedAt }
            return [
                "total": matches.count,
                "requests": matches.prefix(limit).map { request in
                    [
                        "id": request.id.uuidString,
                        "tunnel": request.tunnel?.name ?? "",
                        "method": request.method,
                        "path": request.path,
                        "status": request.status,
                        "duration_ms": request.durationMilliseconds,
                        "started_at": request.startedAt.ISO8601Format(),
                        "replay": request.isReplay,
                        "saved": request.isSaved,
                    ] as [String: Any]
                },
            ]

        case "get_request":
            let request = try request(arguments["id"])
            let limit = max(arguments["max_body_bytes"] as? Int ?? 20_000, 0)
            return [
                "id": request.id.uuidString,
                "tunnel": request.tunnel?.name ?? "",
                "method": request.method,
                "path": request.path,
                "status": request.status,
                "duration_ms": request.durationMilliseconds,
                "started_at": request.startedAt.ISO8601Format(),
                "replay": request.isReplay,
                "request": ["headers": Self.headers(request.requestHeaders), "body": Self.body(request.requestBody, limit: limit)],
                "response": ["headers": Self.headers(request.responseHeaders), "body": Self.body(request.responseBody, limit: limit)],
            ] as [String: Any]

        case "start_tunnel":
            let tunnel = try tunnel(arguments["tunnel"])
            processManager.start(tunnel)
            await waitUntilSettled(tunnel, processManager: processManager)
            return summary(of: tunnel, processManager: processManager)

        case "stop_tunnel":
            let tunnel = try tunnel(arguments["tunnel"])
            processManager.stop(tunnel)
            return summary(of: tunnel, processManager: processManager)

        case "create_tunnel":
            let tunnel = try await createTunnel(arguments, existing: tunnels)
            tunnel.usesLocalHTTPS = arguments["local_https"] as? Bool ?? false
            context.insert(tunnel)
            do {
                try context.save()
            } catch {
                context.rollback()
                throw ToolError("Could not save the tunnel: \(error.localizedDescription)")
            }
            if arguments["start"] as? Bool ?? true {
                processManager.start(tunnel)
                await waitUntilSettled(tunnel, processManager: processManager)
            }
            return summary(of: tunnel, processManager: processManager)

        case "replay_request":
            let request = try request(arguments["id"])
            guard let tunnel = request.tunnel, processManager.state(for: tunnel.id).phase == .running else {
                throw ToolError("The tunnel of this request isn't running. Start it with start_tunnel first.")
            }
            guard var draft = ReplayRequestDraft(request: request) else { throw ToolError("This request can't be replayed.") }
            if let method = arguments["method"] as? String { draft.method = method }
            if let path = arguments["path"] as? String { draft.path = path }
            if let headers = arguments["headers"] as? [String: String] {
                draft.headersText = headers.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
            }
            if let body = arguments["body"] as? String { draft.body = body }
            guard draft.isValid else { throw ToolError("Invalid method or path (the path must start with /).") }
            processManager.replay(draft)
            return "Replayed \(draft.method) \(draft.path) through \(tunnel.name). The result appears in list_requests in a moment, marked replay: true."

        default:
            throw ToolError("Unknown tool: \(name)")
        }
    }

    private func createTunnel(_ arguments: [String: Any], existing: [Tunnel]) async throws -> Tunnel {
        let name = (arguments["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ToolError("Missing 'name'.") }
        guard !existing.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw ToolError("A tunnel named '\(name)' already exists.")
        }
        guard let port = arguments["port"] as? Int, (1...65_535).contains(port) else {
            throw ToolError("'port' must be between 1 and 65535.")
        }

        switch arguments["provider"] as? String ?? "quick" {
        case "quick":
            return Tunnel(name: name, localPort: port)
        case "relay":
            let domain = UserDefaults.standard.string(forKey: RelayManager.domainKey) ?? ""
            guard RelayManager.isConnected(domain: domain) else {
                throw ToolError("This Mac isn't connected to a relay. Connect it in Tunnelz › Settings › Relay, or use provider 'quick'.")
            }
            let subdomain = (arguments["subdomain"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard RelayManager.isValidName(subdomain) else {
                throw ToolError("'subdomain' must use lowercase letters, digits and hyphens.")
            }
            try await RelayManager().reserveName(subdomain)
            return Tunnel(
                name: name,
                localPort: port,
                domain: RelayManager.normalizedDomain(domain),
                provider: .relay,
                relayName: subdomain
            )
        default:
            throw ToolError("'provider' must be 'quick' or 'relay'.")
        }
    }

    /// Waits for a starting tunnel to come up (or fail), so the agent gets its URL.
    private func waitUntilSettled(_ tunnel: Tunnel, processManager: TunnelProcessManager) async {
        for _ in 0..<80 where processManager.state(for: tunnel.id).phase == .starting {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private func summary(of tunnel: Tunnel, processManager: TunnelProcessManager) -> [String: Any] {
        let state = processManager.state(for: tunnel.id)
        var summary: [String: Any] = [
            "id": tunnel.id.uuidString,
            "name": tunnel.name,
            "provider": tunnel.provider.rawValue,
            "local_port": tunnel.localPort,
            "status": state.phase.rawValue,
            "captures_requests": tunnel.capturesRequests,
            "local_https": tunnel.usesLocalHTTPS,
            "auto_start": tunnel.startsAutomatically,
            "captured_requests": processManager.requests(for: tunnel.id).count,
            "routes": tunnel.routes.map { ["path": $0.pathPrefix, "port": $0.port, "strip_prefix": $0.stripsPrefix] },
        ]
        if let url = state.publicURL ?? tunnel.relayURL { summary["public_url"] = url.absoluteString }
        if let error = state.errorMessage { summary["error"] = error }
        return summary
    }

    private static func status(_ status: Int, matches filter: String?) -> Bool {
        guard let filter, !filter.isEmpty else { return true }
        if filter.count == 3, filter.hasSuffix("xx"), let digit = filter.first?.wholeNumberValue {
            return status / 100 == digit
        }
        return Int(filter) == status
    }

    private static func headers(_ headers: [CapturedHeader]) -> [[String: String]] {
        headers.map { ["name": $0.name, "value": $0.value] }
    }

    private static func body(_ data: Data, limit: Int) -> [String: Any] {
        guard !data.isEmpty else { return ["size": 0] }
        let prefix = data.prefix(limit)
        var body: [String: Any] = ["size": data.count, "truncated": data.count > limit]
        if String(data: data, encoding: .utf8) != nil {
            // A cut may split a multi-byte character; decoding repairs it instead of failing.
            body["text"] = String(decoding: prefix, as: UTF8.self)
        } else {
            body["binary"] = true
        }
        return body
    }
}
