import Foundation
import MCP
import SwiftAgentKit

/// Something a server asks the client for: a question for a person, the workspace roots, or a model sample.
///
/// A legacy server sends it as a request while a call is running; it goes to the ``MCPInputRequestHandler``. A
/// modern server returns it in an `input_required` result, in ``MCPCallToolOutcome/inputRequests``.
public enum MCPInputRequest: Sendable, Equatable {
    /// `url` is set for URL mode, a link for the person to open. `requestedSchema` is set for form mode.
    case elicitation(message: String, requestedSchema: JSONValue?, url: String?)
    case roots
    /// `params` is the `sampling/createMessage` request as the server sent it, without `_meta`.
    case sampling(params: JSONValue)
    case unknown(method: String)

    /// The kinds a handler can be installed for.
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        /// A question with a form.
        case formElicitation
        /// A question with a link to open.
        case urlElicitation
        case roots
        case sampling
    }

    init(method: String, params: MCP.Value?) {
        let fields = params?.objectValue ?? [:]
        switch method {
        case CreateElicitation.name:
            self = .elicitation(
                message: fields["message"]?.stringValue ?? "",
                requestedSchema: fields["requestedSchema"].map { JSONValue($0) },
                url: fields["url"]?.stringValue)
        case ListRoots.name:
            self = .roots
        case CreateSamplingMessage.name:
            self = .sampling(params: .object(fields.filter { $0.key != "_meta" }.mapValues { JSONValue($0) }))
        default:
            self = .unknown(method: method)
        }
    }

    static func requests(in fields: [String: MCP.Value]) -> [String: MCPInputRequest]? {
        fields["inputRequests"]?.objectValue?.mapValues { request in
            MCPInputRequest(
                method: request.objectValue?["method"]?.stringValue ?? "unknown",
                params: request.objectValue?["params"])
        }
    }
}

public struct MCPRoot: Sendable, Equatable, Codable {
    /// A `file://` URI.
    public var uri: String
    public var name: String?

    public init(uri: String, name: String? = nil) {
        self.uri = uri
        self.name = name
    }
}

/// The answer to an ``MCPInputRequest``.
public enum MCPInputResponse: Sendable, Equatable {
    /// A person answered. `content` holds the form's values, and is `nil` for URL mode.
    case elicitationAccepted(content: JSONValue?)
    case elicitationDeclined
    case elicitationCancelled
    case roots([MCPRoot])
    /// A `sampling/createMessage` result.
    case sampling(JSONValue)
    /// The host doesn't answer this request.
    case refused(reason: String)

    /// The answer as one value of `inputResponses` in
    /// ``MCPClient/callToolRaw(name:arguments:meta:inputResponses:requestState:timeout:)``. `nil` for a refusal,
    /// which the protocol has no way to send there.
    public var wireValue: JSONValue? {
        switch self {
        case .elicitationAccepted(let content):
            var fields: [String: JSONValue] = ["action": "accept"]
            if let content { fields["content"] = content }
            return .object(fields)
        case .elicitationDeclined:
            return ["action": "decline"]
        case .elicitationCancelled:
            return ["action": "cancel"]
        case .roots(let roots):
            return ["roots": .array(roots.map { root in
                var fields: [String: JSONValue] = ["uri": .string(root.uri)]
                if let name = root.name { fields["name"] = .string(name) }
                return .object(fields)
            })]
        case .sampling(let result):
            return result
        case .refused:
            return nil
        }
    }
}

/// Answers the requests a legacy server sends while a call runs.
///
/// The client declares only the capabilities for the kinds of the server's era, and answers "method not found" to
/// everything else. The closure may take as long as the call does; its task is cancelled when the call is.
public struct MCPInputRequestHandler: Sendable {
    /// What a legacy server may ask for. Its requests go to ``respond``.
    public var legacyKinds: Set<MCPInputRequest.Kind>
    /// What a modern server may ask for. Its requests come back in ``MCPCallToolOutcome/inputRequests``.
    public var modernKinds: Set<MCPInputRequest.Kind>
    public var respond: @Sendable (MCPInputRequest) async throws -> MCPInputResponse

    /// The same kinds for both eras.
    public init(
        kinds: Set<MCPInputRequest.Kind>,
        respond: @escaping @Sendable (MCPInputRequest) async throws -> MCPInputResponse
    ) {
        self.init(legacyKinds: kinds, modernKinds: kinds, respond: respond)
    }

    /// Different kinds by era, for a host that doesn't know the server's era before it connects. For example, a host
    /// that can't keep a legacy call open while a person answers declares elicitation for the modern era only.
    public init(
        legacyKinds: Set<MCPInputRequest.Kind>,
        modernKinds: Set<MCPInputRequest.Kind>,
        respond: @escaping @Sendable (MCPInputRequest) async throws -> MCPInputResponse
    ) {
        self.legacyKinds = legacyKinds
        self.modernKinds = modernKinds
        self.respond = respond
    }

    public func kinds(for era: MCPProtocolEra) -> Set<MCPInputRequest.Kind> {
        era == .legacy ? legacyKinds : modernKinds
    }

    static func capabilities(for kinds: Set<MCPInputRequest.Kind>) -> Client.Capabilities {
        var capabilities = Client.Capabilities()
        if kinds.contains(.formElicitation) || kinds.contains(.urlElicitation) {
            capabilities.elicitation = .init(
                form: kinds.contains(.formElicitation) ? .init() : nil,
                url: kinds.contains(.urlElicitation) ? .init() : nil)
        }
        if kinds.contains(.roots) { capabilities.roots = .init() }
        if kinds.contains(.sampling) { capabilities.sampling = .init() }
        return capabilities
    }
}
