import Foundation
import Logging
import MCP
import SwiftAgentKit

/// One physical connection to a server that can carry several handshake attempts.
///
/// The SDK's `Client` closes its transport when a handshake fails. Era detection has to try another handshake on the
/// same process, so each attempt gets an ``MCPAttemptTransport`` of its own, and only the accepted one closes the
/// connection.
actor MCPConnectionChannel {
    nonisolated let base: any Transport
    private var pump: Task<Void, Never>?
    private var current: MCPAttemptTransport?
    private var end: Result<Void, any Error>?
    private var isClosed = false

    init(base: any Transport) {
        self.base = base
    }

    func open() async throws {
        try await base.connect()
        let messages = await base.receive()
        pump = Task { [weak self] in
            do {
                for try await message in messages { await self?.current?.deliver(message) }
                await self?.finish(.success(()))
            } catch {
                await self?.finish(.failure(error))
            }
        }
    }

    /// A transport for the next handshake. Messages go to it from now on.
    func newAttempt() async -> MCPAttemptTransport {
        let attempt = MCPAttemptTransport(channel: self)
        current = attempt
        if let end { await attempt.finish(end) }
        return attempt
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        await base.disconnect()
        pump?.cancel()
    }

    private func finish(_ result: Result<Void, any Error>) async {
        end = result
        await current?.finish(result)
    }
}

/// What a server replied to a handshake request, before the SDK interprets it.
enum MCPHandshakeReply: Sendable {
    case result(JSONValue)
    case error(code: Int, message: String?, data: JSONValue?)
}

/// The transport of one handshake attempt, and of the connection once the attempt is accepted.
actor MCPAttemptTransport: Transport {
    nonisolated let logger: Logger
    nonisolated var isSessionless: Bool { channel.base.isSessionless }

    private nonisolated let channel: MCPConnectionChannel
    private let messages: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private var handshakeID: JSONValue?
    private var isAccepted = false
    private(set) var reply: MCPHandshakeReply?

    /// Subscriptions asked for that the server hasn't ended, by request ID. The SDK asks again for one that ended.
    private var subscriptions: Set<String> = []
    private var hasLostSubscription = false
    private var reopenCount = 0
    private var reopenHandler: (@Sendable (Int) async -> Void)?

    init(channel: MCPConnectionChannel) {
        self.channel = channel
        logger = channel.base.logger
        (messages, continuation) = AsyncThrowingStream.makeStream()
    }

    /// The handshake succeeded: from now on disconnecting closes the connection.
    func accept() {
        isAccepted = true
        handshakeID = nil
    }

    /// `handler` gets the number of repeated requests so far.
    func onSubscriptionReopen(_ handler: @escaping @Sendable (Int) async -> Void) {
        reopenHandler = handler
    }

    /// A response to a subscription request, success or error, ends the subscription.
    private func noteEndedSubscription(_ message: Data) {
        // Looking for the ID first spares decoding every large result.
        for id in subscriptions where message.range(of: Data(id.utf8)) != nil {
            guard let object = try? JSONDecoder().decode(JSONValue.self, from: message),
                object["method"] == nil, object["id"]?.jsonString == id
            else { continue }
            subscriptions.remove(id)
            hasLostSubscription = true
            return
        }
    }

    private func noteSubscriptionRequest(_ data: Data) {
        guard data.range(of: Self.subscriptionMethod) != nil,
            let object = try? JSONDecoder().decode(JSONValue.self, from: data),
            object["method"]?.stringValue == OpenSubscriptionStream.name, let id = object["id"]
        else { return }
        subscriptions.insert(id.jsonString)
        guard hasLostSubscription else { return }
        hasLostSubscription = false
        reopenCount += 1
        if let reopenHandler { Task { [reopenCount] in await reopenHandler(reopenCount) } }
    }

    /// Without the slash, which JSON may escape.
    private static let subscriptionMethod = Data("subscriptions".utf8)

    func deliver(_ message: Data) {
        noteEndedSubscription(message)
        if let handshakeID, reply == nil, let object = try? JSONDecoder().decode(JSONValue.self, from: message),
            object["id"] == handshakeID, object["method"] == nil
        {
            if let error = object["error"] {
                reply = .error(
                    code: error["code"]?.intValue ?? 0, message: error["message"]?.stringValue, data: error["data"])
            } else if let result = object["result"] {
                reply = .result(result)
            }
        }
        continuation.yield(message)
    }

    func finish(_ result: Result<Void, any Error>) {
        switch result {
        case .success: continuation.finish()
        case .failure(let error): continuation.finish(throwing: error)
        }
    }

    // MARK: Transport

    func connect() async throws {}

    func disconnect() async {
        continuation.finish()
        if isAccepted { await channel.close() }
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        if !isAccepted, handshakeID == nil, let object = try? JSONDecoder().decode(JSONValue.self, from: data),
            let method = object["method"]?.stringValue,
            method == Initialize.name || method == DiscoverServer.name
        {
            handshakeID = object["id"]
        }
        noteSubscriptionRequest(data)
        try await channel.base.send(data, options: options)
    }

    func receive() -> AsyncThrowingStream<Data, any Error> { messages }

    func didNegotiate(protocolVersion version: String) async {
        await channel.base.didNegotiate(protocolVersion: version)
    }

    @discardableResult
    func abandonRequest(_ id: ID) async -> Bool {
        // The client gave this one up itself.
        if !subscriptions.isEmpty, let id = try? JSONEncoder().encode(id) {
            subscriptions.remove(String(decoding: id, as: UTF8.self))
        }
        return await channel.base.abandonRequest(id)
    }

    func authorizationEnd(of id: ID) async -> ContinuousClock.Instant? {
        await channel.base.authorizationEnd(of: id)
    }

    func authorizationDuration(of id: ID, since start: ContinuousClock.Instant) async -> Duration? {
        await channel.base.authorizationDuration(of: id, since: start)
    }
}
