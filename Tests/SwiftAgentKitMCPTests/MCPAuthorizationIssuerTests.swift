import EasyJSON
import Foundation
import Synchronization
import Testing
@testable import SwiftAgentKit
@testable import SwiftAgentKitMCP

/// Completes the browser step: answers with the state it was sent and the configured `iss`.
private final class Browser: OAuthCallbackReceiver, @unchecked Sendable {
    let visited = Mutex<[URL]>([])
    let issuer: String?
    let error: String?
    init(issuer: String?, error: String? = nil) { (self.issuer, self.error) = (issuer, error) }

    func query(_ name: String) -> String? {
        visited.withLock { $0.last }.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?.first { $0.name == name }?.value
    }

    func waitForCallback(timeout: TimeInterval) async throws -> OAuthCallbackServer.CallbackResult {
        .init(authorizationCode: error == nil ? "code" : nil, state: query("state"), error: error,
              errorDescription: nil, issuer: issuer)
    }
}

private final class Exchanger: OAuthTokenExchanger, @unchecked Sendable {
    let endpoints = Mutex<[String]>([])
    func exchangeCodeForToken(
        authorizationCode: String, tokenEndpoint: String, clientId: String, clientSecret: String?, redirectURI: String,
        codeVerifier: String?, resourceURI: String?
    ) async throws -> OAuthToken {
        endpoints.withLock { $0.append(tokenEndpoint) }
        return OAuthToken(accessToken: "good", tokenType: "Bearer", expiresIn: 3600)
    }
}

@Suite("OAuth issuer binding")
struct MCPAuthorizationIssuerTests {
    private func flow(_ issuer: String?, promised: Bool) -> OAuthManualFlowRequired {
        var metadata = ["authorization_endpoint": "https://as.test/authorize", "token_endpoint": "https://as.test/token"]
        metadata["issuer"] = issuer
        if promised { metadata["authorization_response_iss_parameter_supported"] = "true" }
        return OAuthManualFlowRequired(
            authorizationURL: URL(string: "https://as.test/authorize")!,
            redirectURI: URL(string: "http://localhost:8080/oauth/callback")!, clientId: "c", additionalMetadata: metadata)
    }

    private func signIn(
        received: String?, promised: Bool, error: String? = nil
    ) async throws -> (Result<OAuthToken, any Error>, exchanges: Int) {
        let browser = Browser(issuer: received, error: error)
        let exchanger = Exchanger()
        let authenticator = OAuthAuthenticator(
            callbackReceiver: browser, tokenExchanger: exchanger,
            urlOpener: { url in browser.visited.withLock { $0.append(url) } })
        let result: Result<OAuthToken, any Error>
        do {
            result = .success(try await authenticator.completeManualOAuthFlow(
                oauthFlowError: flow("https://as.test", promised: promised), clientId: "c", clientSecret: nil))
        } catch { result = .failure(error) }
        return (result, exchanger.endpoints.withLock { $0.count })
    }

    @Test("The response's issuer decides whether the code is used", arguments: [
        ("https://as.test", true, true), ("https://as.test", false, true), (nil, false, true),
        (nil, true, false), ("https://evil.test", true, false), ("https://evil.test", false, false),
        ("https://as.test/", false, false), ("https://AS.test", false, false),
    ] as [(String?, Bool, Bool)])
    func responseIssuer(received: String?, promised: Bool, accepted: Bool) async throws {
        let (result, exchanges) = try await signIn(received: received, promised: promised)
        #expect(exchanges == (accepted ? 1 : 0))
        guard case .failure(let error) = result else { return #expect(accepted) }
        guard case OAuthError.issuerMismatch("https://as.test", received) = error else {
            Issue.record("Unexpected error \(error)")
            return
        }
        #expect(!accepted)
    }

    @Test("An error from another issuer isn't repeated to the user")
    func errorResponse() async throws {
        let (result, _) = try await signIn(received: "https://evil.test", promised: false, error: "visit evil.test")
        guard case .failure(let error) = result else {
            Issue.record("Expected a failure")
            return
        }
        #expect(!error.localizedDescription.contains("visit"))
    }

    @Test("Metadata that names another issuer isn't used")
    func metadataIssuer() async throws {
        let named = Mutex("")
        let server = try await ScriptedHTTPServer { _ in
            .json(["issuer": .string(named.withLock { $0 }), "token_endpoint": "https://as.test/token"])
        }
        let url = URL(string: "http://127.0.0.1:\(server.port)")!
        let client = OAuthServerMetadataClient()
        for issuer in [url.absoluteString, url.absoluteString + "/"] {
            named.withLock { $0 = issuer }
            #expect(try await client.discoverAuthorizationServerMetadata(issuerURL: url).issuer == issuer)
        }
        named.withLock { $0 = "https://honest.test" }
        await #expect(throws: (any Error).self) {
            _ = try await client.discoverAuthorizationServerMetadata(issuerURL: url)
        }
        let trusted = try await client.discoverAuthorizationServerMetadata(issuerURL: url, acceptsAnyIssuer: true)
        #expect(trusted.issuer == "https://honest.test")
    }

    /// An MCP server whose authorization server can move, and two authorization servers.
    private struct World {
        let mcp: ScriptedHTTPServer
        let first: ScriptedHTTPServer
        let second: ScriptedHTTPServer
        let usesSecond = Shared(false)

        init() async throws {
            func authorizationServer(_ clientID: String) async throws -> ScriptedHTTPServer {
                let port = Shared<UInt16>(0)
                let server = try await ScriptedHTTPServer { request in
                    let base = "http://127.0.0.1:\(port.value)"
                    if request.path == "/register" {
                        return .json([
                            "client_id": .string(clientID), "redirect_uris": ["http://localhost:8080/oauth/callback"],
                        ], status: 201)
                    }
                    guard request.path.contains("oauth-authorization-server") else { return .status(404) }
                    return .json([
                        "issuer": .string(base), "authorization_endpoint": .string(base + "/authorize"),
                        "token_endpoint": .string(base + "/token"), "registration_endpoint": .string(base + "/register"),
                        "code_challenge_methods_supported": ["S256"], "response_types_supported": ["code"],
                        "grant_types_supported": ["authorization_code"],
                    ])
                }
                port.value = server.port
                return server
            }
            let first = try await authorizationServer("client-1")
            let second = try await authorizationServer("client-2")
            let moved = usesSecond
            let port = Shared<UInt16>(0)
            mcp = try await ScriptedHTTPServer(Standard.modern { request in
                let base = "http://127.0.0.1:\(port.value)"
                if request.path.contains("oauth-protected-resource") {
                    let current = moved.value ? second.port : first.port
                    return .json([
                        "resource": .string(base + "/mcp"),
                        "authorization_servers": [.string("http://127.0.0.1:\(current)")],
                    ])
                }
                guard request.headers["authorization"] != "Bearer good" else { return nil }
                let challenge = "Bearer resource_metadata=\"\(base)/.well-known/oauth-protected-resource\""
                return .status(401, headers: ["WWW-Authenticate": challenge])
            })
            port.value = mcp.port
            (self.first, self.second) = (first, second)
        }
    }

    private func connect(
        _ world: World, _ storage: InMemoryTokenStorage, clientID: String? = nil
    ) async throws -> (Browser, Exchanger) {
        let browser = Browser(issuer: nil)
        let exchanger = Exchanger()
        let handler = MCPOAuthHandler(
            tokenStorage: storage,
            authenticator: OAuthAuthenticator(
                callbackReceiver: browser, tokenExchanger: exchanger,
                urlOpener: { url in browser.visited.withLock { $0.append(url) } }))
        let client = MCPClient(name: "test", connectionTimeout: 10)
        try await handler.connectToRemoteServer(
            client: client,
            config: MCPConfig.RemoteServerConfig(
                name: "server", url: world.mcp.url.absoluteString, maxRetries: 1, clientID: clientID))
        await client.shutdown()
        return (browser, exchanger)
    }

    @Test("A stored sign-in is used at its issuer only, and the client registers again after a move")
    func moves() async throws {
        let world = try await World()
        let storage = InMemoryTokenStorage()
        let (browser, _) = try await connect(world, storage)
        #expect(browser.query("client_id") == "client-1")
        #expect(try await storage.retrieveTokenWithConfig(for: "server")?.issuer == "http://127.0.0.1:\(world.first.port)")

        let (again, _) = try await connect(world, storage)
        #expect(again.visited.withLock { $0.isEmpty })

        world.usesSecond.value = true
        let (moved, exchanger) = try await connect(world, storage)
        #expect(moved.query("client_id") == "client-2")
        #expect(exchanger.endpoints.withLock { $0 } == ["http://127.0.0.1:\(world.second.port)/token"])
        #expect(try await storage.retrieveTokenWithConfig(for: "server")?.issuer == "http://127.0.0.1:\(world.second.port)")
    }

    @Test("A sign-in stored without an issuer is bound by its token endpoint")
    func oldStoredToken() async throws {
        func stored(_ endpoint: String) -> OAuthTokenWithConfig {
            OAuthTokenWithConfig(
                token: OAuthToken(accessToken: "good", tokenType: "Bearer"), tokenEndpoint: endpoint, clientId: "c")
        }
        #expect(stored("https://a/token").isIssued(by: "https://a", tokenEndpoint: "https://a/token"))
        #expect(!stored("https://a/token").isIssued(by: "https://b", tokenEndpoint: "https://b/token"))
        let old = Data(#"{"token":{"access_token":"x","token_type":"Bearer"},"tokenEndpoint":"https://a/token","clientId":"c"}"#.utf8)
        #expect(try JSONDecoder().decode(OAuthTokenWithConfig.self, from: old).issuer == nil)
    }

    @Test("A handler that starts no sign-in uses a stored one, and fails without opening the browser otherwise")
    func noNewSignIn() async throws {
        let world = try await World()
        let storage = InMemoryTokenStorage()
        let browser = Browser(issuer: nil)
        let handler = MCPOAuthHandler(
            tokenStorage: storage,
            authenticator: OAuthAuthenticator(
                callbackReceiver: browser, tokenExchanger: Exchanger(),
                urlOpener: { url in browser.visited.withLock { $0.append(url) } }),
            allowsNewSignIn: false)
        let config = MCPConfig.RemoteServerConfig(name: "server", url: world.mcp.url.absoluteString, maxRetries: 1)

        let client = MCPClient(name: "test", connectionTimeout: 10)
        await #expect(throws: OAuthManualFlowRequired.self) {
            try await handler.connectToRemoteServer(client: client, config: config)
        }
        #expect(browser.visited.withLock { $0.isEmpty })
        #expect(await client.state == .notConnected)

        _ = try await connect(world, storage)
        try await handler.connectToRemoteServer(client: client, config: config)
        #expect(await client.state == .connected)
        #expect(browser.visited.withLock { $0.isEmpty })
        await client.shutdown()
    }

    @Test("A configured client ID isn't sent to another issuer")
    func configuredClientID() async throws {
        let world = try await World()
        let storage = InMemoryTokenStorage()
        _ = try await connect(world, storage, clientID: "registered-by-hand")
        world.usesSecond.value = true
        let error = await #expect(throws: OAuthError.self) {
            _ = try await connect(world, storage, clientID: "registered-by-hand")
        }
        guard case .authorizationServerChanged = error else {
            Issue.record("Unexpected error \(String(describing: error))")
            return
        }
    }
}
