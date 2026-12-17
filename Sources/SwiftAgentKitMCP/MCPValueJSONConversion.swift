import EasyJSON
import MCP
import SwiftAgentKit

extension JSONValue {
    /// The MCP SDK's value with nothing lost.
    public init(_ value: MCP.Value) {
        switch value {
        case .null: self = .null
        case .bool(let value): self = .bool(value)
        case .int(let value): self = .int(value)
        case .double(let value): self = .double(value)
        case .string(let value): self = .string(value)
        case .array(let values): self = .array(values.map { JSONValue($0) })
        case .object(let fields): self = .object(fields.mapValues { JSONValue($0) })
        }
    }

    public var mcpValue: MCP.Value {
        switch self {
        case .null: return .null
        case .bool(let value): return .bool(value)
        case .int(let value): return .int(value)
        case .double(let value): return .double(value)
        case .string(let value): return .string(value)
        case .array(let values): return .array(values.map(\.mcpValue))
        case .object(let fields): return .object(fields.mapValues(\.mcpValue))
        }
    }
}

/// Converts MCP `Value` payloads to EasyJSON `JSON` for schema preservation and tool handlers.
///
/// `JSON` has no null. A null object member or array element is left out, so it never reads as an empty string; use
/// ``SwiftAgentKit/JSONValue`` to keep it.
public enum MCPValueJSONConversion {
    /// `nil` for a top-level null.
    public static func convert(_ value: MCP.Value) -> JSON? {
        JSONValue(value).easyJSON
    }

    /// An object's members, without the null ones.
    public static func convert(_ fields: [String: MCP.Value]) -> [String: JSON] {
        fields.compactMapValues { convert($0) }
    }
}
