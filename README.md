# SwiftAgentKit

A Swift framework for building AI agents with support for Model Context Protocol (MCP) and Agent-to-Agent (A2A) communication.

## Overview

SwiftAgentKit provides a modular foundation for building AI agents that can:
- Connect to MCP-compliant model servers and tools
- Communicate with other A2A-compliant agents
- Register local function tools with EasyJSON arguments
- Make HTTP requests and handle streaming responses
- Execute shell commands and manage subprocesses
- Use structured logging for debugging and monitoring
- Integrate with popular AI providers (OpenAI, Anthropic, Gemini)
- Build composable tool-aware adapters with A2A and MCP capabilities
- Extend agents with [Agent Skills](https://agentskills.io/specification) for modular, on-demand instruction sets

The framework is designed with a simple, direct API - no unnecessary abstractions or configuration objects.

## Modules

| Module | Description | Documentation |
|--------|-------------|---------------|
| **SwiftAgentKit** | Core networking and utilities | [SwiftAgentKit.md](docs/SwiftAgentKit.md) · [**LLM state & observation**](docs/LLMStateAndObservation.md) (`StatefulLLM`, `QueuedLLM`, state types) |
| **SwiftAgentKitMCP** | Model Context Protocol support | [MCP.md](docs/MCP.md) |
| **SwiftAgentKitA2A** | Agent-to-Agent communication | [A2A.md](docs/A2A.md) |
| **SwiftAgentKitACP** | Agent Client Protocol support | [ACP.md](docs/ACP.md) |
| **SwiftAgentKitAdapters** | AI provider adapters and tool-aware architecture | [SwiftAgentKitAdapters.md](docs/SwiftAgentKitAdapters.md) |
| **SwiftAgentKitOrchestrator** | LLM orchestrator with MCP and A2A support | [SwiftAgentKitOrchestrator.md](docs/SwiftAgentKitOrchestrator.md) · [README](Sources/SwiftAgentKitOrchestrator/README.md) |
| **SwiftAgentKitSkills** | Agent Skills specification support | [SwiftAgentKitSkills.md](docs/SwiftAgentKitSkills.md) |

## Quick Start

### Installation

Add SwiftAgentKit to your project:

```swift
dependencies: [
    .package(url: "https://github.com/JamieScanlon/SwiftAgentKit.git", from: "0.1.3")
]
```

### Importing Modules

Add the products you want to use to your target dependencies:

```swift
.target(
    name: "YourTarget",
    dependencies: [
        .product(name: "SwiftAgentKit", package: "SwiftAgentKit"),
        .product(name: "SwiftAgentKitA2A", package: "SwiftAgentKit"),  // Optional
        .product(name: "SwiftAgentKitMCP", package: "SwiftAgentKit"),  // Optional
        .product(name: "SwiftAgentKitACP", package: "SwiftAgentKit"),  // Optional
        .product(name: "SwiftAgentKitAdapters", package: "SwiftAgentKit"),  // Optional
        .product(name: "SwiftAgentKitSkills", package: "SwiftAgentKit"),  // Optional
    ]
)
```

### Basic Usage

```swift
import SwiftAgentKit
import SwiftAgentKitMCP
import SwiftAgentKitA2A
import SwiftAgentKitAdapters

// Use the modules as needed
let apiManager = RestAPIManager()
let mcpManager = MCPManager()
let a2aManager = A2AManager()

// Create AI adapters with tool capabilities
let adapter = AdapterBuilder()
    .withLLM(OpenAIAdapter(apiKey: "your-key"))
    .build()

print("SwiftAgentKit initialized")
```

### Local Function Tools (EasyJSON)

```swift
import SwiftAgentKit

let localConfig = LocalFunctionToolsConfig(functions: [
    LocalFunctionDefinition(
        name: "get_weather",
        description: "Get weather by city",
        parameters: [
            .init(name: "city", description: "City name", type: "string", required: true)
        ]
    )
])

let provider = LocalFunctionToolProvider(config: localConfig) { toolName, arguments, toolCallId in
    guard case .object(let args) = arguments,
          case .string(let city) = args["city"] else {
        return ToolResult(success: false, content: "", toolCallId: toolCallId, error: "Missing city argument")
    }
    return ToolResult(success: true, content: "Weather in \(city): sunny", toolCallId: toolCallId)
}

let toolManager = ToolManager(providers: [provider])
```

## Examples

Run the examples to see SwiftAgentKit in action:

```bash
# Basic networking example
swift run BasicExample

# MCP client example
swift run MCPExample

# A2A client example
swift run A2AExample

# AI adapters example
swift run AdaptersExample

# Tool-aware adapters example
swift run ToolAwareExample

# LLM orchestrator example
swift run OrchestratorExample

# Raw function tools example
swift run RawFunctionToolsExample
```

## Documentation

**LLM wrappers & state (read this when integrating an app):**

- [**LLM state and observation**](docs/LLMStateAndObservation.md) — `StatefulLLM`, `QueuedLLM`, `LLMRuntimeState`, `LLMRequestState`, `AgenticLoopState`, and what to subscribe to.

**Module guides:**

- [SwiftAgentKit Module](docs/SwiftAgentKit.md) — Core networking, utilities, logging bootstrap
- [LLMProtocolAdapter](docs/LLMProtocolAdapter.md) — A2A adapter, `agenticLoopUpdates`, per-call FIFO notes
- [Agentic loop pattern](docs/AgenticLoopPattern.md) — Tool loop behavior inside `LLMProtocolAdapter`
- [SwiftAgentKitOrchestrator](docs/SwiftAgentKitOrchestrator.md) — Orchestrator, `agenticLoopUpdates`
- [MCP Module](docs/MCP.md) — Model Context Protocol
- [A2A Module](docs/A2A.md) — Agent-to-Agent
- [SwiftAgentKitAdapters Module](docs/SwiftAgentKitAdapters.md) — Provider adapters and tool-aware architecture
- [SwiftAgentKitSkills Module](docs/SwiftAgentKitSkills.md) — Agent Skills specification

## Logging

All modules use Swift Logging for structured logging, providing cross-platform logging capabilities for debugging and monitoring.

## Requirements

- macOS 15.0+ / iOS 18.0+ / visionOS 2.0+
- Swift 6.2.3+

### Known issue: Xcode MCP server (`xcrun mcpbridge`) before Xcode 27

Before Xcode 27, Xcode's MCP server (`xcrun mcpbridge`) only replies to JSON-RPC requests whose `id` is an integer. It ignores requests with string ids. SwiftAgentKit uses the official [MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk), which sends UUID strings as request ids. With those versions of Xcode, connecting to `mcpbridge` therefore hangs on `initialize` and never finishes.

Xcode 27 fixes this: `mcpbridge` answers string and integer ids alike. If you connect SwiftAgentKit to `mcpbridge`, use Xcode 27 or later, and check the active toolchain with `xcode-select -p`. Other MCP servers are not affected.

## License

MIT License - see [LICENSE](LICENSE) file for details.
