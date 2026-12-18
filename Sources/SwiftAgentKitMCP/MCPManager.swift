//
//  MCPManager.swift
//  SwiftAgentKit
//
//  Created by Marvin Scanlon on 4/12/25.
//

import Foundation
import Logging
import MCP
import SwiftAgentKit
import EasyJSON
import Synchronization

/// Manages tool calling via MCP
/// Loads a configuration of available MCP servers
/// Creates a MCPClient for every available server
/// Dispatches tool calls to clients
///
/// Remote servers that require OAuth sign in through an ``MCPOAuthHandler``: the one passed to ``init``, or a default
/// one, which opens the browser and waits up to five minutes. To connect and reconnect with stored sign-ins only, pass
/// `MCPOAuthHandler(allowsNewSignIn: false)`: a server that needs a new sign-in then fails with
/// ``OAuthManualFlowRequired`` and is added to the failed list.
public actor MCPManager {
    private let logger: Logger
    private let connectionTimeout: TimeInterval
    private let oauthHandler: MCPOAuthHandler?
    private let configureClient: ClientConfiguration?
    private let rememberedEra: RememberedEra?
    private var resultProjection: ResultProjection?

    /// Sets up a client the manager created, before it connects. This is where a host installs its input request
    /// handler, server logging and list-changed callback, so they are in place for the handshake and after a reconnect.
    public typealias ClientConfiguration = @Sendable (MCPClient) async -> Void
    /// The era an earlier connection to the named server found, from the host's own store. Read the new one from
    /// ``MCPClient/connectionInfo`` after connecting.
    public typealias RememberedEra = @Sendable (_ serverName: String) async -> MCPProtocolEra?
    /// Turns a tool's raw result into the result everything else sees.
    public typealias ResultProjection = @Sendable (MCPCallToolOutcome, ToolCall) async throws -> ToolResult

    /// Why a configured server isn't connected.
    public struct ConnectionFailure: Sendable {
        public let error: any Error
        /// What was tried to settle the protocol era.
        public let detection: MCPEraDetectionTrace?
        /// The HTTP status the handshake failed with, over HTTP.
        public var httpStatus: Int? { detection?.lastHTTPStatus }
    }

    /// Configured servers that failed to connect, by name. A successful reconnect removes the entry.
    public private(set) var connectionFailures: [String: ConnectionFailure] = [:]

    /// - Parameters:
    ///   - connectionTimeout: Timeout for MCP connections.
    ///   - logger: Optional logger; a default is created if nil.
    ///   - oauthHandler: How remote servers that require OAuth sign in: callback, token exchange and storage. When
    ///     nil, ``initialize(configFileURL:)`` and ``reconnectClient(named:)`` use a default ``MCPOAuthHandler``,
    ///     which opens the browser to sign in. Pass `MCPOAuthHandler(allowsNewSignIn: false)` to never start a new
    ///     sign-in.
    ///   - configureClient: See ``ClientConfiguration``.
    ///   - rememberedEra: See ``RememberedEra``.
    public init(
        connectionTimeout: TimeInterval = 30.0,
        logger: Logger? = nil,
        oauthHandler: MCPOAuthHandler? = nil,
        configureClient: ClientConfiguration? = nil,
        rememberedEra: RememberedEra? = nil
    ) {
        self.connectionTimeout = connectionTimeout
        self.oauthHandler = oauthHandler
        self.configureClient = configureClient
        self.rememberedEra = rememberedEra
        let resolvedLogger = logger ?? SwiftAgentKitLogging.logger(
            for: .mcp("MCPManager"),
            metadata: SwiftAgentKitLogging.metadata(
                ("connectionTimeout", .stringConvertible(connectionTimeout))
            )
        )
        self.logger = resolvedLogger
    }

    /// Convenience initializer without an OAuth handler (same as passing `oauthHandler: nil`).
    public init(connectionTimeout: TimeInterval = 30.0, logger: Logger? = nil) {
        self.init(connectionTimeout: connectionTimeout, logger: logger, oauthHandler: nil)
    }
    
    public enum State: Sendable {
        case notReady
        case initialized
    }
    
    public var state: State = .notReady
    public var toolCallsJsonString: String? {
        if let data = try? JSONSerialization.data(withJSONObject: toolCallsJson) {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }
    public var toolCallsJson: [[String: Any]] = []
    public private(set) var ingestionDiagnostics: [ToolIngestionDiagnostic] = []
    public private(set) var clients: [MCPClient] = []

    /// Local stdio server boot descriptors from the last config-file initialization.
    public private(set) var serverBootCalls: [MCPConfig.ServerBootCall] = []

    /// Remote server configs from the last config-file initialization (used by ``reconnectClient(named:)``).
    public private(set) var remoteServers: [MCPConfig.RemoteServerConfig] = []

    /// Global environment from the last config-file initialization (re-applied on local reconnect).
    private var globalEnvironment: JSON = .object([:])

    /// When the manager was initialized from a config file that set ``MCPConfig/toolCallTimeout``, that value is stored here. Otherwise `nil` (call sites fall back to the orchestrator’s default tool-call timeout).
    public private(set) var toolCallTimeout: TimeInterval? = nil

    /// What a failed reconnect leaves for the next one: the client's place among ``clients``, and the server's era.
    private var lostClients: [String: (index: Int, era: MCPProtocolEra?)] = [:]
    /// Reconnects under way, by server. A second request for the same server waits for the first one's result.
    private var reconnects: [String: Task<Bool, Never>] = [:]

    /// Subprocess handles for locally booted stdio MCP servers (used by ``shutdown()``).
    #if os(macOS) || os(Linux) || os(Windows)
    private var localServerProcesses: [String: Process] = [:]
    #endif
    
    /// Initialize the MCPManager with a config file URL
    public func initialize(configFileURL: URL) async throws {
        do {
            try await loadMCPConfiguration(configFileURL: configFileURL)
        } catch {
            logger.error(
                "Failed to initialize MCPManager",
                metadata: SwiftAgentKitLogging.metadata(("error", .string(String(describing: error))))
            )
        }
    }
    
    /// Initialize the MCPManager with an array of `MCPClient` objects (no local subprocess handles; ``shutdown()`` will not terminate external processes).
    ///
    /// ``reconnectClient(named:)`` requires config-backed initialization and returns `false` after this path.
    public func initialize(clients: [MCPClient]) async throws {
        toolCallTimeout = nil
        self.clients = clients
        lostClients = [:]
        serverBootCalls = []
        remoteServers = []
        connectionFailures = [:]
        globalEnvironment = .object([:])
        #if os(macOS) || os(Linux) || os(Windows)
        localServerProcesses = [:]
        #endif
        await buildToolsJson()
        state = .initialized
    }

    /// Returns local stdio MCP server boot descriptors from config-file initialization.
    public func localServerBootCalls() -> [MCPConfig.ServerBootCall] {
        serverBootCalls
    }

    /// Disconnects MCP clients and terminates locally spawned MCP server subprocesses. Call this from app shutdown (e.g. `NSApplication.willTerminate`); it does not run when the process is killed with `SIGKILL`.
    public func shutdown() async {
        // First, so that no reconnect starts a server while the others stop.
        state = .notReady
        let localServers = Set(serverBootCalls.map(\.name))
        serverBootCalls = []
        remoteServers = []
        let reconnects = reconnects
        for reconnect in reconnects.values { reconnect.cancel() }
        // A local one may have started a process, which has to be gone when this returns.
        for (name, reconnect) in reconnects where localServers.contains(name) { _ = await reconnect.value }

        #if os(macOS) || os(Linux) || os(Windows)
        let processes = localServerProcesses
        localServerProcesses.removeAll()
        #endif
        for client in clients {
            await client.shutdown()
        }
        clients.removeAll()
        #if os(macOS) || os(Linux) || os(Windows)
        for (_, process) in processes {
            Shell.terminateProcess(process)
        }
        #endif
        toolCallsJson = []
        toolCallTimeout = nil
        lostClients = [:]
        connectionFailures = [:]
        globalEnvironment = .object([:])
    }
    
    /// Dispatches a tool call to the first MCP client that handles it. Each client uses its own resolved timeout (per-server config, then root MCP config, then `orchestratorDefaultTimeout`).
    ///
    /// On timeout ``MCPClient/callTool(_:arguments:timeoutSeconds:)`` disconnects the client, so hung JSON-RPC
    /// waiters resume.
    ///
    /// The responses don't say whether the tool reported an error. Use
    /// ``callTool(_:orchestratorDefaultTimeout:)`` for the complete result.
    public func toolCall(_ toolCall: ToolCall, orchestratorDefaultTimeout: TimeInterval = 300) async throws -> [LLMResponse]? {
        try await firstResult(of: toolCall, orchestratorDefaultTimeout: orchestratorDefaultTimeout) { client, seconds in
            try await client.callTool(
                toolCall.name, arguments: toolCall.argumentsToValue(), timeoutSeconds: seconds)
        }.map { Self.llmResponses(from: $0, toolCallId: toolCall.id) }
    }

    /// Dispatches a tool call like ``toolCall(_:orchestratorDefaultTimeout:)`` and returns the complete result: every
    /// content part in order, and a failure when the tool reported an error.
    ///
    /// The result goes through the projection set with ``setResultProjection(_:)``, or
    /// ``MCPCallToolOutcome/toolResult(toolCallId:)`` without one.
    /// - Returns: `nil` when no client has the tool.
    public func callTool(_ toolCall: ToolCall, orchestratorDefaultTimeout: TimeInterval = 300) async throws -> ToolResult? {
        let outcome = try await firstResult(of: toolCall, orchestratorDefaultTimeout: orchestratorDefaultTimeout) {
            client, seconds -> MCPCallToolOutcome? in
            guard await client.tools.contains(where: { $0.name == toolCall.name }) else { return nil }
            return try await client.callToolRaw(
                name: toolCall.name, arguments: JSONValue(.object(toolCall.argumentsToValue())),
                timeout: .seconds(seconds))
        }
        guard let outcome else { return nil }
        if let resultProjection { return try await resultProjection(outcome, toolCall) }
        return outcome.toolResult(toolCallId: toolCall.id)
    }

    /// Replaces how ``callTool(_:orchestratorDefaultTimeout:)``, and so the orchestrator, turns raw results into tool
    /// results. `nil` restores the default.
    public func setResultProjection(_ projection: ResultProjection?) {
        resultProjection = projection
    }

    /// The client whose server has the tool: a connected one when there is a choice.
    public func client(owningTool name: String) async -> MCPClient? {
        var disconnected: MCPClient?
        for client in clients where await client.tools.contains(where: { $0.name == name }) {
            if await client.state == .connected { return client }
            disconnected = disconnected ?? client
        }
        return disconnected
    }

    /// ``MCPClient/callToolRaw(name:arguments:meta:inputResponses:requestState:timeout:)`` on the client that owns the
    /// tool. Without a `timeout` the server's own limit applies, then the configuration's.
    public func callToolRaw(
        name: String,
        arguments: JSONValue,
        meta: JSONValue? = nil,
        inputResponses: [String: JSONValue]? = nil,
        requestState: String? = nil,
        timeout: Duration? = nil
    ) async throws -> MCPCallToolOutcome {
        guard let client = await client(owningTool: name) else { throw MCPManagerError.toolNotFound(name) }
        let limit = Self.resolvedToolCallTimeout(
            client: client.toolCallTimeout, configDefault: toolCallTimeout, orchestrator: 300)
        return try await client.callToolRaw(
            name: name, arguments: arguments, meta: meta, inputResponses: inputResponses, requestState: requestState,
            timeout: timeout ?? .seconds(limit))
    }

    /// The result of the first client that has the tool. A disconnected client doesn't keep another from answering.
    private func firstResult<T: Sendable>(
        of toolCall: ToolCall, orchestratorDefaultTimeout: TimeInterval,
        _ call: (MCPClient, TimeInterval) async throws -> T?
    ) async throws -> T? {
        var sawNotConnected = false
        for client in clients {
            let seconds = Self.resolvedToolCallTimeout(
                client: client.toolCallTimeout,
                configDefault: toolCallTimeout,
                orchestrator: orchestratorDefaultTimeout
            )
            do {
                if let result = try await call(client, seconds) { return result }
            } catch MCPClient.MCPClientError.notConnected {
                // Only thrown for tools this client still advertises. Try the other clients; rethrow below if none
                // handle it.
                sawNotConnected = true
                logger.warning(
                    "Skipping disconnected MCP client",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("client", .string(client.name)),
                        ("tool", .string(toolCall.name))
                    )
                )
            }
        }
        if sawNotConnected {
            throw MCPClient.MCPClientError.notConnected
        }
        return nil
    }

    /// One response per text part (as before images were supported). Image parts ride on the
    /// first response as ``Message/Image`` values with a media type, in result order; when the
    /// tool returned no text, a single empty-content response carries them.
    static func llmResponses(from contents: [Tool.Content], toolCallId: String?) -> [LLMResponse] {
        let parts = contents.toolResultParts
        var responses: [LLMResponse] = parts.compactMap { part in
            if case .text(let text) = part { return LLMResponse.complete(content: text) }
            return nil
        }
        let images = ToolResult(success: true, parts: parts, toolCallId: toolCallId).messageImages
        guard !images.isEmpty else { return responses }
        let metadata = LLMMetadata(modelMetadata: .object([
            "images": .array(images.map { $0.toEasyJSON(includeImageData: true, includeThumbData: false) })
        ]))
        if responses.isEmpty {
            responses.append(LLMResponse.complete(content: "", metadata: metadata))
        } else {
            responses[0] = responses[0].updatingMetadata(with: metadata)
        }
        return responses
    }

    /// Disconnects the named client, reconnects (local stdio re-boot or remote reconnect),
    /// re-runs tools/list, and rebuilds tool JSON. Does **not** retry a hung tool call.
    ///
    /// It works for every server in the configuration, also one that never connected or whose last reconnect failed.
    /// ``connectionFailures`` has the reason of a failure. Until a reconnect succeeds, the server has no client and no
    /// tools. A call for a server that is already being reconnected waits for that attempt and returns its result.
    ///
    /// Requires config-file initialization (``initialize(configFileURL:)``) so boot/remote
    /// descriptors are available. After ``initialize(clients:)`` only, this returns `false` and leaves the client as
    /// it is.
    ///
    /// - Returns: `true` on success; `false` if the configuration has no such server or the reconnect failed (logged).
    public func reconnectClient(named name: String) async -> Bool {
        if let running = reconnects[name] { return await running.value }
        guard serverBootCalls.contains(where: { $0.name == name }) || remoteServers.contains(where: { $0.name == name })
        else {
            logger.warning(
                "reconnectClient: no configured MCP server has this name",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(name)))
            )
            return false
        }
        guard state == .initialized else {
            logger.warning(
                "reconnectClient: the manager is still connecting its servers",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(name)))
            )
            return false
        }
        let reconnect = Task {
            let succeeded = await performReconnect(named: name)
            reconnects[name] = nil
            return succeeded
        }
        reconnects[name] = reconnect
        return await withTaskCancellationHandler {
            await reconnect.value
        } onCancel: {
            reconnect.cancel()
        }
    }

    private func performReconnect(named name: String) async -> Bool {
        if let index = await indexOfClient(named: name) {
            let existing = clients.remove(at: index)
            lostClients[name] = (index, await existing.connectionInfo?.era)
            await existing.shutdown()
            await buildToolsJson()
        }
        let lastEra = lostClients[name]?.era

        #if os(macOS) || os(Linux) || os(Windows)
        if let process = localServerProcesses.removeValue(forKey: name) {
            Shell.terminateProcess(process)
        }
        #endif

        if let bootCall = serverBootCalls.first(where: { $0.name == name }) {
            #if os(macOS) || os(Linux) || os(Windows)
            let result = await Self.bootAndConnectOneLocalServer(
                bootCall: bootCall,
                globalEnvironment: globalEnvironment,
                serverManager: MCPServerManager(),
                client: await makeClient(for: bootCall),
                rememberedEra: await rememberedEra?(name) ?? lastEra
            )
            switch result {
            case .success(_, let client, let process):
                guard await restore(client, named: name) else {
                    Shell.terminateProcess(process.value)
                    return false
                }
                localServerProcesses[name] = process.value
                await buildToolsJson()
                logger.info(
                    "Reconnected local MCP client",
                    metadata: SwiftAgentKitLogging.metadata(("server", .string(name)))
                )
                return true
            case .failure(_, let failure, let kind, let elapsed):
                connectionFailures[name] = failure
                logger.error(
                    "reconnectClient failed for local MCP server",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("server", .string(name)),
                        ("failure", .string(kind)),
                        ("elapsedSeconds", .stringConvertible(elapsed))
                    )
                )
                return false
            }
            #else
            logger.warning(
                "reconnectClient: local stdio servers are not supported on this platform",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(name)))
            )
            return false
            #endif
        }

        if let remoteConfig = remoteServers.first(where: { $0.name == name }) {
            let client = await makeClient(for: remoteConfig)
            do {
                let effectiveOAuthHandler = oauthHandler ?? MCPOAuthHandler()
                try await effectiveOAuthHandler.connectToRemoteServer(
                    client: client, config: remoteConfig, rememberedEra: await rememberedEra?(name) ?? lastEra)
                guard await restore(client, named: name) else { return false }
                await buildToolsJson()
                logger.info(
                    "Reconnected remote MCP client",
                    metadata: SwiftAgentKitLogging.metadata(("server", .string(name)))
                )
                return true
            } catch {
                connectionFailures[name] = ConnectionFailure(error: error, detection: await client.detectionTrace)
                logger.error(
                    "reconnectClient failed for remote MCP server",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("server", .string(name)),
                        ("error", .string(String(describing: error)))
                    )
                )
                return false
            }
        }

        return false
    }

    /// Puts a reconnected client back in its place, unless the manager was shut down meanwhile.
    private func restore(_ client: MCPClient, named name: String) async -> Bool {
        guard state == .initialized, !Task.isCancelled else {
            await client.shutdown()
            return false
        }
        clients.insert(client, at: min(lostClients[name]?.index ?? clients.count, clients.count))
        lostClients[name] = nil
        connectionFailures[name] = nil
        return true
    }

    private func indexOfClient(named name: String) async -> Int? {
        for (index, client) in clients.enumerated() {
            if client.name == name {
                return index
            }
        }
        return nil
    }
    
    private nonisolated static func resolvedToolCallTimeout(
        client: TimeInterval?,
        configDefault: TimeInterval?,
        orchestrator: TimeInterval
    ) -> TimeInterval {
        if let v = client, v > 0 { return v }
        if let v = configDefault, v > 0 { return v }
        return orchestrator
    }
    
    /// Get all available tools from MCP clients
    public func availableTools() async -> [ToolDefinition] {
        var allTools: [ToolDefinition] = []
        for client in clients {
            allTools.append(contentsOf: await client.tools)
        }
        return allTools
    }

    /// Canonical typed registration rows for MCP-ingested tools.
    public func registeredToolDescriptors(
        targetProviderCapabilities: ToolSchemaTargetProviderCapabilities = .providerSafe
    ) async -> [RegisteredToolDescriptor] {
        var descriptors: [RegisteredToolDescriptor] = []
        var diagnostics: [ToolIngestionDiagnostic] = []
        let normalizer = ToolSchemaNormalizer()
        for client in clients {
            let tools = await client.tools
            for tool in tools {
                let rawSchema = await client.rawInputSchema(for: tool.name) ?? tool.inferredSchemaJSON
                let normalized = normalizer.normalize(
                    rawSchema: rawSchema,
                    source: .mcp,
                    toolName: tool.name,
                    targetProviderCapabilities: targetProviderCapabilities
                )
                descriptors.append(
                    RegisteredToolDescriptor(
                        definition: tool,
                        source: .mcp,
                        effectClass: .mutating,
                        parallelHint: .serialOnly,
                        policyTags: [],
                        normalizedSchema: normalized
                    )
                )
                if normalized.report.didFallback {
                    diagnostics.append(
                        ToolIngestionDiagnostic(
                            toolName: tool.name,
                            source: .mcp,
                            message: "Schema normalization applied fallback policy."
                        )
                    )
                }
            }
        }
        ingestionDiagnostics = diagnostics
        return descriptors
    }
    
    // MARK: - Private
    
    private func loadMCPConfiguration(configFileURL: URL) async throws {
        do {
            let config = try MCPConfigHelper.parseMCPConfig(fileURL: configFileURL)
            try await createClients(config)
            state = .initialized
        } catch {
            logger.error(
                "Error loading MCP configuration",
                metadata: SwiftAgentKitLogging.metadata(("error", .string(String(describing: error))))
            )
            state = .notReady
        }
    }
    
    private func createClients(_ config: MCPConfig) async throws {
        toolCallTimeout = config.toolCallTimeout
        serverBootCalls = config.serverBootCalls
        remoteServers = config.remoteServers
        globalEnvironment = config.globalEnvironment
        lostClients = [:]
        connectionFailures = [:]
        var failedServers: [String] = []
        
        // Create clients for local servers (stdio): boot-and-connect each server
        // independently so a slow peer (e.g. cold `swift run`) cannot starve others.
        #if os(macOS) || os(Linux) || os(Windows)
        if !config.serverBootCalls.isEmpty {
            await bootAndConnectLocalServers(config: config, failedServers: &failedServers)
        }
        #else
        if !config.serverBootCalls.isEmpty {
            let skipped = config.serverBootCalls.map(\.name)
            logger.warning(
                "Local MCP stdio servers are not supported on this platform; skipping",
                metadata: SwiftAgentKitLogging.metadata(
                    ("count", .stringConvertible(skipped.count)),
                    ("servers", .string(skipped.joined(separator: ", ")))
                )
            )
            failedServers.append(contentsOf: skipped)
        }
        #endif
        
        // Create clients for remote servers (HTTP/HTTPS).
        // Use the provided oauthHandler, or create a default so remote servers requiring
        // manual OAuth can complete the flow. Documented in init.
        let effectiveOAuthHandler: MCPOAuthHandler?
        if !config.remoteServers.isEmpty {
            effectiveOAuthHandler = oauthHandler ?? MCPOAuthHandler()
        } else {
            effectiveOAuthHandler = nil
        }

        for remoteConfig in config.remoteServers {
            let client = await makeClient(for: remoteConfig)
            do {
                let era = await rememberedEra?(remoteConfig.name)
                if let handler = effectiveOAuthHandler {
                    try await handler.connectToRemoteServer(client: client, config: remoteConfig, rememberedEra: era)
                } else {
                    try await client.connectToRemoteServer(config: remoteConfig, rememberedEra: era)
                }

                clients.append(client)
                logger.info(
                    "Successfully connected to remote MCP server",
                    metadata: SwiftAgentKitLogging.metadata(("server", .string(remoteConfig.name)))
                )

            } catch let mcpError as MCPClient.MCPClientError {
                logMCPClientError(mcpError, serverName: remoteConfig.name)
                connectionFailures[remoteConfig.name] = ConnectionFailure(
                    error: mcpError, detection: await client.detectionTrace)
                failedServers.append(remoteConfig.name)
            } catch let oauthFlowError as OAuthManualFlowRequired {
                connectionFailures[remoteConfig.name] = ConnectionFailure(
                    error: oauthFlowError, detection: await client.detectionTrace)
                logger.warning(
                    "OAuth sign-in required for MCP server — use MCPOAuthHandler to complete authentication",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("server", .string(remoteConfig.name)),
                        ("authorizationURL", .string(oauthFlowError.authorizationURL.absoluteString))
                    )
                )
                failedServers.append(remoteConfig.name)
            } catch {
                connectionFailures[remoteConfig.name] = ConnectionFailure(
                    error: error, detection: await client.detectionTrace)
                logger.error(
                    "Failed to connect to remote MCP server",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("server", .string(remoteConfig.name)),
                        ("error", .string(String(describing: error)))
                    )
                )
                failedServers.append(remoteConfig.name)
            }
        }
        
        if !failedServers.isEmpty {
            logger.warning(
                "Failed to connect to MCP servers",
                metadata: SwiftAgentKitLogging.metadata(
                    ("count", .stringConvertible(failedServers.count)),
                    ("servers", .string(failedServers.joined(separator: ", ")))
                )
            )
        }
        
        await buildToolsJson()
    }

    private func makeClient(for config: MCPConfig.RemoteServerConfig) async -> MCPClient {
        let client = MCPClient(
            name: config.name,
            version: "0.1.3",
            connectionTimeout: config.connectionTimeout ?? connectionTimeout,
            toolCallTimeout: config.toolCallTimeout
        )
        await configureClient?(client)
        return client
    }

    private func makeClient(for bootCall: MCPConfig.ServerBootCall) async -> MCPClient {
        let client = MCPClient(
            name: bootCall.name,
            version: "0.1.3",
            connectionTimeout: connectionTimeout,
            toolCallTimeout: bootCall.toolCallTimeout
        )
        await configureClient?(client)
        return client
    }

    #if os(macOS) || os(Linux) || os(Windows)
    /// Boots and connects each local stdio server in parallel. Failures terminate that
    /// subprocess and continue; peers are never blocked behind a hung boot/connect.
    private func bootAndConnectLocalServers(
        config: MCPConfig,
        failedServers: inout [String]
    ) async {
        let serverManager = MCPServerManager()
        let globalEnvironment = config.globalEnvironment
        let bootCalls = config.serverBootCalls

        await withTaskGroup(of: LocalBootResult.self) { group in
            for bootCall in bootCalls {
                let client = await makeClient(for: bootCall)
                let era = await rememberedEra?(bootCall.name)
                group.addTask {
                    await Self.bootAndConnectOneLocalServer(
                        bootCall: bootCall,
                        globalEnvironment: globalEnvironment,
                        serverManager: serverManager,
                        client: client,
                        rememberedEra: era
                    )
                }
            }

            for await result in group {
                switch result {
                case .success(let name, let client, let process):
                    clients.append(client)
                    localServerProcesses[name] = process.value
                    logger.info(
                        "Successfully connected to local MCP server",
                        metadata: SwiftAgentKitLogging.metadata(("server", .string(name)))
                    )
                case .failure(let name, let failure, let kind, let elapsed):
                    failedServers.append(name)
                    connectionFailures[name] = failure
                    logger.warning(
                        "MCP server failed; continuing with remaining clients",
                        metadata: SwiftAgentKitLogging.metadata(
                            ("server", .string(name)),
                            ("elapsedSeconds", .stringConvertible(elapsed)),
                            ("failure", .string(kind)),
                            ("connectedCount", .stringConvertible(clients.count))
                        )
                    )
                }
            }
        }
    }

    /// Boot → connect (including timed getTools) for a single local server.
    private nonisolated static func bootAndConnectOneLocalServer(
        bootCall: MCPConfig.ServerBootCall,
        globalEnvironment: JSON,
        serverManager: MCPServerManager,
        client: MCPClient,
        rememberedEra: MCPProtocolEra?
    ) async -> LocalBootResult {
        let start = ContinuousClock.now
        let process = CurrentProcess()
        do {
            // Settling the protocol era can take a second start. This also loads the tools under connectionTimeout.
            try await client.connect(protocolPin: bootCall.protocolPin, rememberedEra: rememberedEra) {
                process.replace(with: nil)
                let launched = try await serverManager.bootServer(
                    bootCall: bootCall,
                    globalEnvironment: globalEnvironment
                )
                process.replace(with: launched.process)
                return (inPipe: launched.inPipe, outPipe: launched.outPipe)
            }
            guard let running = process.value else { throw MCPClient.MCPClientError.processTerminated("not started") }
            return .success(name: bootCall.name, client: client, process: UncheckedProcess(running))
        } catch {
            process.replace(with: nil)
            let elapsed = start.elapsedSeconds(until: ContinuousClock.now)
            let kind: String
            if let mcpError = error as? MCPClient.MCPClientError {
                switch mcpError {
                case .connectionTimeout(let timeout):
                    kind = "timeout(\(timeout)s)"
                case .pipeError(let message):
                    kind = "pipeError(\(message))"
                case .processTerminated(let message):
                    kind = "processTerminated(\(message))"
                case .connectionFailed(let message):
                    kind = "connectionFailed(\(message))"
                case .notConnected:
                    kind = "notConnected"
                }
            } else {
                kind = String(describing: error)
            }
            return .failure(
                name: bootCall.name, failure: ConnectionFailure(error: error, detection: await client.detectionTrace),
                kind: kind, elapsed: elapsed)
        }
    }
    #endif

    private func logMCPClientError(_ mcpError: MCPClient.MCPClientError, serverName: String) {
        switch mcpError {
        case .connectionTimeout(let timeout):
            logger.warning(
                "MCP server connection timed out",
                metadata: SwiftAgentKitLogging.metadata(
                    ("server", .string(serverName)),
                    ("timeoutSeconds", .stringConvertible(timeout))
                )
            )
        case .pipeError(let message):
            logger.warning(
                "MCP server pipe error",
                metadata: SwiftAgentKitLogging.metadata(
                    ("server", .string(serverName)),
                    ("message", .string(message))
                )
            )
        case .processTerminated(let message):
            logger.warning(
                "MCP server process terminated",
                metadata: SwiftAgentKitLogging.metadata(
                    ("server", .string(serverName)),
                    ("message", .string(message))
                )
            )
        case .connectionFailed(let message):
            logger.warning(
                "MCP server connection failed",
                metadata: SwiftAgentKitLogging.metadata(
                    ("server", .string(serverName)),
                    ("message", .string(message))
                )
            )
        case .notConnected:
            logger.warning(
                "MCP server not connected",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(serverName)))
            )
        }
    }
    
    private func createAuthProvider(for remoteConfig: MCPConfig.RemoteServerConfig) throws -> (any AuthenticationProvider)? {
        // Try environment-based auth first
        if let envAuthProvider = AuthenticationFactory.createAuthProviderFromEnvironment(serverName: remoteConfig.name) {
            logger.info(
                "Using environment-based authentication for server",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(remoteConfig.name)))
            )
            return envAuthProvider
        }
        
        // Try config-based auth
        guard let authType = remoteConfig.authType,
              let authConfig = remoteConfig.authConfig else {
            logger.info(
                "No authentication configured for remote server",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(remoteConfig.name)))
            )
            return nil
        }
        
        logger.info(
            "Creating authentication provider from config",
            metadata: SwiftAgentKitLogging.metadata(("server", .string(remoteConfig.name)))
        )
        return try AuthenticationFactory.createAuthProvider(authType: authType, config: authConfig, serverURL: remoteConfig.url)
    }
    
    private func buildToolsJson() async {
        var json: [[String: Any]] = []
        for client in clients {
            for tool in await client.tools {
                json.append(tool.toolCallJson())
            }
        }
        toolCallsJson = json
    }
    
}

public enum MCPManagerError: LocalizedError, Equatable {
    /// No connected server has this tool.
    case toolNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .toolNotFound(let name): return "No MCP server has a tool named '\(name)'"
        }
    }
}

extension Tool {
    
    func toolCallJson() -> [String: Any] {
        var returnValue: [String: Any] = ["type": "function"]
        var properties: [String: Any] = [:]
        var required: [String] = []
        if case .object(let schema) = inputSchema {
            if case .array(let requiredValues) = schema["required"] {
                required = requiredValues.compactMap { value in
                    if case .string(let stringValue) = value { return stringValue }
                    return nil
                }
            }
            if case .object(let propertiesObject) = schema["properties"] {
                for (key, value) in propertiesObject {
                    guard case .object(let objectValue) = value else { continue }
                    var typeString = "string"
                    var descriptionString = ""
                    if case .string(let stringValue) = objectValue["type"] {
                        typeString = stringValue
                    }
                    if case .string(let stringValue) = objectValue["description"] {
                        descriptionString = stringValue
                    }
                    properties[key] = [
                        "type": typeString,
                        "description": descriptionString
                    ]
                }
            }
        }
        returnValue["function"] = [
            "name": name,
            "description": description ?? "",
            "parameters": [
                "type": "object",
                "properties": properties,
                "required": required,
            ]
        ]
        return returnValue
    }
}

extension ToolCall {
    public func argumentsToValue() -> [String: Value] {
        func convertJSONToValue(_ json: JSON) -> Value {
            switch json {
            case .boolean(let boolValue):
                return Value.bool(boolValue)
            case .integer(let intValue):
                return Value.int(intValue)
            case .double(let doubleValue):
                return Value.double(doubleValue)
            case .string(let stringValue):
                return Value.string(stringValue)
            case .array(let arrayValue):
                return Value.array(arrayValue.map(convertJSONToValue))
            case .object(let objectValue):
                return Value.object(objectValue.mapValues(convertJSONToValue))
            }
        }
        
        // Extract the object dictionary from JSON
        guard case .object(let dict) = arguments else {
            return [:]
        }
        
        return dict.mapValues(convertJSONToValue)
    }
}

#if os(macOS) || os(Linux) || os(Windows)
/// Result of a parallel local MCP boot-and-connect attempt.
/// `Process` is wrapped as `@unchecked Sendable` so it can cross the task-group boundary.
private enum LocalBootResult: Sendable {
    case success(name: String, client: MCPClient, process: UncheckedProcess)
    case failure(name: String, failure: MCPManager.ConnectionFailure, kind: String, elapsed: TimeInterval)
}

/// The process a boot started last. Replacing it stops the one before.
private final class CurrentProcess: Sendable {
    private let process = Mutex<UncheckedProcess?>(nil)

    var value: Process? { process.withLock { $0?.value } }

    func replace(with new: Process?) {
        let new = new.map(UncheckedProcess.init)
        let previous = process.withLock { current in
            defer { current = new }
            return current
        }
        if let previous { Shell.terminateProcess(previous.value) }
    }
}

private struct UncheckedProcess: @unchecked Sendable {
    let value: Process
    init(_ value: Process) { self.value = value }
}

private extension ContinuousClock.Instant {
    func elapsedSeconds(until end: ContinuousClock.Instant) -> TimeInterval {
        let duration = self.duration(to: end)
        let (seconds, attoseconds) = duration.components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
#endif

