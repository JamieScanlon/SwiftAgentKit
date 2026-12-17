import Foundation
import MCP
import Synchronization
import Testing
@testable import SwiftAgentKit
@testable import SwiftAgentKitMCP

@Suite("MCP era detection over HTTP")
struct MCPEraDetectionHTTPTests {
    @Test("A modern server is connected with one request, and its record is complete")
    func modern() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern())
        let client = try await MCPClient.connected(to: server)
        let info = try #require(await client.connectionInfo)
        #expect(info.era == .modern)
        #expect(info.protocolVersion == "2026-07-28")
        #expect(info.serverInfo == MCPServerInfo(name: "modern-server", version: "2"))
        #expect(info.instructions == "Be modern")
        #expect(info.capabilities == ["tools": [:]])
        #expect(info.detection.source == .probe)
        #expect(info.detection.attempts.map(\.request) == ["server/discover"])
        #expect(server.count("initialize") == 0)

        _ = try await client.callToolRaw(name: "echo", arguments: ["a": 1])
        let call = try #require(server.last("tools/call"))
        #expect(call.headers["mcp-protocol-version"] == "2026-07-28")
        #expect(call.headers["mcp-method"] == "tools/call")
        #expect(call.headers["mcp-name"] == "echo")
        #expect(call.headers["mcp-session-id"] == nil)
        let meta = try #require(call.params?["_meta"])
        #expect(meta["io.modelcontextprotocol/protocolVersion"] == "2026-07-28")
        #expect(meta["io.modelcontextprotocol/clientCapabilities"] != nil)
        #expect(meta["io.modelcontextprotocol/logLevel"] == nil)
        for request in server.requests { #expect(request.params?["_meta"] != nil, "\(request.method ?? "")") }
        await client.shutdown()
    }

    @Test("A 400 without a modern error means legacy, and reports the server's own capabilities")
    func legacy() async throws {
        let server = try await ScriptedHTTPServer(Standard.legacy { request in
            request.method == "initialize"
                ? .json(Standard.initialize(request, capabilities: ["tools": ["listChanged": true], "logging": [:]]))
                : nil
        })
        let client = try await MCPClient.connected(to: server)
        let info = try #require(await client.connectionInfo)
        #expect(info.era == .legacy)
        #expect(info.protocolVersion == "2025-11-25")
        #expect(info.capabilities == ["tools": ["listChanged": true], "logging": [:]])
        #expect(info.instructions == "Be kind")
        #expect(info.detection.attempts.map(\.request) == ["server/discover", "initialize"])
        #expect(info.detection.attempts.first?.httpStatus == 400)
        #expect(await client.tools.map(\.name) == ["echo"])
        await client.shutdown()
    }

    @Test("A 200 with a JSON-RPC error for server/discover also means legacy")
    func legacyAnswering200() async throws {
        let server = try await ScriptedHTTPServer(Standard.legacy { request in
            request.method == "server/discover" ? .json(request.error(-32601, "Method not found")) : nil
        })
        let client = try await MCPClient.connected(to: server)
        #expect(await client.connectionInfo?.era == .legacy)
        await client.shutdown()
    }

    @Test("Other statuses are connection errors that try nothing else", arguments: [404, 405, 429, 500, 503])
    func otherStatuses(status: Int) async throws {
        let server = try await ScriptedHTTPServer { _ in .status(status) }
        let client = MCPClient(name: "test", connectionTimeout: 5)
        await #expect(throws: (any Error).self) {
            try await client.connectToRemoteServer(serverURL: server.url, maxRetries: 0)
        }
        #expect(await client.connectionInfo == nil)
        #expect(await client.detectionTrace?.lastHTTPStatus == status)
        #expect(server.count("initialize") == 0)
    }

    @Test("A 401 starts authorization instead of the legacy handshake")
    func unauthorized() async throws {
        let challenge = #"Bearer resource_metadata="http://127.0.0.1/meta""#
        let server = try await ScriptedHTTPServer { _ in .status(401, headers: ["WWW-Authenticate": challenge]) }
        let client = MCPClient(name: "test", connectionTimeout: 5)
        let error = await #expect(throws: RemoteTransport.RemoteTransportError.self) {
            try await client.connectToRemoteServer(serverURL: server.url, maxRetries: 0)
        }
        guard case .oauthDiscoveryRequired("http://127.0.0.1/meta") = error else {
            Issue.record("Unexpected error \(String(describing: error))")
            return
        }
        #expect(server.count("initialize") == 0)
    }

    @Test("An unsupported version without a common one names both sides and never tries legacy")
    func noCommonVersion() async throws {
        let server = try await ScriptedHTTPServer { request in
            .json(
                request.error(-32022, "Unsupported", data: ["supported": ["2027-01-01"], "requested": "2026-07-28"]),
                status: 400)
        }
        let client = MCPClient(name: "test", connectionTimeout: 5)
        await #expect(
            throws: MCPEraDetectionError.noCommonVersion(server: ["2027-01-01"], client: MCPClientVersions.modern)
        ) { try await client.connectToRemoteServer(serverURL: server.url) }
        #expect(server.count("initialize") == 0)
    }

    @Test("Pins never fall back")
    func pins() async throws {
        let legacy = try await ScriptedHTTPServer(Standard.legacy())
        let error = await #expect(throws: MCPEraDetectionError.self) {
            _ = try await MCPClient.connected(to: legacy, pin: .modern)
        }
        guard case .pinnedEraRefused(.modern, 400, _) = error else {
            Issue.record("Unexpected error \(String(describing: error))")
            return
        }
        #expect(legacy.count("initialize") == 0)

        let client = try await MCPClient.connected(to: legacy, pin: .legacy)
        #expect(legacy.count("server/discover") == 1)
        #expect(await client.connectionInfo?.detection.source == .pin)
        await client.shutdown()

        let modern = try await ScriptedHTTPServer(Standard.modern { request in
            request.method == "initialize" ? .json(request.error(-32601, "Method not found"), status: 400) : nil
        })
        let refused = await #expect(throws: MCPEraDetectionError.self) {
            _ = try await MCPClient.connected(to: modern, pin: .legacy)
        }
        guard case .pinnedEraRefused(.legacy, 400, _) = refused else {
            Issue.record("Unexpected error \(String(describing: refused))")
            return
        }
        #expect(modern.count("server/discover") == 0)
    }

    @Test("A remembered era is tried first, and a wrong one is probed once and reported")
    func remembered() async throws {
        let legacy = try await ScriptedHTTPServer(Standard.legacy())
        let right = try await MCPClient.connected(to: legacy, remembered: .legacy)
        #expect(legacy.count("server/discover") == 0)
        #expect(await right.connectionInfo?.detection.source == .remembered)
        #expect(await right.connectionInfo?.detection.contradictsRemembered == false)
        await right.shutdown()

        let wrong = try await MCPClient.connected(to: legacy, remembered: .modern)
        let trace = try #require(await wrong.connectionInfo?.detection)
        #expect(await wrong.connectionInfo?.era == .legacy)
        #expect(trace.contradictsRemembered)
        #expect(trace.attempts.map(\.request) == ["server/discover", "initialize"])
        await wrong.shutdown()
    }

    @Test("A remembered era isn't replaced by a connection error")
    func rememberedSurvivesOutage() async throws {
        let server = try await ScriptedHTTPServer { _ in .status(503) }
        let client = MCPClient(name: "test", connectionTimeout: 5)
        await #expect(throws: (any Error).self) {
            try await client.connectToRemoteServer(serverURL: server.url, maxRetries: 0, rememberedEra: .modern)
        }
        #expect(await client.detectionTrace?.contradictsRemembered == false)
        #expect(server.requests.count == 1)
    }
}

@Suite("MCP era detection over stdio")
struct MCPEraDetectionStdioTests {
    private static func legacy(_ request: ScriptedRequest) -> [JSONValue]? {
        switch request.method {
        case "initialize": return [Standard.initialize(request)]
        case "tools/list": return [Standard.tools(request)]
        case "notifications/initialized": return []
        default: return [request.error(-32601, "Method not found")]
        }
    }

    private static func modern(_ request: ScriptedRequest) -> [JSONValue]? {
        switch request.method {
        case "server/discover": return [Standard.discover(request)]
        case "tools/list": return [Standard.tools(request)]
        case "initialize":
            return [request.error(-32022, "Unsupported", data: ["supported": ["2026-07-28"], "requested": "2025-11-25"])]
        default: return []
        }
    }

    @Test("A legacy server gets initialize and nothing else")
    func legacyServer() async throws {
        let server = ScriptedStdioServer(Self.legacy)
        let client = MCPClient(name: "test", connectionTimeout: 5)
        try await client.connect(inPipe: server.input, outPipe: server.output)
        #expect(await client.connectionInfo?.era == .legacy)
        #expect(server.methods == ["initialize", "notifications/initialized", "tools/list"])
        await client.shutdown()
    }

    @Test("A modern server is confirmed on the same process")
    func modernServer() async throws {
        let server = ScriptedStdioServer(Self.modern)
        let starts = Mutex(0)
        let client = MCPClient(name: "test", connectionTimeout: 5)
        try await client.connect {
            starts.withLock { $0 += 1 }
            return server.pipes
        }
        #expect(await client.connectionInfo?.era == .modern)
        #expect(server.methods.prefix(2) == ["initialize", "server/discover"])
        #expect(starts.withLock { $0 } == 1)
        await client.shutdown()
    }

    @Test("A server that exits after rejecting initialize is started once more")
    func restart() async throws {
        let rejecting = ScriptedStdioServer { request in
            request.method == "initialize" ? [request.error(-32601, "Method not found")] : nil
        }
        let second = ScriptedStdioServer(Self.modern)
        let servers = Mutex([rejecting, second])
        let client = MCPClient(name: "test", connectionTimeout: 10)
        try await client.connect { servers.withLock { $0.removeFirst() }.pipes }
        let info = try #require(await client.connectionInfo)
        #expect(info.era == .modern)
        #expect(info.detection.attempts.contains { $0.outcome == .restarted })
        #expect(second.methods.first == "server/discover")
        await client.shutdown()
    }

    @Test("The restart happens once, then the connection fails")
    func restartOnce() async throws {
        let starts = Mutex<[ScriptedStdioServer]>([])
        let client = MCPClient(name: "test", connectionTimeout: 10)
        await #expect(throws: (any Error).self) {
            try await client.connect {
                let server = ScriptedStdioServer { request in
                    request.method == "initialize" ? [request.error(-32601, "Method not found")] : nil
                }
                starts.withLock { $0.append(server) }
                return server.pipes
            }
        }
        #expect(starts.withLock { $0.count } == 2)
    }

    @Test("No answer to initialize is a connection failure, not evidence of an era")
    func silent() async throws {
        let server = ScriptedStdioServer { _ in [] }
        let client = MCPClient(name: "test", connectionTimeout: 0.5)
        let error = await #expect(throws: MCPClient.MCPClientError.self) {
            try await client.connect { server.pipes }
        }
        guard case .connectionTimeout = error else {
            Issue.record("Unexpected error \(String(describing: error))")
            return
        }
        #expect(server.methods == ["initialize"])
    }

    @Test("A remembered modern server gets no initialize")
    func rememberedModern() async throws {
        let server = ScriptedStdioServer(Self.modern)
        let client = MCPClient(name: "test", connectionTimeout: 5)
        try await client.connect(inPipe: server.input, outPipe: server.output, rememberedEra: .modern)
        #expect(server.methods.first == "server/discover")
        #expect(!server.methods.contains("initialize"))
        await client.shutdown()
    }

    @Test("A write to a server that has gone fails without ending the process")
    func brokenPipe() async throws {
        let server = ScriptedStdioServer(Self.legacy)
        let client = MCPClient(name: "test", connectionTimeout: 5)
        try await client.connect(inPipe: server.input, outPipe: server.output)
        server.input.fileHandleForReading.readabilityHandler = nil
        try server.input.fileHandleForReading.close()
        await #expect(throws: (any Error).self) {
            _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(2))
        }
        await client.shutdown()
    }
}
