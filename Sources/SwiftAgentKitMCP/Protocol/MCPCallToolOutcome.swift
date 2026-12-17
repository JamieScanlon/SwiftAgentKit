import Foundation
import MCP
import SwiftAgentKit

/// One content block of a result, as the server sent it.
///
/// Decoding is total: an unknown type, or an image or audio block missing a field, is still a block.
public enum MCPContentBlock: Sendable, Equatable {
    case text(String)
    /// `data` is the base64 text the server sent, not checked. `nil` when the server left it out.
    case image(data: String?, mimeType: String?)
    case audio(data: String?, mimeType: String?)
    case resourceLink(uri: String, name: String?, title: String?, mimeType: String?, size: Int?, description: String?)
    case resource(uri: String, mimeType: String?, text: String?, blob: String?)
    /// A type the client doesn't know, or a block too malformed to read. Its payload isn't kept: it can be megabytes
    /// of base64.
    case unknown(type: String)

    /// The block's `type` on the wire.
    public var typeName: String {
        switch self {
        case .text: return "text"
        case .image: return "image"
        case .audio: return "audio"
        case .resourceLink: return "resource_link"
        case .resource: return "resource"
        case .unknown(let type): return type
        }
    }

    init(_ value: MCP.Value) {
        let fields = value.objectValue ?? [:]
        let type = fields["type"]?.stringValue ?? "unknown"
        func string(_ key: String) -> String? { fields[key]?.stringValue }
        switch type {
        case "text":
            guard let text = string("text") else { break }
            self = .text(text)
            return
        case "image":
            self = .image(data: string("data"), mimeType: string("mimeType"))
            return
        case "audio":
            self = .audio(data: string("data"), mimeType: string("mimeType"))
            return
        case "resource_link":
            guard let uri = string("uri") else { break }
            self = .resourceLink(
                uri: uri, name: string("name"), title: string("title"), mimeType: string("mimeType"),
                size: fields["size"]?.wholeNumber, description: string("description"))
            return
        case "resource":
            guard let resource = fields["resource"]?.objectValue, let uri = resource["uri"]?.stringValue else { break }
            self = .resource(
                uri: uri, mimeType: resource["mimeType"]?.stringValue, text: resource["text"]?.stringValue,
                blob: resource["blob"]?.stringValue)
            return
        default:
            break
        }
        self = .unknown(type: type)
    }
}

/// A tool call's result with nothing lost. `_meta` is stripped.
public struct MCPCallToolOutcome: Sendable, Equatable {
    public static let inputRequired = "input_required"

    /// What kind of result this is, as the server named it, whether or not the client knows the kind. `nil` (an
    /// older server) means complete.
    public var resultType: String?
    public var content: [MCPContentBlock]
    /// Any JSON value, including null, arrays and scalars. `nil` when the server sent none.
    public var structuredContent: JSONValue?
    public var isError: Bool?
    /// What the server needs before it can finish, when ``resultType`` is `input_required`.
    public var inputRequests: [String: MCPInputRequest]?
    /// Opaque server state. Send it back unchanged with the answers.
    public var requestState: String?
    /// Pixel sizes servers give in an image block's `_meta`, by block index.
    var imageSizes: [Int: MCPImageSize] = [:]

    public init(
        resultType: String? = nil,
        content: [MCPContentBlock] = [],
        structuredContent: JSONValue? = nil,
        isError: Bool? = nil,
        inputRequests: [String: MCPInputRequest]? = nil,
        requestState: String? = nil
    ) {
        self.resultType = resultType
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
        self.inputRequests = inputRequests
        self.requestState = requestState
    }

    /// Whether this is the call's final result.
    public var isComplete: Bool { resultType == nil || resultType == "complete" }

    init(rawResult: MCP.Value) throws {
        guard let fields = rawResult.objectValue else {
            throw MCPError.internalError("The tools/call result is not a JSON object")
        }
        let blocks = fields["content"]?.arrayValue ?? []
        self.init(
            resultType: fields["resultType"]?.stringValue,
            content: blocks.map(MCPContentBlock.init),
            structuredContent: fields["structuredContent"].map { JSONValue($0) },
            isError: fields["isError"]?.boolValue,
            inputRequests: MCPInputRequest.requests(in: fields),
            requestState: fields["requestState"]?.stringValue
        )
        for (index, block) in blocks.enumerated() {
            let resourceMeta = block.objectValue?["resource"]?.objectValue?["_meta"]?.objectValue
            let size = MCPImageSize(block.objectValue?["_meta"]?.objectValue, fallback: resourceMeta)
            if let size { imageSizes[index] = size }
        }
    }
}

struct MCPImageSize: Sendable, Equatable {
    var width: Int?
    var height: Int?

    init?(_ meta: [String: MCP.Value]?, fallback: [String: MCP.Value]? = nil) {
        func dimension(_ key: String) -> Int? {
            guard let value = meta?[key] ?? fallback?[key] else { return nil }
            return value.wholeNumber ?? value.stringValue.flatMap(Int.init)
        }
        width = dimension("width")
        height = dimension("height")
        if width == nil, height == nil { return nil }
    }
}

extension MCP.Value {
    /// The value as an integer, also when the server wrote it as `12.0`.
    var wholeNumber: Int? { intValue ?? doubleValue.flatMap { Int(exactly: $0) } }
}

/// `tools/call` with the result left as JSON. The SDK's own result type can't hold a block it can't decode.
enum RawCallTool: MCP.Method {
    static let name = CallTool.name
    typealias Parameters = CallTool.Parameters
    typealias Result = MCP.Value
}

/// `resources/read` with the result left as JSON.
enum RawReadResource: MCP.Method {
    static let name = ReadResource.name
    typealias Parameters = ReadResource.Parameters
    typealias Result = MCP.Value
}

extension Array where Element == Tool.Content {
    /// The SDK's blocks for a raw result's `content`. A block the SDK can't decode becomes `.unknown`.
    init(rawResult: MCP.Value) {
        self = (rawResult.objectValue?["content"]?.arrayValue ?? []).map { block in
            if let decoded = try? block.decode(as: Tool.Content.self) { return decoded }
            return .unknown(type: block.objectValue?["type"]?.stringValue ?? "unknown", block)
        }
    }
}

extension MCP.Value {
    func decode<T: Decodable>(as type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}
