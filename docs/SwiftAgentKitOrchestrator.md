# SwiftAgentKitOrchestrator

`SwiftAgentKitOrchestrator` is an **`actor`** that wires an `LLMProtocol` implementation to optional **MCP** tools, **A2A** agents, **ACP** agents, and local **function** tools via `ToolManager`. It runs a recursive **agentic** loop: LLM response → tool execution → follow-up LLM calls until a final assistant message without pending tool calls.

> **See also**  
> [**LLM state and observation**](LLMStateAndObservation.md) — `StatefulLLM`, `QueuedLLM`, `LLMRuntimeState`, `LLMRequestState`, `AgenticLoopState`.

> ℹ️ **Logging**  
> Use [`SwiftAgentKitLogging`](SwiftAgentKit.md) (same as other modules). The orchestrator receives a scoped logger from `SwiftAgentKitLogging.logger(for: .orchestrator, …)` if you pass `logger: nil`.

## Module dependencies

- **SwiftAgentKit** — `LLMProtocol`, `Message`, `ToolDefinition`, state types  
- **SwiftAgentKitMCP** — `MCPManager` (optional)  
- **SwiftAgentKitA2A** — `A2AManager` (optional)  
- **SwiftAgentKitACP** — `ACPManager` (optional)  
- **SwiftAgentKitAdapters** — shared adapter/tool types  

## Configuration (`OrchestratorConfig`)

| Property | Purpose |
|----------|---------|
| `streamingEnabled` | Use `llm.stream` vs `llm.send` for each LLM step |
| `mcpEnabled` | Use `mcpManager` for tool dispatch when configured |
| `mcpToolDispatch` | `.orchestrator` (default): the orchestrator lists and runs the manager's tools. `.host`: your own `ToolProvider` does, and the manager is attached only for its connections |
| `a2aIntegration` | How A2A agents are registered and executed (see table below). Replaces deprecated `a2aEnabled`. |
| `acpEnabled` | Use `acpManager` for ACP agent tool calls |
| `mcpConnectionTimeout` | Seconds for MCP connections when the orchestrator creates its own `MCPManager` |
| `toolCallTimeout` | Maximum wall-clock time (**seconds**) for a single tool dispatch (MCP, A2A, or `ToolManager`). Default **300** (5 minutes). On expiry, the model receives a tool-role error via `ToolCallTimeoutError` (see **Tool dispatch** below). |
| `maxTokens`, `temperature`, `topP`, `additionalParameters` | Passed through to `LLMRequestConfig` for every LLM call |
| `maxAgenticStepsPerUpdate` | Optional cap on LLM invocations (including tool follow-ups) per `updateConversation`; exceed → `OrchestratorError.agenticStepLimitReached` and `AgenticLoopState.maxIterationsReached` |
| `toolInvocationPolicy` | Forwarded on each `LLMRequestConfig` (see ``ToolInvocationPolicy``, including `.specific(toolName:)` to force a single tool); map it in your `LLMProtocol` implementation. Adapters advertise honored modes via `ModelRequestFeatures.toolChoiceModes` and should clamp unsupported requests to the nearest supported mode (default `.automatic`) rather than dropping them silently. |
| `rejectAssistantTurnWithNoToolCallsWhenToolsAvailable` | When true and tools are non-empty, reject assistant turns with no tool calls **before any tool output exists in the working transcript**; append a correction message and retry (see `maxCorrectionRetries`) |
| `maxCorrectionRetries` | Maximum correction passes after a rejected prose turn; `0` means a rejected turn throws `OrchestratorError.assistantTurnCorrectionRetriesExhausted` |
| `correctionMessage` / `correctionRole` | Correction appended after rejection |

All feature flags default to `false` or `.disabled` unless you opt in.

### A2A integration modes (`A2AOrchestratorIntegration`)

| Mode | Catalog merge (`allAvailableTools`, `allRegisteredTools`) | Inline `agentCall` in orchestrator |
|------|-----------------------------------------------------------|-------------------------------------|
| `.disabled` | No | No |
| `.registrationOnly` | Yes | No — host adapter executes A2A tools |
| `.inlineExecution` | Yes | Yes (legacy behavior when `a2aEnabled` was `true`) |

Deprecated: `a2aEnabled: true` → `.inlineExecution`; `a2aEnabled: false` → `.disabled`.

**When parameters apply:** `OrchestratorConfig` is immutable on the orchestrator. Each inner LLM call builds a fresh `LLMRequestConfig` from that config. To change `additionalParameters` or metadata **without** recreating the orchestrator, use ``OrchestratorInvocationOptions`` on ``updateConversation(_:availableTools:options:)`` (merged shallowly into JSON objects; per-invocation keys win).

**Structured output vs tools (narrow):** For a single provider request, treat JSON / `response_format` “structured output” mode as **mutually exclusive** with native tool calling. Hosts should not send both in the same HTTP payload; use separate turns or disable tools for that request.

## Creating an orchestrator

```swift
import SwiftAgentKitOrchestrator
import SwiftAgentKit

let orchestrator = SwiftAgentKitOrchestrator(
    llm: myLLM,
    config: OrchestratorConfig(
        streamingEnabled: true,
        mcpEnabled: false,
        a2aIntegration: .disabled,
        maxTokens: 4096,
        temperature: 0.7
    ),
    toolManager: ToolManager(providers: [MyToolProvider()]) // optional
)
```

- If `mcpEnabled` is `true` and you pass `mcpManager: nil`, the orchestrator constructs an `MCPManager` (optionally with `mcpOAuthHandler` for remote OAuth).  
- If `a2aIntegration` is not `.disabled` and `a2aManager` is `nil`, it constructs an `A2AManager`.  
- **`toolManager`** is optional; use it for in-process function tools that are neither MCP nor A2A.

## Conversation API

### `updateConversation(_:availableTools:)` / `updateConversation(_:availableTools:options:)`

Processes the given message thread and:

1. Calls the LLM (streaming or sync per `config.streamingEnabled`).
2. Appends assistant messages to the internal history and publishes them on **`messageStream`**.
3. If the response includes tool calls, executes them (see **Tool dispatch** below), appends tool messages, then **recurses** with continuation queue priority so the in-flight turn can continue before unrelated work.
4. Repeats until the model returns a final answer without tool calls.

```swift
let tools = await orchestrator.allAvailableTools // MCP + A2A + ToolManager
try await orchestrator.updateConversation(
    [Message(id: UUID(), role: .user, content: "What time is it?")],
    availableTools: tools
)
```

You may pass a subset of definitions; the LLM only sees what you pass.

Pass ``OrchestratorInvocationOptions`` to override or merge `additionalParameters`, set per-call `systemPromptMetadata`, override `toolInvocationPolicy` / `maxAgenticStepsPerUpdate`, etc., without changing `OrchestratorConfig`.

### `endMessageStream()`

Finishes the async stream continuations for **`messageStream`**, **`partialContentStream`**, and **`partialFragmentsStream`**. Call when tearing down a session so consumers stop waiting.

## Output streams

| API | Content |
|-----|---------|
| **`messageStream`** | Complete `Message` values (user, assistant, tool) as the turn progresses |
| **`partialContentStream`** | Incremental **assistant-visible text** chunks only while **`streamingEnabled`** is `true` (legacy path; reasoning and tool-call deltas are excluded) |
| **`partialFragmentsStream`** | Discriminated streaming deltas (`PartialFragment`: text, reasoning, tool-call started / argument deltas / completed) while **`streamingEnabled`** is `true` |

**Classification:** The orchestrator derives each `PartialFragment` from each streaming `LLMResponse` chunk: if ``LLMResponse/streamingFragment`` is `nil`, the chunk is treated as ``PartialFragment/text(_:)`` using ``LLMResponse/content`` (backward compatible). If your provider exposes reasoning or streaming tool metadata, set ``LLMResponse/streamingFragment`` on incomplete chunks at the point you build those responses (typically in your `LLMProtocol` implementation).

Tool calls have three fragment shapes on this stream:
- ``PartialFragment/toolCallStarted(id:name:contentIndex:)`` — invocation announced (buffered / non-eager providers)
- ``PartialFragment/toolCall(id:name:argumentsFragment:)`` — partial argument JSON fragments (eager providers; merge per `id`)
- ``PartialFragment/toolCallCompleted(id:name:arguments:)`` — complete serialized arguments (JSON object string)

Buffered providers should emit started → completed with no intermediate argument deltas. Eager providers may emit started → N × delta → optional completed. Downstream servers can map cases directly to their wire format (for example text / reasoning / toolCall content deltas).

The partial streams are created together on first access to either; subscribe **before** calling `updateConversation` if you need to observe every event.

```swift
let stream = await orchestrator.messageStream
Task {
    for await message in stream {
        // assistant / tool messages
    }
}
try await orchestrator.updateConversation(messages, availableTools: tools)
```

## State observation (three layers)

| Layer | Type | Orchestrator API |
|-------|------|------------------|
| **LLM instance** | `LLMRuntimeState` | `llmCurrentState`, `llmStateUpdates` (forwarded from `llm`) |
| **Single LLM call** | `LLMRequestState` | Not forwarded; observe `StatefulLLM` / `QueuedLLM` if you wrap `llm` |
| **Agentic session** | `AgenticLoopState` | **`agenticLoopUpdates`** |

### Runtime state (`LLMRuntimeState`)

Same as the underlying LLM: idle vs generating, etc.

```swift
for await state in orchestrator.llmStateUpdates {
    print(state)
}
```

### Per-call request state (`LLMRequestState`)

The orchestrator holds `any LLMProtocol` and does not expose `requestStateUpdates` on the protocol. Wrap your provider with **`StatefulLLM`** and/or **`QueuedLLM`** and subscribe on **that** wrapper. **`queued`** appears only when using **`QueuedLLM`**.

For correlating FIFO wait with the agentic loop, see [Observing when the agentic loop is waiting on the FIFO queue](LLMProtocolAdapter.md#observing-when-the-agentic-loop-is-waiting-on-the-fifo-queue) in the adapter doc (same pattern applies to the orchestrator).

### Agentic loop state (`AgenticLoopState`)

**`agenticLoopUpdates`** is an `AsyncStream<(AgenticLoopID, AgenticLoopState)>` scoped to **one top-level** `updateConversation` invocation. The id is **`AgenticLoopID.orchestratorSession(UUID)`**; recursive tool continuations reuse the same id.

Typical states (order may include repeats):

- `started` — root entry  
- `llmCall(iteration:)` — about to run an LLM step (iteration increases each recurse)  
- `llmGenerationCompleted(LLMGenerationSummary)` — after each finished model generation (sync or streaming complete); includes tool names, token usage when available, and `innerStepIndex` matching `llmCall(iteration:)`  
- `waitingForToolExecution` / `executingTools` — tool batch  
- `betweenIterations` — about to call the LLM again with tool results  
- `completed` — final answer without further tool calls in this branch  
- `failed` — error surfaced from the `do`/`catch` around the turn  

Subscribe before `updateConversation`:

```swift
let agentic = await orchestrator.agenticLoopUpdates
Task {
    for await (id, state) in agentic {
        print(id, state)
    }
}
try await orchestrator.updateConversation(messages, availableTools: tools)
```

## Tool dispatch order

For each `ToolCall`, the orchestrator aggregates responses from (in order):

1. **MCP** — if `mcpManager != nil`, `mcpEnabled` and `mcpToolDispatch == .orchestrator`. The result keeps every part, and a tool's own error becomes `success: false`. `MCPManager.setResultProjection(_:)` changes how it is built  
2. **A2A** — if prior steps did not handle the call, `a2aManager != nil`, and `a2aIntegration == .inlineExecution`  
3. **`ToolManager`** — if still unresolved and `toolManager` is set  

Each step is wrapped with **`withToolCallTimeout`** (`SwiftAgentKit`) inside **`MCPManager.callTool`** and **`A2AManager.agentCall`** (orchestrator passes **`OrchestratorConfig.toolCallTimeout`** as the fallback). The effective limit is:

- **MCP** — per-server `toolCallTimeout` / `timeout` on each **`mcpServers`** or **`remoteServers`** entry, else root MCP JSON, else **`config.toolCallTimeout`**. MCP `tools/call` also uses a **hard disconnect on timeout** inside ``MCPClient/callTool`` so wedged stdio/JSON-RPC waiters resume; see [MCP — Tool-call timeouts and disconnect](MCP.md#tool-call-timeouts-and-disconnect).
- **A2A** — per-server `toolCallTimeout` / `timeout` on each **`a2aServers`** entry, else root A2A JSON, else **`config.toolCallTimeout`**.
- **`ToolManager`** — always **`config.toolCallTimeout`**.

Values from JSON must be **positive** (seconds); zero or negative values are ignored and the next fallback is used. If the step **throws** (including timeout), the orchestrator appends a **tool-role** `LLMResponse` with an error string (timeouts use `ToolCallTimeoutError.message`) and does not try later backends for that failed step’s error path—so the agentic loop can continue. Other failures from MCP/A2A are surfaced the same way (not only logged).

For **`invokeTool` / `invokeTools`**, timeout failures map to `ToolResult(success: false, error: ToolCallTimeoutError.message)` with `metadata.errorClass == "timeout"` and `metadata.timeoutSeconds`. MCP connection/transport failures map to `errorClass: "mcp_error"`, a connection lost during the call to `"outcome_unknown"`, and a call that only got new credentials to `"authentication_refreshed"`. Neither of the last two was sent again.

Outer ``withToolCallTimeout`` cancellation is **cooperative**; for MCP stdio, client disconnect-on-timeout is required to unblock hung JSON-RPC waiters. Treat a timed-out MCP client as unhealthy until reconnect.

## Related documentation

- [LLM state and observation](LLMStateAndObservation.md) — canonical guide to wrappers and state streams
- [SwiftAgentKit](SwiftAgentKit.md) — core types and `LLMProtocol`
- [LLMProtocolAdapter](LLMProtocolAdapter.md) — A2A adapter; same three-layer state model and FIFO discussion
- [MCP](MCP.md), [A2A](A2A.md) — transport details  
- Example: `Examples/OrchestratorExample/`  
