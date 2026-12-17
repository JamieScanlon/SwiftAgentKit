//
//  MCPToolProvider.swift
//  SwiftAgentKitAdapters
//
//  Created by Marvin Scanlon on 6/13/25.
//

import Foundation
import Logging
import MCP
import SwiftAgentKit
import SwiftAgentKitMCP
import EasyJSON

/// Direct MCP tool provider
public struct MCPToolProvider: ToolProvider {
    private let clients: [MCPClient]
    private let logger: Logger
    
    public var name: String { "MCP Tools" }
    
    public func availableTools() async -> [ToolDefinition] {
        var tools: [ToolDefinition] = []
        for client in clients {
            let clientTools = await client.tools
            tools.append(contentsOf: clientTools)
        }
        return tools
    }
    
    public init(clients: [MCPClient], logger: Logger? = nil) {
        self.clients = clients
        self.logger = logger ?? SwiftAgentKitLogging.logger(
            for: .adapters("MCPToolProvider"),
            metadata: SwiftAgentKitLogging.metadata(
                ("clientCount", .stringConvertible(clients.count))
            )
        )
    }
    
    public func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        for client in clients {
            let clientName = await client.name
            // Check if this client has the requested tool
            let clientTools = await client.tools
            guard clientTools.contains(where: { $0.name == toolCall.name }) else { continue }
            
            do {
                let outcome = try await client.callToolRaw(
                    name: toolCall.name,
                    arguments: JSONValue(.object(toolCall.argumentsToValue())),
                    timeout: await client.toolCallTimeout.map { .seconds($0) }
                )
                let result = outcome.toolResult(toolCallId: toolCall.id)
                var metadata: [String: JSON] = [:]
                if case .object(let fields) = result.metadata { metadata = fields }
                metadata["source"] = .string("mcp_tool")
                let fileResources = fileResources(in: outcome.content, toolName: toolCall.name)
                if !fileResources.isEmpty {
                    metadata["fileResources"] = .array(fileResources.map { .object($0) })
                }
                return ToolResult(
                    success: result.success,
                    parts: result.parts,
                    metadata: .object(metadata),
                    toolCallId: toolCall.id,
                    error: result.error
                )
            } catch MCPClient.MCPClientError.notConnected {
                logger.warning(
                    "Skipping disconnected MCP client",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("toolName", .string(toolCall.name)),
                        ("client", .string(clientName))
                    )
                )
                continue
            } catch {
                // The server may have run the tool, so the call isn't repeated on another client.
                logger.warning(
                    "MCP client tool execution failed",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("toolName", .string(toolCall.name)),
                        ("client", .string(clientName)),
                        ("error", .string(String(describing: error)))
                    )
                )
                return ToolResult(
                    success: false,
                    content: "",
                    toolCallId: toolCall.id,
                    error: "MCP tool failed: \(error.localizedDescription)"
                )
            }
        }
        
        return ToolResult(
            success: false,
            content: "",
            toolCallId: toolCall.id,
            error: "MCP tool not found or failed"
        )
    }

    /// The contents of the `file://` resources a result names.
    private func fileResources(in content: [MCPContentBlock], toolName: String) -> [[String: JSON]] {
        content.compactMap { block in
            let uri: String
            let mimeType: String?
            let name: String?
            switch block {
            case .resource(let resourceURI, let type, let text, _): (uri, mimeType, name) = (resourceURI, type, text)
            case .resourceLink(let linkURI, let linkName, _, let type, _, _): (uri, mimeType, name) = (linkURI, type, linkName)
            default: return nil
            }
            guard let url = URL(string: uri), url.scheme == "file" else { return nil }
            do {
                let data = try Data(contentsOf: url)
                logger.info(
                    "Read file resource from MCP tool",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("toolName", .string(toolName)),
                        ("uri", .string(uri)),
                        ("mimeType", .string(mimeType ?? "")),
                        ("size", .stringConvertible(data.count))
                    )
                )
                var resource: [String: JSON] = [
                    "uri": .string(uri),
                    "mimeType": .string(mimeType ?? ""),
                    "data": .string(data.base64EncodedString()),
                ]
                if let name { resource["name"] = .string(name) }
                return resource
            } catch {
                logger.warning(
                    "Failed to read file resource",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("toolName", .string(toolName)),
                        ("uri", .string(uri)),
                        ("error", .string(String(describing: error)))
                    )
                )
                return nil
            }
        }
    }

    public func effectClass(for definition: ToolDefinition) async -> ToolEffectClass {
        .mutating
    }

    public func executionParallelHint(for definition: ToolDefinition) async -> ToolExecutionParallelHint {
        .serialOnly
    }

    public func parallelSafety(for toolCall: ToolCall) async -> ToolParallelSafety {
        .mutating
    }

    public func rawSchema(for definition: ToolDefinition) async -> JSON? {
        for client in clients {
            if let schema = await client.rawInputSchema(for: definition.name) {
                return schema
            }
        }
        return nil
    }
}
