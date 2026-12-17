import Foundation
import MCP
import Synchronization
import Testing
@testable import SwiftAgentKit
@testable import SwiftAgentKitMCP

/// Hands out a new token for each challenge.
private actor RotatingTokens: AuthenticationProvider {
    nonisolated let scheme = AuthenticationScheme.bearer
    private var token = 1
    private(set) var challenges = 0

    func authenticationHeaders() async throws -> [String: String] { ["Authorization": "Bearer token-\(token)"] }
    func handleAuthenticationChallenge(_ challenge: AuthenticationChallenge) async throws -> [String: String] {
        challenges += 1
        token += 1
        return try await authenticationHeaders()
    }
    func isAuthenticationValid() async -> Bool { true }
    func cleanup() async {}
}

@Suite("MCP calls are sent once")
struct MCPCallSafetyTests {
    private func isUnknownOutcome(_ error: (any Error)?) -> Bool {
        if case .outcomeUnknown? = error as? MCPCallError { return true }
        return false
    }

    @Test("A dropped or ended stream leaves the outcome unknown", arguments: [true, false], [true, false])
    func lostStream(dropped: Bool, modern: Bool) async throws {
        let override: @Sendable (ScriptedRequest) async -> ScriptedReply? = { request in
            request.method == "tools/call" ? .stream([], end: dropped ? .dropped : .clean) : nil
        }
        let server = try await ScriptedHTTPServer(modern ? Standard.modern(override) : Standard.legacy(override))
        let client = try await MCPClient.connected(to: server, retries: 3)
        let error = await #expect(throws: (any Error).self) {
            _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(10))
        }
        #expect(isUnknownOutcome(error), "\(String(describing: error))")
        #expect(server.count("tools/call") == 1)
        await client.shutdown()
    }

    @Test("A server error isn't retried for a call, but is for a read", arguments: [500, 503])
    func serverErrors(status: Int) async throws {
        let failures = Mutex(0)
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            if request.method == "tools/call" { return .status(status) }
            guard request.method == "tools/list" else { return nil }
            return failures.withLock { count in
                count += 1
                return count == 1 ? .status(status) : nil
            }
        })
        let client = try await MCPClient.connected(to: server, retries: 2)
        #expect(server.count("tools/list") == 2)
        await #expect(throws: (any Error).self) {
            _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(10))
        }
        #expect(server.count("tools/call") == 1)
        await client.shutdown()
    }

    @Test("A gateway timeout leaves the outcome unknown")
    func gateway() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { $0.method == "tools/call" ? .status(504) : nil })
        let client = try await MCPClient.connected(to: server)
        let error = await #expect(throws: (any Error).self) {
            _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(10))
        }
        #expect(isUnknownOutcome(error), "\(String(describing: error))")
        #expect(server.count("tools/call") == 1)
        await client.shutdown()
    }

    @Test("A 401 on a call refreshes the credentials and leaves the resend to the caller")
    func unauthorizedCall() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            request.method == "tools/call" && request.headers["authorization"] == "Bearer token-1" ? .status(401) : nil
        })
        let tokens = RotatingTokens()
        let client = try await MCPClient.connected(to: server, auth: tokens)
        await #expect(throws: MCPCallError.authenticationRefreshed) {
            _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(10))
        }
        #expect(server.count("tools/call") == 1)
        #expect(await tokens.challenges == 1)
        let outcome = try await client.callToolRaw(name: "echo", arguments: [:])
        #expect(outcome.content == [.text("done")])
        #expect(server.last("tools/call")?.headers["authorization"] == "Bearer token-2")
        await client.shutdown()
    }

    @Test("A 401 on a read is repeated with the new credentials")
    func unauthorizedRead() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            request.headers["authorization"] == "Bearer token-1" ? .status(401) : nil
        })
        let client = try await MCPClient.connected(to: server, auth: RotatingTokens())
        #expect(await client.tools.map(\.name) == ["echo"])
        await client.shutdown()
    }

    @Test("A timeout closes the connection, and reconnecting doesn't repeat the call")
    func timeout() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            request.method == "tools/call" ? .stream([], end: .staysOpen) : nil
        })
        let client = try await MCPClient.connected(to: server)
        await #expect(throws: ToolCallTimeoutError.self) {
            _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .milliseconds(400))
        }
        #expect(await client.state == .notConnected)
        try await client.connectToRemoteServer(serverURL: server.url)
        #expect(server.count("tools/call") == 1)
        await client.shutdown()
    }

    @Test("Cancelling a call keeps the connection")
    func cancellation() async throws {
        let server = try await ScriptedHTTPServer(Standard.modern { request in
            request.tool == "slow" ? .stream([], end: .staysOpen) : nil
        })
        let client = try await MCPClient.connected(to: server)
        let call = Task { try await client.callToolRaw(name: "slow", arguments: [:]) }
        #expect(await eventually { server.count("tools/call") == 1 })
        call.cancel()
        await #expect(throws: (any Error).self) { _ = try await call.value }
        let outcome = try await client.callToolRaw(name: "echo", arguments: [:])
        #expect(outcome.content == [.text("done")])
        await client.shutdown()
    }

    @Test("A stdio server that exits during a call leaves the outcome unknown")
    func stdioExit() async throws {
        let server = ScriptedStdioServer { request in
            switch request.method {
            case "initialize": return [Standard.initialize(request)]
            case "tools/list": return [Standard.tools(request)]
            case "tools/call": return nil
            default: return []
            }
        }
        let client = MCPClient(name: "test", connectionTimeout: 5)
        try await client.connect(inPipe: server.input, outPipe: server.output)
        let error = await #expect(throws: (any Error).self) {
            _ = try await client.callToolRaw(name: "echo", arguments: [:], timeout: .seconds(5))
        }
        #expect(isUnknownOutcome(error), "\(String(describing: error))")
        #expect(await eventually { await client.state == .notConnected })
    }
}
