import Foundation
import MCP
import SwiftAgentKit

extension Array where Element == Tool.Content {

    /// Typed tool-result parts for these `tools/call` contents, in order.
    ///
    /// Text becomes a text part. An image, or an embedded resource with an `image/*` type, becomes an image part with
    /// its `width` and `height` from `_meta` when present. Everything else becomes a text part: the text of a text
    /// resource, or a one-line note that names what can't be shown. No block is dropped.
    public var toolResultParts: [ToolResultContentPart] {
        map { content in
            let encoded = (try? MCP.Value(encoding: content)) ?? .null
            let meta = encoded.objectValue?["_meta"]?.objectValue
            let resourceMeta = encoded.objectValue?["resource"]?.objectValue?["_meta"]?.objectValue
            return MCPContentBlock(encoded).toolResultPart(size: MCPImageSize(meta, fallback: resourceMeta))
        }
    }
}

extension MCPContentBlock {
    func toolResultPart(size: MCPImageSize?) -> ToolResultContentPart {
        func image(_ data: Data, _ mimeType: String) -> ToolResultContentPart {
            .image(ToolResultImage(data: data, mediaType: mimeType, width: size?.width, height: size?.height))
        }
        switch self {
        case .text(let text):
            return .text(text)
        case .image(let data, let mimeType):
            guard let bytes = Self.bytes(data), let mimeType else {
                return .text("[Image the server sent could not be read\(Self.detail(mimeType))]")
            }
            return image(bytes, mimeType)
        case .audio(let data, let mimeType):
            return .text("[Audio not shown\(Self.detail(mimeType, Self.bytes(data)?.count))]")
        case .resourceLink(let uri, let name, let title, let mimeType, let size, let description):
            let label = title ?? name
            return .text(
                "Resource link: " + (label.map { "\($0) " } ?? "") + "<\(uri)>\(Self.detail(mimeType, size))"
                    + (description.map { ": \($0)" } ?? ""))
        case .resource(let uri, let mimeType, let text, let blob):
            if let text { return .text(text) }
            if let mimeType, mimeType.lowercased().hasPrefix("image/"), let bytes = Self.bytes(blob) {
                return image(bytes, mimeType)
            }
            return .text("[Resource <\(uri)> not shown\(Self.detail(mimeType, Self.bytes(blob)?.count))]")
        case .unknown(let type):
            return .text("[Content of type '\(type)' not shown]")
        }
    }

    private static func bytes(_ base64: String?) -> Data? {
        base64.flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func detail(_ mimeType: String?, _ byteCount: Int? = nil) -> String {
        let parts = [mimeType, byteCount.map { "\($0) bytes" }].compactMap { $0 }
        return parts.isEmpty ? "" : " (\(parts.joined(separator: ", ")))"
    }
}

extension MCPCallToolOutcome {
    /// The outcome as a ``ToolResult``: every block as a part, `isError` as a failure, and the structured content in
    /// `metadata["structuredContent"]`. A host that projects results its own way passes a projection to
    /// ``MCPManager`` instead.
    public func toolResult(toolCallId: String? = nil) -> ToolResult {
        guard isComplete else {
            return ToolResult(
                success: false, content: "", toolCallId: toolCallId,
                error: "The tool returned a '\(resultType ?? "")' result, which this host can't handle")
        }
        var parts = content.enumerated().map { $1.toolResultPart(size: imageSizes[$0]) }
        // The spec asks servers to repeat structured content as text; some send only the structured form.
        if parts.isEmpty, let structuredContent { parts = [.text(structuredContent.jsonString)] }
        let text = parts.compactMap { part -> String? in
            if case .text(let text) = part { return text }
            return nil
        }.joined(separator: "\n")
        let failed = isError == true
        return ToolResult(
            success: !failed,
            parts: parts,
            metadata: structuredContent?.easyJSON.map { .object(["structuredContent": $0]) } ?? .object([:]),
            toolCallId: toolCallId,
            error: failed ? (text.isEmpty ? "The tool reported an error without a message" : text) : nil)
    }
}
