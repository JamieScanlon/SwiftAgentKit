import Foundation
import MCP
import SwiftAgentKit

/// Which generation of MCP a server speaks: the `initialize`-based revisions up to `2025-11-25`, or the stateless
/// revisions from `2026-07-28`.
public enum MCPProtocolEra: String, Sendable, Codable, Equatable {
    case legacy
    case modern

    static let firstModernVersion = "2026-07-28"

    /// The era of a protocol revision. Revisions are dates, so they order as strings.
    public init(version: String) {
        self = version >= Self.firstModernVersion ? .modern : .legacy
    }
}

/// The operator's `protocol` setting for a server.
public enum MCPProtocolPin: String, Sendable, Codable, Equatable {
    /// Detect the era.
    case auto
    /// Only the modern era, with no fallback.
    case modern
    /// Only the legacy era, with no fallback.
    case legacy
}

/// The protocol revisions this client speaks, newest first.
public enum MCPClientVersions {
    public static let modern: [String] = MCP.Version.stateless
    public static let legacy: [String] = MCP.Version.handshake
}

/// What a server says about itself. Untrusted text.
public struct MCPServerInfo: Sendable, Codable, Equatable {
    public var name: String
    public var version: String
    public var title: String?

    public init(name: String, version: String, title: String? = nil) {
        self.name = name
        self.version = version
        self.title = title
    }
}

/// How a connection's era was decided.
public enum MCPEraSource: String, Sendable, Codable, Equatable {
    /// The configuration pins it.
    case pin
    /// The remembered era the caller passed still holds.
    case remembered
    /// Detection found it.
    case probe
}

/// One step of era detection.
public struct MCPEraDetectionAttempt: Sendable, Codable, Equatable {
    public enum Outcome: Sendable, Codable, Equatable {
        /// The server answered with this revision.
        case answered(version: String)
        /// The server answered with a modern-only error code.
        case modernError(code: Int)
        /// The server rejected the request in terms that aren't modern. `code` is the JSON-RPC error code, when the
        /// rejection had one.
        case rejected(code: Int?)
        /// The server didn't answer in time, or the connection closed.
        case noAnswer
        /// The request failed for a reason that says nothing about the era.
        case failed(reason: String)
        /// The server process was started again (`request` is `restart`).
        case restarted
    }

    /// `initialize`, `server/discover` or `restart`.
    public var request: String
    /// The revision the request offered.
    public var offeredVersion: String?
    public var outcome: Outcome
    /// The HTTP status of the reply, over HTTP, when it wasn't a success.
    public var httpStatus: Int?
    public var elapsed: Duration

    public init(
        request: String,
        offeredVersion: String? = nil,
        outcome: Outcome,
        httpStatus: Int? = nil,
        elapsed: Duration = .zero
    ) {
        self.request = request
        self.offeredVersion = offeredVersion
        self.outcome = outcome
        self.httpStatus = httpStatus
        self.elapsed = elapsed
    }
}

/// What detection tried, in order.
public struct MCPEraDetectionTrace: Sendable, Codable, Equatable {
    public var source: MCPEraSource
    public var attempts: [MCPEraDetectionAttempt]
    public var elapsed: Duration
    /// The server answered the remembered era's handshake in terms that show the remembered era is wrong. Silence
    /// and connection errors don't set it. A caller that stores verdicts should drop the stored one.
    public var contradictsRemembered: Bool

    public init(
        source: MCPEraSource,
        attempts: [MCPEraDetectionAttempt] = [],
        elapsed: Duration = .zero,
        contradictsRemembered: Bool = false
    ) {
        self.source = source
        self.attempts = attempts
        self.elapsed = elapsed
        self.contradictsRemembered = contradictsRemembered
    }

    /// The HTTP status of the last attempt, when it failed with one.
    public var lastHTTPStatus: Int? { attempts.last?.httpStatus }
}

/// What is known about a connected server.
public struct MCPServerConnectionInfo: Sendable, Equatable {
    public var era: MCPProtocolEra
    /// The negotiated revision, such as `2025-11-25`.
    public var protocolVersion: String
    /// `nil` when a modern server doesn't identify itself, which the protocol allows.
    public var serverInfo: MCPServerInfo?
    /// The server's capabilities as it sent them, including ones this client doesn't know.
    public var capabilities: JSONValue
    /// Untrusted server text. The host decides whether it reaches a prompt.
    public var instructions: String?
    public var detection: MCPEraDetectionTrace

    public init(
        era: MCPProtocolEra,
        protocolVersion: String,
        serverInfo: MCPServerInfo?,
        capabilities: JSONValue,
        instructions: String?,
        detection: MCPEraDetectionTrace
    ) {
        self.era = era
        self.protocolVersion = protocolVersion
        self.serverInfo = serverInfo
        self.capabilities = capabilities
        self.instructions = instructions
        self.detection = detection
    }
}
