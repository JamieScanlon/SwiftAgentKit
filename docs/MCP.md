# MCP Module: Model Context Protocol

The MCP module provides support for the [Model Context Protocol (MCP)](https://modelcontextprotocol.org), enabling your agent to connect to and interact with MCP-compliant model servers, tools, and resources.

> ℹ️ **Logging tip**  
> Bootstrap logging once (for example in `main`) so every MCP component shares the same handler and level:
> ```swift
> import Logging
> import SwiftAgentKit
> 
> SwiftAgentKitLogging.bootstrap(
>     logger: Logger(label: "com.example.mcp"),
>     level: .info
> )
> ```
> The snippets below continue to use `print` for CLI output, but internal diagnostics (server boot, transport events, tool calls) now flow through `SwiftAgentKitLogging`.

## Shared JSON-RPC infrastructure

JSON-RPC envelopes, message validation, log-line filtering, and stdio transport primitives live in the core **SwiftAgentKit** module (`JSONRPCMessageFilter`, `JSONRPCMessageValidator`, `PipeStdioTransport`, etc.). The MCP module composes these with the external MCP SDK — it does not duplicate JSON-RPC wire types.

The legacy name `MessageFilter` remains available in SwiftAgentKitMCP as a deprecated typealias for `JSONRPCMessageFilter`.

## Architecture Overview

The MCP module follows a **separation of concerns** architecture:

- **MCPServerManager**: Handles server process bootup and management
- **MCPClient**: Manages communication with MCP servers (transport-agnostic)
- **ClientTransport**: Provides transport layer abstraction (stdio pipes)
- **MCPManager**: High-level manager that orchestrates multiple clients (backward compatible)

## Key Types

- **MCPServerManager**: Boots and manages MCP server processes, returns communication pipes and a ``Process`` handle for each server
- **MCPClient**: Manages the connection to an MCP server, tool invocation, and resource access
- **ClientTransport**: Implements the Transport protocol for stdio-based communication
- **MCPManager**: Manages multiple MCP clients and tool calls (uses new architecture internally). Supports ``reconnectClient(named:)`` after a hard `tools/call` timeout disconnect.
- **MCPConfig**: Configuration for MCP servers and environments

### Local subprocess lifecycle

- **`MCPManager.shutdown()`** disconnects clients and terminates subprocesses that were started from configuration. Call it from normal app teardown (for example `NSApplication.willTerminate` or a CLI `defer`). If you boot servers only via ``MCPServerManager``, retain each returned ``Process`` and call ``Shell/terminateProcess(_:gracePeriod:)`` when finished.
- **`MCPManager.reconnectClient(named:)`** disconnects a named client, terminates its local subprocess when config-booted, boots or connects it again from the last ``initialize(configFileURL:)``, re-runs `tools/list`, and rebuilds tool JSON. It works for every configured server, also one that never connected or whose last reconnect failed, so you can call it again until it succeeds. ``MCPManager/connectionFailures`` has the reason of a failure. Reconnects of one server at the same time share one attempt. It does **not** retry a hung tool call. It returns `false` after ``initialize(clients:)`` (no stored configuration), when the name is unknown, or when the reconnect fails.
- **`useShell`**: Set `useShell: true` on ``MCPConfig/ServerBootCall`` only when you need shell features in `command`/`args`. The default (`false`) launches through `/usr/bin/env` on Apple platforms so the top-level child is easier to terminate.
- **Abrupt exit**: If the host process is killed with `SIGKILL` or crashes, Swift teardown does not run; subprocess cleanup requires cooperative shutdown or OS-specific mechanisms outside this library.

### Tool-call timeouts and disconnect

Cancellation from ``withToolCallTimeout`` is **cooperative**. For stdio MCP, **disconnect on timeout** is required to unblock hung JSON-RPC waiters. ``MCPClient.callTool`` races `tools/call` against a wall-clock timeout and calls SDK `Client.disconnect()` when the timer wins (same pattern as connect / `tools/list`), then throws ``ToolCallTimeoutError``. Hosts should treat a timed-out client as unhealthy until ``MCPManager.reconnectClient(named:)`` (or a fresh connect).

After disconnect, the client's cached tool list is retained. ``MCPClient.callTool`` checks **ownership before connectedness**: it returns `nil` for tool names this client does not advertise (so dispatch can continue), and throws ``MCPClientError/notConnected`` only for tools it still lists. ``MCPManager.toolCall`` skips a disconnected client for non-owned names and only surfaces ``MCPClientError/notConnected`` when an advertising client is down and no other client handled the call — so built-ins (`bash`, `think`, …) remain reachable via the orchestrator's fallthrough to `toolManager`.

``MCPManager.toolCall`` returns text and images only. ``MCPManager.callTool(_:orchestratorDefaultTimeout:)`` returns the complete result, with the tool's own error as a failure; ``MCPManager.setResultProjection(_:)`` replaces how it is built.

## Protocol eras

MCP has two incompatible wire forms. A **legacy** server opens with `initialize` (revisions up to `2025-11-25`). A **modern** one (`2026-07-28`) has no session: every request carries its version and capabilities. ``MCPClient`` speaks both and finds out which one a server speaks.

- **HTTP:** the first request is modern. A `400` whose body isn't a modern error means legacy, and so does a `200` with any other JSON-RPC error. `401` and `403` start authorization. Every other status is a connection error and says nothing about the era.
- **stdio:** `initialize` goes first. If the server rejects it, `server/discover` confirms the modern era on the same process. A server that exits or stays silent instead is started once more. That needs ``MCPClient/connect(protocolPin:rememberedEra:launch:)``, which ``MCPManager`` uses.

Set `"protocol": "auto"`, `"modern"` or `"legacy"` on an entry in `mcpServers` or `remoteServers`. `auto` is the default. A pin never falls back. A legacy HTTP server that answers the first modern request with `404` or `405` needs `"protocol": "legacy"`.

``MCPClient/connectionInfo`` has the era, the version, the server's capabilities and instructions, and what detection tried. To save the probe next time, store `connectionInfo.era` and pass it back as `rememberedEra`, or through the `rememberedEra` closure of ``MCPManager``. `detection.contradictsRemembered` says the stored era was wrong. After a failure, read ``MCPClient/detectionTrace`` or ``MCPManager/connectionFailures``, which have the HTTP status.

## Raw tool calls

``MCPClient/callToolRaw(name:arguments:meta:inputResponses:requestState:timeout:)`` returns everything the server answered: each content block (unknown ones too), structured content with its nulls, `isError`, `resultType` and input requests. ``MCPManager/callToolRaw(name:arguments:meta:inputResponses:requestState:timeout:)`` sends the call to the client that owns the tool.

```swift
let outcome = try await manager.callToolRaw(name: "book", arguments: ["day": "monday"])
if outcome.resultType == MCPCallToolOutcome.inputRequired {
    // Ask the user, then call again. This can happen later and in another process.
    let final = try await manager.callToolRaw(
        name: "book", arguments: ["day": "monday"],
        inputResponses: answers, requestState: outcome.requestState)
}
```

A `tools/call` is sent **once**. What the caller has to decide about is thrown as ``MCPCallError``:

| Error | Meaning |
|---|---|
| `outcomeUnknown(reason:)` | The connection was lost. The tool may or may not have run. |
| `authenticationRefreshed` | The server answered `401`. The credentials are new; the call was not sent again. |

Requests that only read are repeated after a `5xx`, a network error or a `401`. Cancelling a call's task cancels that call and keeps the connection. A timeout closes it.

A server before the `2026-07-28` revision that restarts forgets its sessions and answers `404` to them. The client then closes the connection: the request fails with ``MCPSessionExpiredError``, and the client is no longer connected. The server didn't run that request. Connect again, or call ``MCPManager/reconnectClient(named:)``, to start a new session.

## Input requests, list changes and logs

Install these before connecting. With ``MCPManager``, use its `configureClient` closure, which also runs before a reconnect.

```swift
await client.setInputRequestHandler(MCPInputRequestHandler(kinds: [.formElicitation]) { request in
    guard case .elicitation(let message, let schema, _) = request else { return .refused(reason: "unsupported") }
    return .elicitationAccepted(content: try await askUser(message, schema))
})
await client.onListChanged([.tools]) { _ in try? await client.refreshTools() }
try await client.setServerLogging(level: .warning) { message in print(message.data) }
```

- The handler answers **legacy** servers, which ask during a call. Only its kinds are declared. `MCPInputRequestHandler(legacyKinds:modernKinds:respond:)` declares different kinds by era, which helps when you don't know the era before connecting. Without a handler the client declares none and answers "method not found". Modern servers ask through `input_required` results instead.
- The handler is cancelled with its call. MCP doesn't say which call a request belongs to, so with several in flight it is cancelled when the last of them ends.
- `listTools`, `listResources`, `listResourceTemplates` and `listPrompts` return one page with its `ttlMs` and `cacheScope`. Each takes a `timeout`, which is the client's `connectionTimeout` by default. When it runs out they throw ``MCPRequestTimeoutError`` and the connection stays open.
- `onSubscriptionReopen(_:)` reports each time the client has to ask a modern server again for a subscription that ended or was refused, with the count for this connection. A rising count is the sign of an unstable server.

## New Architecture: Step-by-Step Usage

### Step 1: Create MCP Configuration

```swift
import SwiftAgentKitMCP

// Create server configuration programmatically
let serverBootCall = MCPConfig.ServerBootCall(
    name: "example-server",
    command: "/usr/local/bin/example-mcp-server",
    arguments: ["--port", "4242"],
    environment: .object([
        "API_KEY": .string("your-api-key"),
        "MODEL": .string("gpt-4")
    ]),
    useShell: false
)

var config = MCPConfig()
config.serverBootCalls = [serverBootCall]
config.globalEnvironment = .object([
    "LOG_LEVEL": .string("info"),
    "ENVIRONMENT": .string("development")
])
```

### Step 2: Boot Servers with MCPServerManager

```swift
// Use MCPServerManager to boot servers
let serverManager = MCPServerManager()
let serverPipes = try await serverManager.bootServers(config: config)

// serverPipes is [String: (inPipe: Pipe, outPipe: Pipe, process: Process)]
for (serverName, pipes) in serverPipes {
    print("Server \(serverName) is ready for connection")
    // Hold `pipes.process` until disconnect, then call `Shell.terminateProcess(pipes.process)` or use `MCPManager.shutdown()`.
}
```

### Step 3: Create and Connect MCPClient Instances

```swift
var clients: [MCPClient] = []

for (serverName, pipes) in serverPipes {
    // Create client with name and version
    let client = MCPClient(name: serverName, version: "1.0.0")
    
    // Connect using the new transport-based approach
    try await client.connect(inPipe: pipes.inPipe, outPipe: pipes.outPipe)
    
    clients.append(client)
}
```

### Step 4: Use Connected Clients

```swift
for client in clients {
    // Check client state
    let state = await client.state
    print("Client \(await client.name) state: \(state)")
    
    // Call tools (tools will be populated on first call)
    if let result = try await client.callTool("example_tool", arguments: ["input": "Hello"]) {
        print("Tool call successful with \(result.count) content items")
    }
}
```

## Direct MCPClient Usage with Custom Transport

```swift
// Create a custom transport (e.g., for testing or custom protocols)
let customTransport = MyCustomTransport()

// Create and connect client
let client = MCPClient(name: "custom-client", version: "1.0.0")
try await client.connect(transport: customTransport)

// Use the connected client
let state = await client.state
print("Client connected: \(state == .connected)")
```

## Backward Compatibility: Using MCPManager

The `MCPManager` continues to work with the new architecture internally:

```swift
// Load MCP config from a JSON file
let configURL = URL(fileURLWithPath: "./mcp-config.json")
let mcpManager = MCPManager()

Task {
    try await mcpManager.initialize(configFileURL: configURL)
    
    // Create a tool call
    let toolCall = ToolCall(
        name: "example_tool",
        arguments: ["input": "Hello from MCPManager"],
        instructions: "Process this input",
        id: UUID().uuidString
    )
    
    // Execute the tool call
    if let messages = try await mcpManager.toolCall(toolCall) {
        print("Tool call successful with \(messages.count) messages")
    }
}
```

## Error Handling

### MCPClient Errors

```swift
let client = MCPClient(name: "test-client", version: "1.0.0")

do {
    // This will throw MCPClientError.notConnected
    let _ = try await client.callTool("test_tool")
} catch MCPClient.MCPClientError.notConnected {
    print("Client is not connected")
} catch {
    print("Other error: \(error)")
}
```

### MCPServerManager Errors

```swift
let serverManager = MCPServerManager()

do {
    let invalidBootCall = MCPConfig.ServerBootCall(
        name: "non-existent",
        command: "/path/to/nonexistent/server",
        arguments: [],
        environment: .object([:])
    )
    
    let _ = try await serverManager.bootServer(bootCall: invalidBootCall)
} catch MCPServerManager.MCPServerManagerError.serverStartupFailed {
    print("Server failed to start")
} catch {
    print("Other error: \(error)")
}
```

## Configuration File Format

The MCP module uses a JSON configuration file to define MCP servers and environments:

```json
{
  "serverBootCalls": [
    {
      "name": "example-server",
      "command": "/usr/local/bin/example-mcp-server",
      "arguments": ["--port", "4242"],
      "environment": {
        "API_KEY": "your-api-key",
        "MODEL": "gpt-4",
        "LOG_LEVEL": "info"
      }
    },
    {
      "name": "another-server",
      "command": "/path/to/another/server",
      "arguments": ["--config", "/path/to/config.json"],
      "environment": {
        "DATABASE_URL": "postgresql://localhost:5432/mcp",
        "CACHE_ENABLED": "true"
      }
    }
  ],
  "globalEnvironment": {
    "LOG_LEVEL": "info",
    "ENVIRONMENT": "development",
    "TIMEOUT": "30"
  }
}
```

## Configuration Fields

- **serverBootCalls**: Array of server configurations
  - **name**: Unique identifier for the server
  - **command**: Path to the MCP server executable
  - **arguments**: Array of command-line arguments for the server
  - **environment**: Environment variables specific to this server
- **globalEnvironment**: Environment variables shared across all servers
- **toolCallTimeout** / **timeout** (optional): At the **root**, sets the default MCP tool-call limit (seconds) for servers that do not specify their own. On each **`mcpServers`** and **`remoteServers`** entry, you can set **`toolCallTimeout`** or **`timeout`** for a **per-server** override (seconds). Precedence for each MCP client is: per-server value → root MCP JSON → `OrchestratorConfig.toolCallTimeout`. **`toolCallTimeout`** wins over **`timeout`** when both appear on the same object.

## Architecture Benefits

### Separation of Concerns
- **MCPServerManager**: Focuses solely on server process management
- **MCPClient**: Focuses solely on MCP protocol communication
- **ClientTransport**: Provides transport layer abstraction
- **MCPManager**: Provides high-level orchestration

### Transport Agnostic
- `MCPClient` can work with any transport that implements the `Transport` protocol
- Easy to test with mock transports
- Support for different communication protocols (stdio, TCP, etc.)

### Improved Testability
- Each component can be tested independently
- Mock transports enable unit testing without real servers
- Clear interfaces make mocking straightforward

### Better Error Handling
- Specific error types for different failure modes
- Clear separation between server startup errors and communication errors
- Proper error propagation through the stack

## Remote MCP Server Authentication

### Automatic OAuth Discovery

When connecting to remote MCP servers that require OAuth authentication, SwiftAgentKit automatically handles OAuth discovery and dynamic client registration according to the MCP specification.

#### How It Works

1. **Initial Connection Attempt**: When no authentication is configured, the client first attempts to connect without authentication
2. **OAuth Challenge Detection**: If the server responds with `401 Unauthorized` and includes a `WWW-Authenticate` header with `resource_metadata`, the client detects this as an OAuth discovery opportunity
3. **Automatic Discovery**: The client automatically creates an `OAuthDiscoveryAuthProvider` and attempts OAuth discovery using the resource metadata
4. **Dynamic Client Registration**: If needed, the client performs dynamic client registration with the authorization server
5. **Retry Connection**: The client retries the connection with the discovered OAuth credentials

#### Example Response Triggering OAuth Discovery

```http
HTTP/1.1 401 Unauthorized
Content-Type: application/json; charset=utf-8
WWW-Authenticate: Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource"

{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Missing or invalid OAuth authorization"}}
```

#### Configuration

No special configuration is required. Simply omit the `authType` and `authConfig` fields:

```swift
let config = MCPConfig.RemoteServerConfig(
    name: "oauth-server",
    url: "https://mcp.example.com/api"
    // No authType or authConfig - OAuth discovery will be attempted automatically
)

try await client.connectToRemoteServer(config: config)
```

#### Manual OAuth Configuration

You can also manually configure OAuth if you already have credentials:

```swift
let config = MCPConfig.RemoteServerConfig(
    name: "oauth-server",
    url: "https://mcp.example.com/api",
    authType: "OAuth",
    authConfig: .object([
        "resourceServerURL": .string("https://mcp.example.com"),
        "clientId": .string("your-client-id"),
        "redirectURI": .string("your-app://oauth-callback"),
        "useOAuthDiscovery": .boolean(true)
    ])
)
```

## Logging

The MCP module uses Swift Logging for structured logging across all operations, providing cross-platform logging capabilities for debugging and monitoring. 
