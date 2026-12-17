import Foundation
import Logging
import MCP
import SwiftAgentKit

/// How to reach a server.
struct MCPConnectionEndpoint: Sendable {
    enum Kind: Sendable {
        case http
        case stdio
    }

    var kind: Kind
    /// Opens the server: launches the process, or makes the HTTP transport.
    var open: @Sendable () async throws -> any Transport
    /// Whether `open` can be called a second time, which starts the process again.
    var canRestart: Bool
}

/// Connects to a server in whichever era it speaks.
///
/// Over HTTP a modern request goes first, and a `400` without a modern error in its body means legacy. Over stdio
/// `initialize` goes first, and a rejection is confirmed with `server/discover` on the same process. A pin allows one
/// era only, and a remembered era is tried first and probed once when it no longer holds.
actor MCPEraNegotiator {
    struct Connection: Sendable {
        var client: Client
        var info: MCPServerConnectionInfo
        var transport: MCPAttemptTransport
    }

    private enum Handshake {
        case initialize
        case discover(version: String)

        var method: String {
            switch self {
            case .initialize: return Initialize.name
            case .discover: return DiscoverServer.name
            }
        }

        var offeredVersion: String {
            switch self {
            case .initialize: return MCPClientVersions.legacy[0]
            case .discover(let version): return version
            }
        }
    }

    private enum Outcome {
        case connected(Connection)
        /// `initialize` was answered with a modern revision.
        case answeredModern(version: String)
        case modernError(MCPModernError, httpStatus: Int?)
        case rejected(httpStatus: Int?, reason: String)
        case noAnswer(any Error)
    }

    private let endpoint: MCPConnectionEndpoint
    private let pin: MCPProtocolPin
    private let remembered: MCPProtocolEra?
    /// How long an HTTP server gets to answer the first modern request.
    private let probeLimit: Duration
    /// How long a stdio process gets to confirm the modern era after it rejected `initialize`.
    private let confirmLimit: Duration
    private let makeClient: @Sendable (Client.ProtocolMode) async -> Client
    private let logger: Logger

    private var channel: MCPConnectionChannel?
    private var hasRestarted = false
    private var isAborted = false
    private var source: MCPEraSource = .probe
    private var attempts: [MCPEraDetectionAttempt] = []
    private var contradictsRemembered = false
    private let started = ContinuousClock.now

    init(
        endpoint: MCPConnectionEndpoint,
        pin: MCPProtocolPin,
        remembered: MCPProtocolEra?,
        connectionTimeout: Duration,
        makeClient: @escaping @Sendable (Client.ProtocolMode) async -> Client,
        logger: Logger
    ) {
        self.endpoint = endpoint
        self.pin = pin
        self.remembered = pin == .auto ? remembered : nil
        self.probeLimit = connectionTimeout / 2
        self.confirmLimit = min(.seconds(5), connectionTimeout / 2)
        self.makeClient = makeClient
        self.logger = logger
    }

    var trace: MCPEraDetectionTrace {
        MCPEraDetectionTrace(
            source: source, attempts: attempts, elapsed: ContinuousClock.now - started,
            contradictsRemembered: contradictsRemembered)
    }

    /// Closes whatever is open. A handshake in progress fails.
    func abort() async {
        isAborted = true
        await channel?.close()
    }

    func connect() async throws -> Connection {
        switch pin {
        case .modern:
            source = .pin
            return try await connected(discover(limit: nil))
        case .legacy:
            source = .pin
            return try await connected(attempt(.initialize, limit: nil))
        case .auto:
            break
        }

        var prior: Outcome?
        if let remembered {
            source = .remembered
            let outcome: Outcome
            switch remembered {
            case .modern:
                outcome = try await discover(limit: endpoint.kind == .http ? probeLimit : confirmLimit)
            case .legacy:
                outcome = try await attempt(.initialize, limit: nil)
            }
            switch outcome {
            case .connected(let connection):
                return connection
            case .modernError(let error, _) where remembered == .modern:
                throw error
            case .modernError, .answeredModern, .rejected:
                contradictsRemembered = true
            case .noAnswer(let error):
                // Silence says nothing about the era. A stdio server that went quiet on `server/discover` may be an
                // old one that stops answering after an unknown method, so it gets `initialize` on a new process.
                guard remembered == .modern, endpoint.kind == .stdio, endpoint.canRestart else { throw error }
                try await restart()
            }
            source = .probe
            // The failed attempt stands in for the probe's first request when the two are the same.
            switch (endpoint.kind, remembered, outcome) {
            case (_, _, .noAnswer): break
            case (.http, .modern, _), (.stdio, .legacy, _): prior = outcome
            default: break
            }
        }
        switch endpoint.kind {
        case .http: return try await probeHTTP(prior: prior)
        case .stdio: return try await probeStdio(prior: prior)
        }
    }

    // MARK: - Probes

    private func probeHTTP(prior: Outcome?) async throws -> Connection {
        let outcome: Outcome
        if let prior {
            outcome = prior
        } else {
            outcome = try await discover(limit: probeLimit)
        }
        switch outcome {
        case .rejected:
            return try await connected(attempt(.initialize, limit: nil))
        case .connected, .modernError, .answeredModern, .noAnswer:
            return try connected(outcome)
        }
    }

    private func probeStdio(prior: Outcome?) async throws -> Connection {
        let first: Outcome
        if let prior {
            first = prior
        } else {
            first = try await attempt(.initialize, limit: nil)
        }
        switch first {
        case .connected, .noAnswer:
            return try connected(first)
        case .modernError, .answeredModern, .rejected:
            break
        }
        let canRestart = endpoint.canRestart && !hasRestarted
        let confirmation = try await discover(limit: canRestart ? confirmLimit : nil)
        switch confirmation {
        case .rejected, .noAnswer:
            guard canRestart else { return try connected(confirmation) }
            try await restart()
            return try await connected(discover(limit: nil))
        case .connected, .modernError, .answeredModern:
            return try connected(confirmation)
        }
    }

    /// The connection, or the error that says why there is none.
    private func connected(_ outcome: Outcome) throws -> Connection {
        let status: Int?
        let reason: String
        switch outcome {
        case .connected(let connection):
            return connection
        case .modernError(let error, _) where pin != .legacy:
            throw error
        case .noAnswer(let error):
            throw error
        case .modernError(let error, let httpStatus):
            (status, reason) = (httpStatus, error.localizedDescription)
        case .answeredModern(let version):
            (status, reason) = (nil, "it answered with version \(version)")
        case .rejected(let httpStatus, let message):
            (status, reason) = (httpStatus, message)
        }
        if pin == .auto { throw MCPEraDetectionError.handshakeRefused(httpStatus: status, reason: reason) }
        throw MCPEraDetectionError.pinnedEraRefused(pin: pin, httpStatus: status, reason: reason)
    }

    /// `server/discover`, again with a revision from the server's own list when it refuses the offered one.
    private func discover(limit: Duration?) async throws -> Outcome {
        var version = MCPClientVersions.modern[0]
        var offered: Set<String> = []
        while true {
            offered.insert(version)
            let outcome = try await attempt(.discover(version: version), limit: limit)
            guard case .modernError(.unsupportedProtocolVersion(let supported), _) = outcome else { return outcome }
            guard let common = MCPClientVersions.modern.first(where: { supported.contains($0) && !offered.contains($0) })
            else { throw MCPEraDetectionError.noCommonVersion(server: supported, client: MCPClientVersions.modern) }
            version = common
        }
    }

    private func restart() async throws {
        hasRestarted = true
        logger.info("Starting the MCP server again to settle its protocol era")
        await channel?.close()
        channel = nil
        let start = ContinuousClock.now
        _ = try await openChannel()
        attempts.append(.init(request: "restart", outcome: .restarted, elapsed: ContinuousClock.now - start))
    }

    private func openChannel() async throws -> MCPConnectionChannel {
        if let channel { return channel }
        let opened = MCPConnectionChannel(base: try await endpoint.open())
        channel = opened
        guard !isAborted else {
            await opened.close()
            throw CancellationError()
        }
        try await opened.open()
        return opened
    }

    // MARK: - One attempt

    private func attempt(_ handshake: Handshake, limit: Duration?) async throws -> Outcome {
        let start = ContinuousClock.now
        let remote: RemoteTransport?
        let transport: MCPAttemptTransport
        do {
            let channel = try await openChannel()
            remote = channel.base as? RemoteTransport
            transport = await channel.newAttempt()
        } catch {
            record(handshake, .failed(reason: error.localizedDescription), nil, since: start)
            throw error
        }
        let client: Client
        switch handshake {
        case .initialize: client = await makeClient(.handshake)
        case .discover(let version): client = await makeClient(.stateless(version: version))
        }
        do {
            let connection = try await withWallClock(limit, onTimeout: { await client.disconnect() }) {
                try await client.connect(transport: transport)
            }
            await transport.accept()
            record(handshake, .answered(version: connection.protocolVersion), nil, since: start)
            var capabilities: JSONValue = .object([:])
            if case .result(let result) = await transport.reply { capabilities = result["capabilities"] ?? capabilities }
            let info = MCPServerConnectionInfo(
                era: MCPProtocolEra(version: connection.protocolVersion),
                protocolVersion: connection.protocolVersion,
                serverInfo: connection.serverInfo.map {
                    MCPServerInfo(name: $0.name, version: $0.version, title: $0.title)
                },
                capabilities: capabilities,
                instructions: connection.instructions,
                detection: trace)
            return .connected(Connection(client: client, info: info, transport: transport))
        } catch {
            return try await classify(
                error, of: handshake, reply: await transport.reply, remote: remote, since: start)
        }
    }

    /// What a failed handshake says about the server. Throws when it says nothing about its era.
    private func classify(
        _ error: any Error, of handshake: Handshake, reply: MCPHandshakeReply?, remote: RemoteTransport?,
        since start: ContinuousClock.Instant
    ) async throws -> Outcome {
        if error is CancellationError || Task.isCancelled {
            record(handshake, .failed(reason: "cancelled"), nil, since: start)
            throw CancellationError()
        }
        switch reply {
        case .error(let code, let message, let data):
            // The SDK delivers a JSON-RPC error without its HTTP status, so ask for `initialize`'s again.
            let status = await remote?.refusedHandshakeStatus()
            if let modern = MCPModernError(code: code, message: message, data: data) {
                record(handshake, .modernError(code: code), status, since: start)
                return .modernError(modern, httpStatus: status)
            }
            let reason = message ?? "error \(code)"
            if let status, status >= 300, status != 400 {
                record(handshake, .failed(reason: reason), status, since: start)
                throw RemoteTransport.RemoteTransportError.serverError(status, reason)
            }
            record(handshake, .rejected(code: code), status, since: start)
            return .rejected(httpStatus: status, reason: reason)
        case .result(let result):
            if case .initialize = handshake {
                let version = result["protocolVersion"]?.stringValue ?? "unknown"
                record(handshake, .answered(version: version), nil, since: start)
                if version != "unknown", MCPProtocolEra(version: version) == .modern {
                    return .answeredModern(version: version)
                }
                throw MCPEraDetectionError.noCommonVersion(server: [version], client: MCPClientVersions.legacy)
            }
            if let modern = MCPModernError(error) {
                record(handshake, .modernError(code: modern.code), nil, since: start)
                return .modernError(modern, httpStatus: nil)
            }
            record(handshake, .rejected(code: nil), nil, since: start)
            return .rejected(httpStatus: nil, reason: "the server/discover result could not be read")
        case nil:
            break
        }
        let status = await remote?.lastFailureStatus
        if case .serverError(let status, let body)? = error as? RemoteTransport.RemoteTransportError {
            let details = (try? JSONDecoder().decode(JSONValue.self, from: Data(body.utf8)))?["error"]
            let code = details?["code"]?.intValue
            if let code,
                let modern = MCPModernError(code: code, message: details?["message"]?.stringValue, data: details?["data"])
            {
                record(handshake, .modernError(code: code), status, since: start)
                return .modernError(modern, httpStatus: status)
            }
            // Only a 400 is evidence of a legacy server. A 404, 405, 429 or 5xx is a connection error.
            if status == 400 {
                record(handshake, .rejected(code: code), status, since: start)
                return .rejected(httpStatus: status, reason: details?["message"]?.stringValue ?? "bad request")
            }
        }
        if let timeout = error as? WallClockTimeout {
            record(handshake, .noAnswer, nil, since: start)
            return .noAnswer(MCPClient.MCPClientError.connectionTimeout(timeout.limit.timeInterval))
        }
        if remote == nil, MCPClient.isClosedConnection(error) {
            record(handshake, .noAnswer, nil, since: start)
            return .noAnswer(
                MCPClient.MCPClientError.processTerminated("The MCP server closed the connection without answering \(handshake.method)"))
        }
        record(handshake, .failed(reason: error.localizedDescription), status, since: start)
        throw error
    }

    private func record(
        _ handshake: Handshake, _ outcome: MCPEraDetectionAttempt.Outcome, _ httpStatus: Int?,
        since start: ContinuousClock.Instant
    ) {
        attempts.append(
            MCPEraDetectionAttempt(
                request: handshake.method, offeredVersion: handshake.offeredVersion, outcome: outcome,
                httpStatus: httpStatus, elapsed: ContinuousClock.now - start))
    }
}
