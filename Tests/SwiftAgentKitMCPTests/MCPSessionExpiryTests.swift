import Foundation
import MCP
import Testing
@testable import SwiftAgentKit
@testable import SwiftAgentKitMCP

/// A legacy server that restarts forgets its sessions and answers `404` to them.
@Suite("A forgotten MCP session ends the connection")
struct MCPSessionExpiryTests {
    /// How a restarted server answers a session it doesn't know.
    enum Answer: String, CaseIterable, Sendable {
        case status
        case jsonRPCError
    }

    /// A legacy server that gives each `initialize` a new session and forgets the old ones when `restarted` is set.
    private func server(_ answer: Answer, restarted: Shared<Bool>, sessions: Shared<Int> = Shared(0))
        async throws -> ScriptedHTTPServer
    {
        try await ScriptedHTTPServer(Standard.legacy { request in
            if request.method == "initialize" {
                sessions.value += 1
                restarted.value = false
                return .json(
                    Standard.initialize(request), headers: ["Mcp-Session-Id": "session-\(sessions.value)"])
            }
            guard restarted.value, request.headers["mcp-session-id"] != nil else { return nil }
            switch answer {
            case .status: return .status(404)
            case .jsonRPCError: return .json(request.error(-32001, "Session not found"), status: 404)
            }
        })
    }

    @Test("A call to a forgotten session fails with the session error, once", arguments: Answer.allCases)
    func call(answer: Answer) async throws {
        let restarted = Shared(false)
        let server = try await server(answer, restarted: restarted)
        let client = try await MCPClient.connected(to: server, retries: 3)
        restarted.value = true

        await #expect(throws: MCPSessionExpiredError.self) {
            _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(10))
        }
        #expect(server.count("tools/call") == 1)
        #expect(await client.state == .notConnected)
        await #expect(throws: MCPClient.MCPClientError.self) {
            _ = try await client.callTool("echo")
        }
        #expect(server.count("tools/call") == 1)
        await client.shutdown()
    }

    @Test("A read of a forgotten session fails with the session error", arguments: Answer.allCases, [false, true])
    func read(answer: Answer, refreshes: Bool) async throws {
        let restarted = Shared(false)
        let server = try await server(answer, restarted: restarted)
        let client = try await MCPClient.connected(to: server, retries: 3)
        restarted.value = true

        await #expect(throws: MCPSessionExpiredError.self) {
            if refreshes {
                try await client.refreshTools()
            } else {
                _ = try await client.listTools(timeout: .seconds(10))
            }
        }
        #expect(server.count("tools/list") == 2)
        #expect(await client.state == .notConnected)
        await client.shutdown()
    }

    @Test("Connecting again starts a new session")
    func reconnect() async throws {
        let restarted = Shared(false)
        let sessions = Shared(0)
        let server = try await server(.jsonRPCError, restarted: restarted, sessions: sessions)
        let client = try await MCPClient.connected(to: server)
        restarted.value = true
        await #expect(throws: MCPSessionExpiredError.self) {
            _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(10))
        }

        try await client.connectToRemoteServer(serverURL: server.url, maxRetries: 1)
        #expect(sessions.value == 2)
        let outcome = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(10))
        #expect(outcome.isComplete)
        #expect(server.last("tools/call")?.headers["mcp-session-id"] == "session-2")
        await client.shutdown()
    }

    @Test("A 404 from a server without sessions keeps the connection")
    func noSession() async throws {
        let server = try await ScriptedHTTPServer(Standard.legacy { request in
            switch request.method {
            case "initialize": return .json(Standard.initialize(request))
            case "tools/call": return .status(404)
            default: return nil
            }
        })
        let client = try await MCPClient.connected(to: server)
        let error = await #expect(throws: (any Error).self) {
            _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(10))
        }
        #expect(!(error is MCPSessionExpiredError))
        #expect(await client.state == .connected)
        _ = try await client.listTools()
        await client.shutdown()
    }
}
