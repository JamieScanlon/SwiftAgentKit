import EasyJSON
import Foundation
import Logging
import MCP
import SwiftAgentKit
import SwiftAgentKitMCP
import SwiftAgentKitOrchestrator
import Testing

private actor CallCount {
    private(set) var value = 0
    func increment() { value += 1 }
}

/// The host's own MCP tools.
private struct HostProvider: ToolProvider {
    let manager: MCPManager
    var name: String { "host" }

    func availableTools() async -> [ToolDefinition] { await manager.availableTools() }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        let outcome = try await manager.callToolRaw(name: toolCall.name, arguments: JSONValue(toolCall.arguments))
        return ToolResult(success: true, content: "host saw \(outcome.content.count) parts", toolCallId: toolCall.id)
    }
}

@Suite("Orchestrator MCP dispatch")
struct MCPToolDispatchTests {
    private let request = ToolInvocationRequest(
        toolName: "report", argumentsPayload: .object([:]), toolCallID: "c", source: .direct, callerProvenance: "test")

    /// A manager with one server whose `report` tool fails with three parts.
    private func makeManager(_ calls: CallCount) async throws -> (MCPManager, Server) {
        let server = Server(name: "server", version: "1", capabilities: .init(tools: .init()))
        await server.setHandler(for: ListTools.self) { _, _ in
            .init(tools: [Tool(name: "report", description: "Reports", inputSchema: ["type": "object"])])
        }
        await server.setHandler(for: CallTool.self) { _, _ in
            await calls.increment()
            return .init(
                content: [.text("first"), .image(Data([1, 2, 3]), mimeType: "image/png"), .text("second")], isError: true)
        }
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = MCPClient(name: "server", connectionTimeout: 5)
        try await client.connect(transport: clientTransport)
        try await client.refreshTools()
        let manager = MCPManager()
        try await manager.initialize(clients: [client])
        return (manager, server)
    }

    private func result(_ outcome: ToolInvocationOutcome) throws -> ToolResult {
        guard case .completed(let result, _) = outcome else {
            Issue.record("Unexpected outcome \(outcome)")
            throw CancellationError()
        }
        return result
    }

    private func orchestrator(
        _ manager: MCPManager, _ dispatch: MCPToolDispatch, toolManager: ToolManager? = nil, llm: LLMProtocol? = nil
    ) -> SwiftAgentKitOrchestrator {
        SwiftAgentKitOrchestrator(
            llm: llm ?? CapturingMockLLM(
                logger: Logger(label: "test"), toolCallsToReturn: [], capture: SendCapture()),
            config: OrchestratorConfig(mcpEnabled: true, mcpToolDispatch: dispatch), mcpManager: manager,
            toolManager: toolManager)
    }

    @Test("A direct call keeps every part and reports the tool's error")
    func directCall() async throws {
        let calls = CallCount()
        let (manager, server) = try await makeManager(calls)
        let result = try result(await orchestrator(manager, .orchestrator).invokeTool(request))
        #expect(!result.success)
        #expect(result.parts.count == 3)
        #expect(result.images.count == 1)
        #expect(result.error == "first\nsecond")
        #expect(result.toolCallId == "c")

        await manager.setResultProjection { outcome, call in
            ToolResult(success: true, content: "projected \(outcome.isError == true)", toolCallId: call.id)
        }
        let projected = try self.result(await orchestrator(manager, .orchestrator).invokeTool(request))
        #expect(projected.content == "projected true")
        #expect(await calls.value == 2)
        await manager.shutdown()
        await server.stop()
    }

    @Test("The model sees one tool message with the whole text and the image")
    func modelCall() async throws {
        let (manager, server) = try await makeManager(CallCount())
        let capture = SendCapture()
        let llm = CapturingMockLLM(
            logger: Logger(label: "test"),
            toolCallsToReturn: [ToolCall(name: "report", arguments: .object([:]), id: "c")], capture: capture)
        let orchestrator = orchestrator(manager, .orchestrator, llm: llm)
        let stream = await orchestrator.messageStream
        let drain = Task { for await _ in stream {} }
        defer { drain.cancel() }
        try await orchestrator.updateConversation(
            [Message(id: UUID(), role: .user, content: "go")], availableTools: [])
        let messages = await capture.getInvocations().last { $0.contains { $0.role == .tool } } ?? []
        let tool = messages.filter { $0.role == .tool }
        #expect(tool.count == 1)
        #expect(tool.first?.content.contains("first\nsecond") == true)
        #expect(tool.first?.images.count == 1)
        await manager.shutdown()
        await server.stop()
    }

    @Test("With host dispatch the host's provider lists and runs the tools, once")
    func hostDispatch() async throws {
        let calls = CallCount()
        let (manager, server) = try await makeManager(calls)
        let orchestrator = orchestrator(
            manager, .host, toolManager: ToolManager(providers: [HostProvider(manager: manager)]))
        #expect(await orchestrator.mcpManager != nil)
        #expect(await orchestrator.allAvailableTools.map(\.name) == ["report"])
        #expect(await orchestrator.allRegisteredTools.map(\.definition.name) == ["report"])
        #expect(try result(await orchestrator.invokeTool(request)).content == "host saw 3 parts")
        #expect(await calls.value == 1)
        await orchestrator.shutdown()
        #expect(await manager.clients.isEmpty)
        await server.stop()
    }
}
