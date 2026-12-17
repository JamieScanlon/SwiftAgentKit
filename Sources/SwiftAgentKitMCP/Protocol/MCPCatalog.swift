import Foundation
import MCP
import SwiftAgentKit

/// Who may reuse a cached list or read result.
public enum MCPCacheScope: String, Sendable, Codable, Equatable {
    /// Anyone; the wire calls it `public`.
    case shared
    /// Only the authorization context it was fetched with.
    case `private`

    init?(_ scope: CacheScope?) {
        switch scope?.rawValue {
        case "public": self = .shared
        case "private": self = .private
        default: return nil
        }
    }
}

/// One page of a list, with the server's freshness hints.
public struct MCPListPage<Item: Sendable>: Sendable {
    public var items: [Item]
    /// Pass it to the same call for the next page. `nil` on the last one.
    public var nextCursor: String?
    /// How long the page stays fresh. `nil` when the server didn't say.
    public var ttlMs: Int?
    public var cacheScope: MCPCacheScope?

    public init(items: [Item], nextCursor: String? = nil, ttlMs: Int? = nil, cacheScope: MCPCacheScope? = nil) {
        self.items = items
        self.nextCursor = nextCursor
        self.ttlMs = ttlMs
        self.cacheScope = cacheScope
    }
}

extension MCPListPage: Equatable where Item: Equatable {}

/// A tool as its server describes it, with the raw schemas. `$ref`s are not resolved and never fetched.
public struct MCPToolDescriptor: Sendable, Codable, Equatable {
    public var name: String
    public var title: String?
    public var description: String?
    public var inputSchema: JSONValue
    public var outputSchema: JSONValue?
    /// Hints, not guarantees.
    public var annotations: ToolAnnotations?

    public init(
        name: String,
        title: String? = nil,
        description: String? = nil,
        inputSchema: JSONValue = ["type": "object"],
        outputSchema: JSONValue? = nil,
        annotations: ToolAnnotations? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.annotations = annotations
    }

    public init(_ tool: Tool) {
        let hints = tool.annotations
        self.init(
            name: tool.name,
            title: tool.title ?? hints.title,
            description: tool.description,
            inputSchema: JSONValue(tool.inputSchema),
            outputSchema: tool.outputSchema.map { JSONValue($0) },
            annotations: hints.isEmpty ? nil : ToolAnnotations(
                readOnlyHint: hints.readOnlyHint,
                destructiveHint: hints.destructiveHint,
                idempotentHint: hints.idempotentHint,
                openWorldHint: hints.openWorldHint))
    }
}

public struct MCPResourceDescriptor: Sendable, Codable, Equatable {
    public var uri: String
    public var name: String
    public var title: String?
    public var description: String?
    public var mimeType: String?
    public var size: Int?

    public init(
        uri: String, name: String, title: String? = nil, description: String? = nil, mimeType: String? = nil,
        size: Int? = nil
    ) {
        self.uri = uri
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
        self.size = size
    }

    init(_ resource: Resource) {
        self.init(
            uri: resource.uri, name: resource.name, title: resource.title, description: resource.description,
            mimeType: resource.mimeType, size: resource.size)
    }
}

public struct MCPResourceTemplateDescriptor: Sendable, Codable, Equatable {
    public var uriTemplate: String
    public var name: String
    public var title: String?
    public var description: String?
    public var mimeType: String?

    public init(
        uriTemplate: String, name: String, title: String? = nil, description: String? = nil, mimeType: String? = nil
    ) {
        self.uriTemplate = uriTemplate
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
    }

    init(_ template: Resource.Template) {
        self.init(
            uriTemplate: template.uriTemplate, name: template.name, title: template.title,
            description: template.description, mimeType: template.mimeType)
    }
}

public struct MCPPromptDescriptor: Sendable, Codable, Equatable {
    public struct Argument: Sendable, Codable, Equatable {
        public var name: String
        public var title: String?
        public var description: String?
        public var required: Bool?

        public init(name: String, title: String? = nil, description: String? = nil, required: Bool? = nil) {
            self.name = name
            self.title = title
            self.description = description
            self.required = required
        }
    }

    public var name: String
    public var title: String?
    public var description: String?
    public var arguments: [Argument]

    public init(name: String, title: String? = nil, description: String? = nil, arguments: [Argument] = []) {
        self.name = name
        self.title = title
        self.description = description
        self.arguments = arguments
    }

    init(_ prompt: Prompt) {
        self.init(
            name: prompt.name, title: prompt.title, description: prompt.description,
            arguments: (prompt.arguments ?? []).map {
                Argument(name: $0.name, title: $0.title, description: $0.description, required: $0.isRequired)
            })
    }
}

/// One part of a resource's contents: text, or base64 `blob`.
public struct MCPResourceContents: Sendable, Codable, Equatable {
    public var uri: String
    public var mimeType: String?
    public var text: String?
    public var blob: String?

    public init(uri: String, mimeType: String? = nil, text: String? = nil, blob: String? = nil) {
        self.uri = uri
        self.mimeType = mimeType
        self.text = text
        self.blob = blob
    }
}

/// A `resources/read` result, with the server's freshness hints.
public struct MCPReadResourceOutcome: Sendable, Equatable {
    public var contents: [MCPResourceContents]
    public var ttlMs: Int?
    public var cacheScope: MCPCacheScope?
    /// As in ``MCPCallToolOutcome/resultType``: a modern server can ask for input before it reads.
    public var resultType: String?
    public var inputRequests: [String: MCPInputRequest]?
    public var requestState: String?

    public init(
        contents: [MCPResourceContents], ttlMs: Int? = nil, cacheScope: MCPCacheScope? = nil,
        resultType: String? = nil, inputRequests: [String: MCPInputRequest]? = nil, requestState: String? = nil
    ) {
        self.contents = contents
        self.ttlMs = ttlMs
        self.cacheScope = cacheScope
        self.resultType = resultType
        self.inputRequests = inputRequests
        self.requestState = requestState
    }

    init(rawResult: MCP.Value, requestedURI: String) throws {
        guard let fields = rawResult.objectValue else {
            throw MCPError.internalError("The resources/read result is not a JSON object")
        }
        self.init(
            contents: (fields["contents"]?.arrayValue ?? []).map { part in
                let part = part.objectValue ?? [:]
                return MCPResourceContents(
                    uri: part["uri"]?.stringValue ?? requestedURI, mimeType: part["mimeType"]?.stringValue,
                    text: part["text"]?.stringValue, blob: part["blob"]?.stringValue)
            },
            ttlMs: fields["ttlMs"]?.wholeNumber.flatMap { $0 >= 0 ? $0 : nil },
            cacheScope: MCPCacheScope(fields["cacheScope"]?.stringValue.flatMap(CacheScope.init(rawValue:))),
            resultType: fields["resultType"]?.stringValue,
            inputRequests: MCPInputRequest.requests(in: fields),
            requestState: fields["requestState"]?.stringValue)
    }
}

/// Which of a server's lists changed.
public enum MCPListKind: String, Sendable, Hashable, CaseIterable {
    case tools
    case resources
    case prompts
}

/// One log message from a server. Untrusted.
public struct MCPServerLogMessage: Sendable, Equatable {
    public var level: LogLevel
    public var logger: String?
    public var data: JSONValue

    public typealias LogLevel = MCPServerLogLevel

    public init(level: LogLevel, logger: String? = nil, data: JSONValue) {
        self.level = level
        self.logger = logger
        self.data = data
    }
}

public enum MCPServerLogLevel: String, Sendable, Codable, CaseIterable, Comparable {
    case debug, info, notice, warning, error, critical, alert, emergency

    public static func < (lhs: Self, rhs: Self) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

extension Duration {
    var wholeMilliseconds: Int {
        let (seconds, attoseconds) = components
        let (product, overflow) = Int(clamping: seconds).multipliedReportingOverflow(by: 1000)
        return overflow ? .max : product + Int(attoseconds / 1_000_000_000_000_000)
    }

    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
