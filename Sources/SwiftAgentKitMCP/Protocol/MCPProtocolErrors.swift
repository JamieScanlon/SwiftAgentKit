import Foundation
import MCP
import SwiftAgentKit

/// The protocol errors that only modern (`2026-07-28`) servers send.
public enum MCPModernError: Error, Sendable, Equatable, LocalizedError {
    /// `-32020`: the HTTP headers don't match the request body.
    case headerMismatch(message: String?)
    /// `-32021`: the request needs client capabilities that weren't declared.
    case missingCapability(required: JSONValue?)
    /// `-32022`: the server doesn't speak the offered revision. `supported` is what it does speak.
    case unsupportedProtocolVersion(supported: [String])

    public static let codes: ClosedRange<Int> = -32022 ... -32020

    public var code: Int {
        switch self {
        case .headerMismatch: return -32020
        case .missingCapability: return -32021
        case .unsupportedProtocolVersion: return -32022
        }
    }

    public var errorDescription: String? {
        switch self {
        case .headerMismatch(let message):
            return "The MCP server says the request's headers don't match its body" + (message.map { ": \($0)" } ?? "")
        case .missingCapability(let required):
            return "The MCP server needs client capabilities that aren't declared"
                + (required.map { ": \($0.jsonString)" } ?? "")
        case .unsupportedProtocolVersion(let supported):
            return "The MCP server doesn't speak this protocol version; it supports "
                + (supported.isEmpty ? "no version it named" : supported.joined(separator: ", "))
        }
    }

    /// The modern error a JSON-RPC error is, or `nil`.
    init?(code: Int, message: String?, data: JSONValue?) {
        switch code {
        case -32020: self = .headerMismatch(message: message)
        case -32021: self = .missingCapability(required: data?["requiredCapabilities"])
        case -32022:
            self = .unsupportedProtocolVersion(supported: data?["supported"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        default: return nil
        }
    }

    init?(_ error: any Error) {
        guard let error = error as? MCPError else { return nil }
        switch error {
        case .headerMismatch(let detail):
            self = .headerMismatch(message: detail)
        case .missingRequiredClientCapabilities, .unsupportedProtocolVersion, .serverError:
            self.init(code: error.code.rawValue, message: error.errorDescription, data: error.data.map { JSONValue($0) })
        default:
            return nil
        }
    }
}

/// A `tools/call` that failed in a way the caller has to decide about. The client never sends the call again.
public enum MCPCallError: Error, Sendable, Equatable, LocalizedError {
    /// The connection was lost while the call was in flight. It may or may not have run.
    case outcomeUnknown(reason: String)
    /// The server answered 401 and the credentials have been refreshed. The call wasn't sent again.
    case authenticationRefreshed

    public var errorDescription: String? {
        switch self {
        case .outcomeUnknown(let reason):
            return "The connection was lost while the tool call was in flight, so it may or may not have run (\(reason))"
        case .authenticationRefreshed:
            return "The MCP server asked for new credentials. They were refreshed, and the tool call was not sent again"
        }
    }
}

/// Why a connection's era couldn't be settled.
public enum MCPEraDetectionError: Error, Sendable, Equatable, LocalizedError {
    /// The server doesn't accept the era the configuration pins.
    case pinnedEraRefused(pin: MCPProtocolPin, httpStatus: Int?, reason: String)
    /// No revision both sides speak.
    case noCommonVersion(server: [String], client: [String])
    /// The server rejected every handshake it was offered.
    case handshakeRefused(httpStatus: Int?, reason: String)

    public var errorDescription: String? {
        switch self {
        case .pinnedEraRefused(let pin, let status, let reason):
            return "The MCP server is pinned to the \(pin.rawValue) protocol but didn't accept it"
                + Self.detail(status, reason) + ". Set its protocol to \"auto\" or \"\(pin == .modern ? "legacy" : "modern")\""
        case .noCommonVersion(let server, let client):
            return "The MCP server supports \(server.isEmpty ? "no version it named" : server.joined(separator: ", ")); "
                + "this client supports \(client.joined(separator: ", "))"
        case .handshakeRefused(let status, let reason):
            return "The MCP server refused the protocol handshake" + Self.detail(status, reason)
        }
    }

    private static func detail(_ status: Int?, _ reason: String) -> String {
        " (" + (status.map { "HTTP \($0): " } ?? "") + reason + ")"
    }
}

/// A tool call came back with a result the plain content API can't represent, such as `input_required`. Use
/// ``MCPClient/callToolRaw(name:arguments:meta:inputResponses:requestState:timeout:)``, which returns it as it is.
public struct MCPUnsupportedResultTypeError: Error, Sendable, Equatable, LocalizedError {
    public let resultType: String
    public let toolName: String

    public init(resultType: String, toolName: String) {
        self.resultType = resultType
        self.toolName = toolName
    }

    public var errorDescription: String? {
        "MCP tool '\(toolName)' returned a '\(resultType)' result, which this call can't handle"
    }
}

/// The server didn't answer a request in time. The request was cancelled, and the connection is still open.
public struct MCPRequestTimeoutError: LocalizedError, Sendable, Equatable {
    public let method: String
    /// In seconds.
    public let timeout: TimeInterval

    public init(method: String, timeout: TimeInterval) {
        self.method = method
        self.timeout = timeout
    }

    public var errorDescription: String? { "The MCP server didn't answer \(method) within \(timeout) seconds" }
}

/// The server no longer knows the connection's session, usually because it restarted. It answered `404` to the
/// session's ID, as servers before the `2026-07-28` revision do.
///
/// The connection is closed, and the client is no longer connected: connect again to start a new session. The server
/// didn't run the request it answered with the `404`. A request that was still waiting for its answer may have run.
public struct MCPSessionExpiredError: LocalizedError, Sendable, Equatable {
    public init() {}

    public var errorDescription: String? {
        "The MCP server no longer knows the session, possibly because it restarted. Connect again to start a new one"
    }

    /// `error`, or the error it wraps, when it is this one.
    static func find(in error: any Error) -> MCPSessionExpiredError? {
        if let expired = error as? MCPSessionExpiredError { return expired }
        if case .transportError(let underlying)? = error as? MCPError { return find(in: underlying) }
        return nil
    }
}
