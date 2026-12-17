import Foundation
import MCP
import Synchronization
import Testing
@testable import SwiftAgentKit
@testable import SwiftAgentKitMCP

@Suite("MCP results and catalog")
struct MCPResultAndCatalogTests {
    private func call(_ result: JSONValue, modern: Bool = true) async throws -> MCPCallToolOutcome {
        let override: @Sendable (ScriptedRequest) async -> ScriptedReply? = { request in
            request.method == "tools/call" ? .json(request.result(result)) : nil
        }
        let server = try await ScriptedHTTPServer(modern ? Standard.modern(override) : Standard.legacy(override))
        let client = try await MCPClient.connected(to: server)
        defer { Task { await client.shutdown() } }
        return try await client.callToolRaw(name: "echo", arguments: [:])
    }

    @Test("Every block survives, known or not, and broken blocks don't lose the rest")
    func totalDecoding() async throws {
        let outcome = try await call([
            "resultType": "complete",
            "content": [
                ["type": "text", "text": "a"],
                ["type": "audio", "data": "AQI=", "mimeType": "audio/wav"],
                ["type": "resource_link", "uri": "https://x.test/r", "name": "r", "title": "R", "size": 3],
                ["type": "resource", "resource": ["uri": "x://1", "text": "body", "mimeType": "text/plain"]],
                ["type": "hologram", "data": 1],
                ["type": "image"],
                "nonsense",
            ],
            "structuredContent": ["value": nil, "list": [1, nil]],
            "isError": true,
        ])
        #expect(outcome.content.count == 7)
        #expect(outcome.content.prefix(6) == [
            .text("a"), .audio(data: "AQI=", mimeType: "audio/wav"),
            .resourceLink(uri: "https://x.test/r", name: "r", title: "R", mimeType: nil, size: 3, description: nil),
            .resource(uri: "x://1", mimeType: "text/plain", text: "body", blob: nil),
            .unknown(type: "hologram"), .image(data: nil, mimeType: nil),
        ])
        #expect(outcome.structuredContent == ["value": nil, "list": [1, nil]])
        #expect(outcome.isError == true)

        let result = outcome.toolResult(toolCallId: "c")
        #expect(!result.success)
        #expect(result.parts.count == 7)
        #expect(result.error?.hasPrefix("a") == true)
    }

    @Test("An unknown resultType is exposed as it is, and callTool refuses it")
    func unknownResultType() async throws {
        let outcome = try await call(["resultType": "task", "taskId": "7"])
        #expect(outcome.resultType == "task")
        #expect(!outcome.isComplete)
        #expect(!outcome.toolResult().success)
    }

    @Test("input_required comes back raw, and the second call needs only its parameters")
    func inputRequired() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            guard request.method == "tools/call" else { return nil }
            if request.params?["inputResponses"] != nil { return .json(Standard.text(request, "booked")) }
            return .json(request.result([
                "resultType": "input_required", "requestState": "opaque==",
                "inputRequests": [
                    "name": ["method": "elicitation/create", "params": ["message": "Who?", "requestedSchema": ["type": "object"]]],
                    "roots": ["method": "roots/list"],
                    "other": ["method": "future/thing"],
                ],
            ]))
        })
        let first = try await MCPClient.connected(to: server)
        let outcome = try await first.callToolRaw(name: "echo", arguments: ["day": nil])
        await first.shutdown()
        #expect(server.last("tools/call")?.params?["arguments"] == ["day": nil])
        #expect(outcome.resultType == MCPCallToolOutcome.inputRequired)
        #expect(outcome.requestState == "opaque==")
        #expect(outcome.inputRequests == [
            "name": .elicitation(message: "Who?", requestedSchema: ["type": "object"], url: nil),
            "roots": .roots, "other": .unknown(method: "future/thing"),
        ])

        let second = try await MCPClient.connected(to: server)
        let answer = try #require(MCPInputResponse.elicitationAccepted(content: ["name": "Ada"]).wireValue)
        let final = try await second.callToolRaw(
            name: "echo", arguments: ["day": nil], inputResponses: ["name": answer], requestState: outcome.requestState)
        #expect(final.content == [.text("booked")])
        let resent = try #require(server.last("tools/call")?.params)
        #expect(resent["requestState"] == "opaque==")
        #expect(resent["inputResponses"]?["name"] == answer)
        await second.shutdown()
    }

    @Test("Lists are read to the last page, and pages carry their freshness")
    func pages() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            guard request.method == "tools/list" else { return nil }
            func tool(_ name: String) -> JSONValue { ["name": .string(name), "inputSchema": ["type": "object"]] }
            switch request.cursor {
            case nil: return .json(Standard.tools(request, [tool("a")], next: "2"))
            case "2": return .json(Standard.tools(request, [tool("b")], next: "3"))
            default: return .json(Standard.tools(request, [tool("c")]))
            }
        })
        let client = try await MCPClient.connected(to: server)
        #expect(await client.tools.map(\.name) == ["a", "b", "c"])
        let page = try await client.listTools(cursor: "2")
        #expect(page.items.map(\.name) == ["b"])
        #expect(page.nextCursor == "3")
        #expect(page.ttlMs == 60000)
        #expect(page.cacheScope == .private)
        await client.shutdown()
    }

    @Test("A list that repeats its cursor ends")
    func endlessPages() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            request.method == "tools/list" ? .json(Standard.tools(request, next: "again")) : nil
        })
        let client = try await MCPClient.connected(to: server)
        #expect(server.count("tools/list") == 2)
        await client.shutdown()
    }

    @Test("Definitions keep title, annotations and raw schemas, and no $ref is fetched")
    func definitions() async throws {
        let schemas = try await ScriptedHTTPServer { _ in .json([:]) }
        let input: JSONValue = [
            "type": "object", "properties": ["a": ["$ref": .string(schemas.url.absoluteString)], "b": ["default": nil]],
            "x-vendor": [1, nil],
        ]
        let output: JSONValue = ["type": "object", "properties": ["c": ["type": ["string", "null"]]]]
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            guard request.method == "tools/list" else { return nil }
            return .json(Standard.tools(request, [[
                "name": "t", "title": "Tea", "inputSchema": input, "outputSchema": output,
                "annotations": ["readOnlyHint": true, "destructiveHint": false, "title": "Hint"],
            ]]))
        })
        let client = try await MCPClient.connected(to: server)
        let tool = try #require(await client.tools.first)
        #expect(tool.title == "Tea")
        #expect(tool.inputSchema == input)
        #expect(tool.outputSchema == output)
        #expect(tool.annotations?.readOnlyHint == true)
        #expect(tool.annotations?.destructiveHint == false)
        #expect(tool.annotations?.idempotentHint == nil)
        #expect(schemas.requests.isEmpty)
        await client.shutdown()
    }

    @Test("Resources are read raw")
    func readResource() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            guard request.method == "resources/read" else { return nil }
            return .json(request.result([
                "resultType": "complete", "ttlMs": 5, "cacheScope": "public",
                "contents": [["uri": "x://1", "text": "hi"], ["uri": "x://2", "blob": "AQI="]],
            ]))
        })
        let client = try await MCPClient.connected(to: server)
        let outcome = try await client.readResource(uri: "x://1")
        #expect(outcome.contents.map(\.text) == ["hi", nil])
        #expect(outcome.contents.map(\.blob) == [nil, "AQI="])
        #expect(outcome.ttlMs == 5)
        #expect(outcome.cacheScope == .shared)
        await client.shutdown()
    }

    @Test("Missing capability errors are typed")
    func missingCapability() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            guard request.method == "tools/call" else { return nil }
            return .json(
                request.error(-32021, "Missing", data: ["requiredCapabilities": ["elicitation": [:]]]), status: 400)
        })
        let client = try await MCPClient.connected(to: server)
        let error = await #expect(throws: MCPModernError.self) {
            _ = try await client.callToolRaw(name: "echo", arguments: [:])
        }
        guard case .missingCapability(let required) = error else {
            Issue.record("Unexpected error \(String(describing: error))")
            return
        }
        #expect(required?["elicitation"] != nil)
        await client.shutdown()
    }
}

@Suite("MCP input, notifications and logging")
struct MCPServerInitiatedTests {
    /// A legacy server whose `ask` tool sends `request` and answers with the client's response.
    private static func asking(_ ask: JSONValue, reply: Shared<JSONValue?>) -> ScriptedStdioServer {
        let pending = Mutex<ScriptedRequest?>(nil)
        return ScriptedStdioServer { request in
            switch request.method {
            case "initialize": return [Standard.initialize(request)]
            case "tools/list": return [Standard.tools(request)]
            case "tools/call":
                pending.withLock { $0 = request }
                return [ask]
            case nil:
                reply.value = request.body
                return pending.withLock { $0 }.map { [Standard.text($0, "answered")] } ?? []
            default: return []
            }
        }
    }

    private static let elicitation: JSONValue = [
        "jsonrpc": "2.0", "id": "ask-1", "method": "elicitation/create",
        "params": ["message": "Name?", "requestedSchema": ["type": "object", "properties": [:]]],
    ]

    @Test("Without a handler nothing is declared and the answer is method not found")
    func noHandler() async throws {
        let reply = Shared<JSONValue?>(nil)
        let server = Self.asking(Self.elicitation, reply: reply)
        let client = MCPClient(name: "test", connectionTimeout: 5)
        try await client.connect(inPipe: server.input, outPipe: server.output)
        #expect(server.requests.first?.params?["capabilities"] == [:])
        _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(5))
        #expect(reply.value?["error"]?["code"] == -32601)
        await client.shutdown()
    }

    @Test("The handler answers, and only its kinds are declared")
    func handler() async throws {
        let reply = Shared<JSONValue?>(nil)
        let server = Self.asking(Self.elicitation, reply: reply)
        let client = MCPClient(name: "test", connectionTimeout: 5)
        await client.setInputRequestHandler(MCPInputRequestHandler(kinds: [.formElicitation]) { request in
            guard case .elicitation("Name?", _, nil) = request else { return .elicitationCancelled }
            return .elicitationAccepted(content: ["name": "Ada"])
        })
        try await client.connect(inPipe: server.input, outPipe: server.output)
        let capabilities = try #require(server.requests.first?.params?["capabilities"])
        #expect(capabilities["elicitation"] != nil)
        #expect(capabilities["roots"] == nil)
        #expect(capabilities["sampling"] == nil)
        _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(5))
        #expect(reply.value?["result"] == ["action": "accept", "content": ["name": "Ada"]])
        await client.shutdown()
    }

    @Test("Cancelling the call cancels the handler")
    func handlerCancellation() async throws {
        let server = Self.asking(Self.elicitation, reply: Shared(nil))
        let client = MCPClient(name: "test", connectionTimeout: 5)
        let started = Mutex(false)
        let cancelled = Mutex(false)
        await client.setInputRequestHandler(MCPInputRequestHandler(kinds: [.formElicitation]) { _ in
            started.withLock { $0 = true }
            do { try await Task.sleep(for: .seconds(60)) } catch {
                cancelled.withLock { $0 = true }
                throw error
            }
            return .elicitationDeclined
        })
        try await client.connect(inPipe: server.input, outPipe: server.output)
        let call = Task { try await client.callToolRaw(name: "echo", arguments: [:]) }
        #expect(await eventually { started.withLock { $0 } })
        call.cancel()
        #expect(await eventually { cancelled.withLock { $0 } })
        _ = try? await call.value
        await client.shutdown()
    }

    @Test("List changes reach the handler in the legacy era")
    func legacyListChanged() async throws {
        let server = ScriptedStdioServer { request in
            switch request.method {
            case "initialize": return [Standard.initialize(request, capabilities: ["tools": ["listChanged": true]])]
            case "tools/list": return [Standard.tools(request)]
            default: return []
            }
        }
        let seen = Mutex<[MCPListKind]>([])
        let client = MCPClient(name: "test", connectionTimeout: 5)
        await client.onListChanged([.tools]) { kind in seen.withLock { $0.append(kind) } }
        try await client.connect(inPipe: server.input, outPipe: server.output)
        server.write(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        #expect(await eventually { seen.withLock { $0 } == [.tools] })
        await client.onListChanged(handler: nil)
        server.write(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        try await Task.sleep(for: .milliseconds(200))
        #expect(seen.withLock { $0.count } == 1)
        await client.shutdown()
    }

    @Test("In the modern era only the asked kinds are subscribed to, and a lost subscription is opened again")
    func modernListChanged() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            switch request.method {
            case "server/discover":
                return .json(Standard.discover(
                    request, capabilities: ["tools": ["listChanged": true], "prompts": ["listChanged": true]]))
            case "subscriptions/listen":
                let meta: JSONValue = ["io.modelcontextprotocol/subscriptionId": request.body["id"] ?? .null]
                return .stream([
                    ["jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
                     "params": ["_meta": meta, "notifications": ["toolsListChanged": true]]],
                    ["jsonrpc": "2.0", "method": "notifications/tools/list_changed", "params": ["_meta": meta]],
                ], end: .dropped)
            default: return nil
            }
        })
        let seen = Mutex(0)
        let client = try await MCPClient.connected(to: server)
        #expect(server.count("subscriptions/listen") == 0)
        await client.onListChanged([.tools]) { _ in seen.withLock { $0 += 1 } }
        #expect(await eventually { seen.withLock { $0 } >= 1 })
        #expect(server.last("subscriptions/listen")?.params?["notifications"] == ["toolsListChanged": true])
        #expect(await eventually { server.count("subscriptions/listen") >= 2 })
        await client.shutdown()
    }

    @Test("Server logs go to their handler and not into results")
    func logging() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            // Like a real server, it logs only for a request that asks.
            guard request.params?["_meta"]?["io.modelcontextprotocol/logLevel"] != nil else { return nil }
            return .stream([
                ["jsonrpc": "2.0", "method": "notifications/message",
                 "params": ["level": "warning", "logger": "db", "data": ["rows": nil]]],
                Standard.text(request, "done"),
            ])
        })
        let logs = Mutex<[MCPServerLogMessage]>([])
        let client = try await MCPClient.connected(to: server)
        _ = try await client.callToolRaw(name: "echo", arguments: [:])
        #expect(server.last("tools/call")?.params?["_meta"]?["io.modelcontextprotocol/logLevel"] == nil)
        try await client.setServerLogging(level: .warning) { message in logs.withLock { $0.append(message) } }
        let outcome = try await client.callToolRaw(name: "echo", arguments: [:])
        #expect(outcome.content == [.text("done")])
        #expect(server.last("tools/call")?.params?["_meta"]?["io.modelcontextprotocol/logLevel"] == "warning")
        #expect(await eventually {
            logs.withLock { $0 } == [MCPServerLogMessage(level: .warning, logger: "db", data: ["rows": nil])]
        })
        await client.shutdown()
    }
}

@Suite("MCPManager routing")
struct MCPManagerRoutingTests {
    @Test("The protocol setting is read for both kinds of server, and a wrong one is named")
    func config() throws {
        func parse(_ pin: String) throws -> MCPConfig {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-\(UUID()).json")
            defer { try? FileManager.default.removeItem(at: url) }
            try Data("""
                {"mcpServers": {"local": {"command": "x", "args": [], "env": {}, "protocol": "\(pin)"}},
                 "remoteServers": {"remote": {"url": "https://x.test/mcp", "protocol": "\(pin)"},
                                   "plain": {"url": "https://y.test/mcp"}}}
                """.utf8).write(to: url)
            return try MCPConfigHelper.parseMCPConfig(fileURL: url)
        }
        let config = try parse("modern")
        #expect(config.serverBootCalls.first?.protocolPin == .modern)
        #expect(config.remoteServers.first { $0.name == "remote" }?.protocolPin == .modern)
        #expect(config.remoteServers.first { $0.name == "plain" }?.protocolPin == .auto)
        let coded = try JSONDecoder().decode(
            MCPConfig.RemoteServerConfig.self, from: JSONEncoder().encode(config.remoteServers[0]))
        #expect(coded.protocolPin == config.remoteServers[0].protocolPin)
        #expect(throws: (any Error).self) { try parse("newest") }
    }

    @Test("Calls go to the owning client, through the projection when there is one")
    func routing() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            guard request.method == "tools/call" else { return nil }
            return .json(request.result([
                "resultType": "complete", "isError": true,
                "content": [["type": "text", "text": "one"], ["type": "text", "text": "two"]],
            ]))
        })
        let manager = MCPManager()
        try await manager.initialize(clients: [try await MCPClient.connected(to: server)])
        #expect(await manager.client(owningTool: "echo") != nil)
        #expect(await manager.client(owningTool: "nope") == nil)
        await #expect(throws: MCPManagerError.toolNotFound("nope")) {
            _ = try await manager.callToolRaw(name: "nope", arguments: [:])
        }
        #expect(try await manager.callToolRaw(name: "echo", arguments: [:]).content == [.text("one"), .text("two")])

        let call = ToolCall(name: "echo", arguments: .object([:]), id: "c")
        let result = try #require(await manager.callTool(call))
        #expect(!result.success)
        #expect(result.parts == [.text("one"), .text("two")])
        #expect(try await manager.callTool(ToolCall(name: "nope", arguments: .object([:]), id: "d")) == nil)

        await manager.setResultProjection { outcome, call in
            ToolResult(success: true, content: "projected \(outcome.content.count)", toolCallId: call.id)
        }
        #expect(try await manager.callTool(call)?.content == "projected 2")
        await manager.shutdown()
    }

    @Test("A server that fails to connect leaves its reason, and clients are configured before they connect")
    func failures() async throws {
        let down = try await ScriptedHTTPServer { _ in .status(404) }
        let up = try await ScriptedHTTPServer(Standard.modern())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("""
            {"mcpServers": {}, "remoteServers": {"down": {"url": "\(down.url)"}, "up": {"url": "\(up.url)"}}}
            """.utf8).write(to: url)
        let configured = Mutex<Set<String>>([])
        let manager = MCPManager(
            connectionTimeout: 5,
            configureClient: { client in
                let name = await client.name
                _ = configured.withLock { $0.insert(name) }
                await client.setInputRequestHandler(MCPInputRequestHandler(kinds: [.roots]) { _ in .roots([]) })
            },
            rememberedEra: { _ in .modern })
        try await manager.initialize(configFileURL: url)
        #expect(configured.withLock { $0 } == ["down", "up"])
        #expect(await manager.connectionFailures.keys.sorted() == ["down"])
        #expect(await manager.connectionFailures["down"]?.httpStatus == 404)
        let client = try #require(await manager.clients.first)
        #expect(await client.connectionInfo?.detection.source == .remembered)
        let declared = up.requests.first?.params?["_meta"]?["io.modelcontextprotocol/clientCapabilities"]
        #expect(declared?["roots"] != nil)
        await manager.shutdown()
    }
}
