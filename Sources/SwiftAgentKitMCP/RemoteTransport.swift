//
//  RemoteTransport.swift
//  SwiftAgentKit
//
//  Created by SwiftAgentKit on 9/20/25.
//

import Foundation
import Logging
import MCP
import SwiftAgentKit

/// Streamable HTTP to a remote MCP server, over the MCP SDK's transport, which handles sessions, streams and resumption.
///
/// This layer adds authentication and decides what may be sent again. Only requests that read are: `initialize`,
/// `server/discover`, `ping`, the `list` methods and `resources/read` are repeated after a 5xx, a network error, or a
/// 401 answered with new credentials. A `tools/call` is sent once. When it may have run without an answer it fails
/// with ``MCPCallError/outcomeUnknown(reason:)``, and after a 401 with ``MCPCallError/authenticationRefreshed``.
public actor RemoteTransport: Transport {
    
    public enum RemoteTransportError: LocalizedError {
        case invalidURL(String)
        case authenticationFailed(String)
        case connectionFailed(String)
        case networkError(Swift.Error)
        case invalidResponse(String)
        case serverError(Int, String)
        case notConnected
        case oauthDiscoveryRequired(resourceMetadataURL: String)
        case oauthDiscoveryFailed(String)
        
        public var errorDescription: String? {
            switch self {
            case .invalidURL(let url):
                return "Invalid URL: \(url)"
            case .authenticationFailed(let message):
                return "Authentication failed: \(message)"
            case .connectionFailed(let message):
                return "Connection failed: \(message)"
            case .networkError(let error):
                return "Network error: \(error.localizedDescription)"
            case .invalidResponse(let message):
                return "Invalid response from server: \(message)"
            case .serverError(let code, let message):
                return "Server error \(code): \(message)"
            case .notConnected:
                return "Transport is not connected"
            case .oauthDiscoveryRequired(let resourceMetadataURL):
                return "OAuth discovery required for MCP server. Resource metadata available at: \(resourceMetadataURL)"
            case .oauthDiscoveryFailed(let message):
                return "OAuth discovery failed: \(message)"
            }
        }
    }
    
    public nonisolated let logger: Logger
    
    private let serverURL: URL
    private let authProvider: (any AuthenticationProvider)?
    private let urlSession: URLSession
    private let hasCustomSession: Bool
    private let requestTimeout: TimeInterval
    private let maxRetries: Int
    
    private var inner: HTTPClientTransport?
    private var pump: Task<Void, Never>?
    private var messageStream: AsyncThrowingStream<Data, Swift.Error>?
    private var messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation?
    private var credentials = RemoteCredentials()
    /// Whether the server accepted a request on this connection.
    private var hasSucceeded = false
    /// The last `initialize` sent, to ask for its HTTP status again when the server refused it.
    private var lastInitialize: Data?
    /// The HTTP status of the last request that failed with one.
    private(set) var lastFailureStatus: Int?
    /// Whether the server gave this connection a session ID.
    private var hadSession = false
    /// Whether the server forgot the session, which ended the connection.
    private var sessionEnded = false

    /// Requests that only read, or that are safe to repeat.
    static let resendableMethods: Set<String> = [
        Initialize.name, DiscoverServer.name, Ping.name, ListTools.name, ListResources.name,
        ListResourceTemplates.name, ReadResource.name, ListPrompts.name, InitializedNotification.name,
        OpenSubscriptionStream.name,
    ]

    /// How long a `tools/call` may stay silent on the wire. The caller's own timeout ends it long before.
    private static let toolCallIdleTimeout: TimeInterval = 24 * 60 * 60
    
    /// Initialize remote transport
    /// - Parameters:
    ///   - serverURL: URL of the remote MCP server
    ///   - authProvider: Authentication provider (optional)
    ///   - connectionTimeout: Kept for source compatibility. ``MCPClient`` bounds the connection as a whole.
    ///   - requestTimeout: How long a request may wait without receiving anything, in seconds (default: 60). A
    ///     `tools/call` isn't bound by it; its caller's timeout is.
    ///   - maxRetries: Maximum number of retry attempts for requests that are safe to repeat (default: 3)
    ///   - urlSession: A session whose configuration the transport uses (optional). It must not have a delegate:
    ///     requests run on other sessions, so a delegate that pins certificates would not be asked, and
    ///     ``connect()`` fails rather than skip it.
    public init(
        serverURL: URL,
        authProvider: (any AuthenticationProvider)? = nil,
        connectionTimeout: TimeInterval = 30.0,
        requestTimeout: TimeInterval = 60.0,
        maxRetries: Int = 3,
        urlSession: URLSession? = nil,
        logger: Logger? = nil
    ) {
        self.serverURL = serverURL
        self.authProvider = authProvider
        self.requestTimeout = requestTimeout
        self.maxRetries = max(0, maxRetries)
        self.logger = logger ?? SwiftAgentKitLogging.logger(
            for: .mcp("RemoteTransport"),
            metadata: SwiftAgentKitLogging.metadata(
                ("component", .string("RemoteTransport")),
                ("serverURL", .string(serverURL.absoluteString)),
                ("connectionTimeout", .stringConvertible(connectionTimeout)),
                ("requestTimeout", .stringConvertible(requestTimeout)),
                ("maxRetries", .stringConvertible(maxRetries))
            )
        )
        self.hasCustomSession = urlSession != nil
        if let urlSession {
            self.urlSession = urlSession
        } else {
            let config = HTTPClientTransport.defaultConfiguration
            config.timeoutIntervalForRequest = requestTimeout
            config.httpAdditionalHeaders = ["User-Agent": "SwiftAgentKit-MCP/1.0"]
            self.urlSession = URLSession(configuration: config)
        }
    }
    
    /// Opens the transport. The first request, not this, reaches the server.
    public func connect() async throws {
        guard inner == nil else {
            logger.debug("Already connected to remote MCP server")
            return
        }
        guard let scheme = serverURL.scheme?.lowercased(), ["http", "https"].contains(scheme), serverURL.host != nil else {
            throw RemoteTransportError.invalidURL(serverURL.absoluteString)
        }
        if hasCustomSession, urlSession.delegate != nil {
            throw RemoteTransportError.connectionFailed(
                "The URLSession has a delegate, which MCP requests would not go through. Pass a session without one")
        }

        let transport = HTTPClientTransport(
            endpoint: serverURL,
            configuration: urlSession.configuration,
            requestModifier: { [weak self] request in try await self?.prepare(&request) },
            logger: logger)
        try await transport.connect()
        let (stream, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        messageStream = stream
        messageContinuation = continuation
        inner = transport
        hasSucceeded = false
        lastFailureStatus = nil
        hadSession = false
        sessionEnded = false
        let incoming = await transport.receive()
        pump = Task { [weak self] in
            do {
                for try await message in incoming {
                    // The error a server sends with its 404 would hide that the session ended.
                    if await self?.sessionWasForgotten(by: transport) == true { return }
                    continuation.yield(message)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
    
    /// Disconnects from the remote server
    public func disconnect() async {
        guard let transport = inner else {
            logger.debug("Already disconnected from remote MCP server")
            return
        }
        inner = nil
        await transport.disconnect()
        messageContinuation?.finish()
        pump?.cancel()
        pump = nil
        // A connection that never worked leaves the caller's credentials alone, so it can try again with them.
        if hasSucceeded { await authProvider?.cleanup() }
        logger.info(
            "Disconnected from remote MCP server",
            metadata: SwiftAgentKitLogging.metadata(("serverURL", .string(serverURL.absoluteString)))
        )
    }
    
    /// Sends a message, and again when it is safe to repeat and the failure may pass.
    public func send(_ data: Data, options: TransportSendOptions) async throws {
        let envelope = try? JSONDecoder().decode(MessageEnvelope.self, from: data)
        let method = envelope?.method
        if method == Initialize.name { lastInitialize = data }
        if method == Initialize.name || method == DiscoverServer.name { lastFailureStatus = nil }
        let mayResend = method.map(Self.resendableMethods.contains) ?? false
        var retries = 0
        while true {
            guard let inner else { throw RemoteTransportError.notConnected }
            if sessionEnded { throw MCPSessionExpiredError() }
            if method != Initialize.name, await sessionWasForgotten(by: inner) { throw MCPSessionExpiredError() }
            let failure: any Swift.Error
            do {
                if method == DiscoverServer.name {
                    try await discover(data, envelope: envelope, options: options)
                } else {
                    try await inner.send(data, options: options)
                }
                hasSucceeded = true
                // A 404 with a JSON-RPC error ends the session without a failure.
                if await sessionWasForgotten(by: inner) { throw MCPSessionExpiredError() }
                if !hadSession, await inner.sessionID != nil { hadSession = true }
                return
            } catch let error as MCPSessionExpiredError {
                throw error
            } catch {
                failure = Self.unwrapped(error)
            }
            try Task.checkCancellation()

            if let status = failure as? HTTPStatusError, status.isSessionExpired {
                lastFailureStatus = status.statusCode
                throw endSession()
            }
            if let status = failure as? HTTPStatusError {
                lastFailureStatus = status.statusCode
                if status.statusCode == 401 || status.statusCode == 403 {
                    let refused = RemoteTransportError.serverError(
                        status.statusCode, "The server didn't accept the request's credentials")
                    if authProvider != nil, mayResend, retries >= maxRetries { throw refused }
                    try await refreshCredentials(after: status)
                    if method == CallTool.name { throw MCPCallError.authenticationRefreshed }
                    guard mayResend else { throw refused }
                    retries += 1
                    continue
                }
            }
            guard mayResend, retries < maxRetries, Self.isTransient(failure) else {
                throw Self.reported(failure, method: method)
            }
            retries += 1
            // 1s, 2s, 4s, ... after a server error; 1s after a network error.
            let delay = failure is HTTPStatusError ? pow(2.0, Double(retries - 1)) : 1.0
            logger.warning(
                "Request failed, retrying",
                metadata: SwiftAgentKitLogging.metadata(
                    ("method", .string(method ?? "")),
                    ("attempt", .stringConvertible(retries)),
                    ("maxRetries", .stringConvertible(maxRetries)),
                    ("error", .string(String(describing: failure)))
                )
            )
            try await Task.sleep(for: .seconds(delay))
        }
    }
    
    /// Receives data from the remote server
    public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        guard let messageStream else {
            return AsyncThrowingStream { $0.finish(throwing: RemoteTransportError.notConnected) }
        }
        return messageStream
    }

    public func didNegotiate(protocolVersion version: String) async {
        await inner?.didNegotiate(protocolVersion: version)
    }

    @discardableResult
    public func abandonRequest(_ id: ID) async -> Bool {
        await inner?.abandonRequest(id) ?? false
    }

    public func authorizationEnd(of id: ID) async -> ContinuousClock.Instant? {
        await inner?.authorizationEnd(of: id)
    }

    public func authorizationDuration(of id: ID, since start: ContinuousClock.Instant) async -> Duration? {
        await inner?.authorizationDuration(of: id, since: start)
    }

    // MARK: - Session

    /// Whether `transport` lost the session the server gave it, and if so ends the connection.
    ///
    /// The SDK drops the session ID when the server answers `404` to it, or when the server's event stream does.
    private func sessionWasForgotten(by transport: HTTPClientTransport) async -> Bool {
        if sessionEnded { return true }
        guard hadSession, transport === inner, await transport.sessionID == nil, transport === inner else {
            return false
        }
        endSession()
        return true
    }

    /// Ends the connection because the server no longer knows its session, usually after a restart.
    ///
    /// Every request still waiting fails with ``MCPSessionExpiredError``, and so does every later one. MCP asks the
    /// client to start a new session, which connecting again does.
    @discardableResult
    private func endSession() -> MCPSessionExpiredError {
        let error = MCPSessionExpiredError()
        guard !sessionEnded else { return error }
        sessionEnded = true
        logger.warning(
            "The MCP server no longer knows the session; closing the connection",
            metadata: SwiftAgentKitLogging.metadata(("serverURL", .string(serverURL.absoluteString))))
        messageContinuation?.finish(throwing: error)
        return error
    }

    // MARK: - Errors

    private static func unwrapped(_ error: any Swift.Error) -> any Swift.Error {
        if case .transportError(let underlying)? = error as? MCPError { return unwrapped(underlying) }
        return error
    }

    private static func isTransient(_ error: any Swift.Error) -> Bool {
        if let status = error as? HTTPStatusError { return (500...599).contains(status.statusCode) }
        if case .serverError(let status, _)? = error as? RemoteTransportError { return (500...599).contains(status) }
        return (error as? URLError).map { $0.code != .cancelled && !isPermanent($0.code) } ?? false
    }

    private static func isPermanent(_ code: URLError.Code) -> Bool {
        [.badURL, .unsupportedURL, .appTransportSecurityRequiresSecureConnection, .serverCertificateUntrusted,
         .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid].contains(code)
    }

    /// Failures that happen before a request reaches the server.
    private static func wasNeverSent(_ code: URLError.Code) -> Bool {
        isPermanent(code) || [
            .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet, .secureConnectionFailed,
            .clientCertificateRejected, .clientCertificateRequired, .dataNotAllowed, .internationalRoamingOff,
            .callIsActive,
        ].contains(code)
    }

    private static func reported(_ error: any Swift.Error, method: String?) -> any Swift.Error {
        let isToolCall = method == CallTool.name
        switch error {
        case let status as HTTPStatusError:
            // A gateway lost the server's answer; the server may have run the call.
            if isToolCall, [502, 504].contains(status.statusCode) {
                return MCPCallError.outcomeUnknown(reason: "HTTP \(status.statusCode)")
            }
            return RemoteTransportError.serverError(status.statusCode, status.errorDescription ?? "")
        case let error as URLError:
            if isToolCall, !wasNeverSent(error.code) {
                return MCPCallError.outcomeUnknown(reason: error.localizedDescription)
            }
            return RemoteTransportError.networkError(error)
        default:
            return error
        }
    }

    // MARK: - Credentials

    /// Adds the credentials to a request, whichever of the SDK's requests it is.
    private func prepare(_ request: inout URLRequest) async throws {
        if let body = request.httpBody, (try? JSONDecoder().decode(MessageEnvelope.self, from: body))?.method == CallTool.name {
            request.timeoutInterval = Self.toolCallIdleTimeout
        }
        guard let authProvider else { return }
        do {
            let headers = credentials.headers(try await authProvider.authenticationHeaders())
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        } catch let error as OAuthManualFlowRequired {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.error(
                "Failed to get authentication headers",
                metadata: SwiftAgentKitLogging.metadata(("error", .string(String(describing: error)))))
            throw RemoteTransportError.authenticationFailed(error.localizedDescription)
        }
    }

    /// Answers a 401 or 403 with new credentials, or throws the error that says what the host has to do.
    private func refreshCredentials(after status: HTTPStatusError) async throws {
        let challenge = status.value(forHeader: "WWW-Authenticate")
        guard let authProvider else {
            if let challenge, let metadataURL = extractResourceMetadataURL(from: challenge),
                challenge.lowercased().contains("bearer") || challenge.lowercased().contains("oauth")
            {
                throw RemoteTransportError.oauthDiscoveryRequired(resourceMetadataURL: metadataURL)
            }
            if status.statusCode == 403 { throw RemoteTransportError.serverError(403, status.errorDescription ?? "") }
            if let challenge, challenge.lowercased().contains("bearer") || challenge.lowercased().contains("oauth") {
                throw RemoteTransportError.authenticationFailed(
                    "OAuth authentication required but no OAuth provider configured. Consider using OAuthDiscoveryAuthProvider.")
            }
            throw RemoteTransportError.authenticationFailed("No authentication provider available for 401 challenge")
        }
        // Without a challenge a 403 is a refusal that new credentials won't change.
        if status.statusCode == 403, challenge == nil {
            throw RemoteTransportError.serverError(403, status.errorDescription ?? "")
        }
        do {
            let headers = try await authProvider.handleAuthenticationChallenge(
                AuthenticationChallenge(
                    statusCode: status.statusCode, headers: status.headers, body: nil,
                    serverInfo: serverURL.absoluteString))
            credentials.replaceRejected(with: headers)
        } catch let error as OAuthManualFlowRequired {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RemoteTransportError.authenticationFailed("Authentication refresh failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Handshake requests

    /// Sends `server/discover` itself rather than through the SDK's transport, which keeps the body of an error
    /// response only when its id matches. Era detection needs the status and the body in every case.
    private func discover(_ data: Data, envelope: MessageEnvelope?, options: TransportSendOptions) async throws {
        var request = handshakeRequest(data, headers: options.headers)
        if let version = envelope?.params?.meta?.protocolVersion {
            request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
        }
        try await prepare(&request)
        let (reply, response) = try await exchange(request)
        guard (200..<300).contains(response.statusCode) else {
            if response.statusCode == 401 || response.statusCode == 403 {
                throw HTTPStatusError(statusCode: response.statusCode, headers: Self.headers(of: response))
            }
            lastFailureStatus = response.statusCode
            throw RemoteTransportError.serverError(response.statusCode, String(decoding: reply, as: UTF8.self))
        }
        guard var message = try? JSONDecoder().decode([String: JSONValue].self, from: reply),
            message["result"] != nil || message["error"] != nil
        else { throw RemoteTransportError.invalidResponse("The server/discover reply is not a JSON-RPC response") }
        // A server that couldn't read the request answers it with a null id.
        message["id"] = envelope?.id
        messageContinuation?.yield(try JSONEncoder().encode(message))
    }

    /// The HTTP status the server refuses `initialize` with. The SDK delivers a JSON-RPC refusal without it, so this
    /// sends `initialize` again; it only reads.
    func refusedHandshakeStatus() async -> Int? {
        guard inner != nil, let lastInitialize else { return nil }
        self.lastInitialize = nil
        var request = handshakeRequest(lastInitialize, headers: [:])
        guard (try? await prepare(&request)) != nil, let (_, response) = try? await exchange(request) else { return nil }
        return response.statusCode
    }

    private func handshakeRequest(_ body: Data, headers: [String: String]) -> URLRequest {
        var request = URLRequest(url: serverURL)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    /// Sends a request and reads the JSON body, or the first JSON-RPC response on an event stream. The stream isn't
    /// read to its end, which a server may never reach.
    private func exchange(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await urlSession.bytes(for: request, delegate: CredentialStrippingRedirects())
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse else {
            throw RemoteTransportError.invalidResponse("Non-HTTP response received")
        }
        let limit = 4 << 20
        if response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true {
            var event = ""
            var size = 0
            for try await line in bytes.lines {
                size += line.utf8.count
                guard size <= limit else { break }
                guard line.hasPrefix("data:") else {
                    event = ""
                    continue
                }
                event += line + "\n"
                if let message = extractJSONFromSSE(event),
                    let object = try? JSONDecoder().decode([String: JSONValue].self, from: message)
                {
                    if object["method"] == nil { return (message, response) }
                    event = ""
                }
            }
            throw RemoteTransportError.invalidResponse("The event stream ended without a response")
        }
        var body = Data()
        for try await byte in bytes {
            body.append(byte)
            guard body.count <= limit else { throw RemoteTransportError.invalidResponse("The response is too large") }
        }
        return (body, response)
    }

    private static func headers(of response: HTTPURLResponse) -> [String: String] {
        response.allHeaderFields.reduce(into: [:]) { headers, field in
            if let name = field.key as? String, let value = field.value as? String { headers[name] = value }
        }
    }
    
    /// Extracts JSON data from Server-Sent Events format
    /// - Parameter sseMessage: The SSE message string
    /// - Returns: The JSON data if found, nil otherwise
    nonisolated func extractJSONFromSSE(_ sseMessage: String) -> Data? {
        let lines = sseMessage.components(separatedBy: .newlines)
        var jsonStrings: [String] = []
        
        // Process each line to extract data fields
        for line in lines {
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            
            // Handle different SSE data formats:
            // - "data: json_content"
            // - "data:json_content" (no space)
            // - "data: " followed by JSON
            if trimmedLine.hasPrefix("data:") {
                let dataContent = String(trimmedLine.dropFirst(5)) // Remove "data:" prefix
                let trimmedData = dataContent.trimmingCharacters(in: .whitespaces)
                
                // Skip empty data fields (used as separators in SSE)
                if !trimmedData.isEmpty {
                    jsonStrings.append(trimmedData)
                }
            }
        }
        
        // If we found data fields, join them (SSE allows multiple data fields per event)
        if !jsonStrings.isEmpty {
            let combinedJSON = jsonStrings.joined(separator: "\n")
            return combinedJSON.data(using: .utf8)
        }
        
        // If no data fields found, check if the entire message is JSON (fallback)
        let trimmedMessage = sseMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedMessage.isEmpty && (trimmedMessage.hasPrefix("{") || trimmedMessage.hasPrefix("[")) {
            return trimmedMessage.data(using: .utf8)
        }
        
        return nil
    }
    
    /// Extract resource_metadata URL from WWW-Authenticate header
    /// - Parameter wwwAuthenticate: The WWW-Authenticate header value
    /// - Returns: The resource metadata URL if found
    private nonisolated func extractResourceMetadataURL(from wwwAuthenticate: String) -> String? {
        // Look for resource_metadata="url" pattern
        let pattern = #"resource_metadata="([^"]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: wwwAuthenticate, options: [], range: NSRange(wwwAuthenticate.startIndex..., in: wwwAuthenticate)),
              let range = Range(match.range(at: 1), in: wwwAuthenticate) else {
            return nil
        }
        return String(wwwAuthenticate[range])
    }
    
}

/// The parts of a JSON-RPC message the transport's rules depend on.
private struct MessageEnvelope: Decodable {
    struct Params: Decodable {
        struct Meta: Decodable {
            var protocolVersion: String?

            private enum CodingKeys: String, CodingKey {
                case protocolVersion = "io.modelcontextprotocol/protocolVersion"
            }
        }

        var meta: Meta?

        private enum CodingKeys: String, CodingKey {
            case meta = "_meta"
        }
    }

    var id: JSONValue?
    var method: String?
    var params: Params?
}

/// Which credentials to send: the provider's, or the ones it returned for a challenge as long as it still offers the
/// ones the server rejected.
private struct RemoteCredentials {
    private var offered: [String: String] = [:]
    private var rejected: [String: String]?
    private var replacement: [String: String] = [:]

    mutating func headers(_ headers: [String: String]) -> [String: String] {
        offered = headers
        guard headers == rejected else { return headers }
        return headers.merging(replacement) { _, new in new }
    }

    mutating func replaceRejected(with headers: [String: String]) {
        rejected = offered
        replacement = headers
    }
}

/// Follows redirects, but keeps a request's headers from another origin. They can hold credentials.
private final class CredentialStrippingRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        func origin(_ url: URL?) -> String { "\(url?.scheme ?? "")://\(url?.host ?? ""):\(url?.port ?? -1)" }
        guard origin(request.url) != origin(task.originalRequest?.url) else { return request }
        var request = request
        let kept: Set<String> = ["accept", "content-type", "mcp-protocol-version", "mcp-method"]
        for name in (request.allHTTPHeaderFields ?? [:]).keys where !kept.contains(name.lowercased()) {
            request.setValue(nil, forHTTPHeaderField: name)
        }
        return request
    }
}
