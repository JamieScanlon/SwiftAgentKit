//
//  MCPClient.swift
//  SwiftAgentKit
//
//  Created by Marvin Scanlon on 5/17/25.
//

import EasyJSON
import Foundation
import Logging
import MCP
import System
import SwiftAgentKit

/// MCP clients maintain 1:1 connections with servers, inside the MCP host application
public actor MCPClient {
    
    public enum State: Sendable {
        case notConnected
        case connected
        case error
    }
    
    public enum MCPClientError: LocalizedError {
        case notConnected
        case connectionTimeout(TimeInterval)
        case pipeError(String)
        case processTerminated(String)
        case connectionFailed(String)
        
        public var errorDescription: String? {
            switch self {
            case .notConnected:
                return "MCP client is not connected"
            case .connectionTimeout(let timeout):
                return "MCP client connection timed out after \(timeout) seconds"
            case .pipeError(let message):
                return "Pipe error: \(message)"
            case .processTerminated(let message):
                return "Process terminated: \(message)"
            case .connectionFailed(let message):
                return "Connection failed: \(message)"
            }
        }
    }
    
    public let name: String
    public let version: String
    public let isStrict: Bool
    public let connectionTimeout: TimeInterval
    /// Per-server tool-call limit from MCP config (seconds); `nil` means use manager/orchestrator defaults.
    public let toolCallTimeout: TimeInterval?
    public let clientID: String
    public var state: State = .notConnected
    
    public private(set) var tools: [ToolDefinition] = []
    /// Preserved MCP `inputSchema` JSON keyed by tool name. Last writer wins within this client.
    public private(set) var toolInputSchemasByName: [String: JSON] = [:]
    /// The tools as the server describes them, with their raw schemas and hints.
    public private(set) var toolDescriptors: [MCPToolDescriptor] = []
    public private(set) var resources: [Resource] = []
    public private(set) var prompts: [Prompt] = []
    /// The connected server: its era, version, capabilities and instructions. `nil` while not connected.
    public private(set) var connectionInfo: MCPServerConnectionInfo?
    /// What the last connection attempt tried to settle the era, also when it failed. ``connectionInfo`` has the same
    /// trace after a success.
    public private(set) var detectionTrace: MCPEraDetectionTrace?
    private let logger: Logger
    private let messageFilterConfig: JSONRPCMessageFilter.Configuration
    
    public init(
        name: String, 
        version: String = "1.0", 
        isStrict: Bool = false,
        connectionTimeout: TimeInterval = 30.0,
        toolCallTimeout: TimeInterval? = nil,
        clientID: String = "swiftagentkit-mcp-client",
        messageFilterConfig: JSONRPCMessageFilter.Configuration = .default,
        logger: Logger? = nil
    ) {
        self.name = name
        self.version = version
        self.isStrict = isStrict
        self.connectionTimeout = connectionTimeout
        self.toolCallTimeout = toolCallTimeout
        self.clientID = clientID
        self.messageFilterConfig = messageFilterConfig
        self.logger = logger ?? SwiftAgentKitLogging.logger(
            for: .mcp("MCPClient"),
            metadata: SwiftAgentKitLogging.metadata(
                ("client", .string(name)),
                ("version", .string(version)),
                ("strict", .string(isStrict ? "true" : "false"))
            )
        )
        // Client will be created when connecting to transport
    }
    
    /// Connects over `transport` and settles the server's protocol era.
    /// - Parameters:
    ///   - transport: The transport to use for communication. A ``RemoteTransport`` is tried modern-first, any other
    ///     one like stdio, legacy-first.
    ///   - protocolPin: `auto` detects the era; `modern` and `legacy` allow only that one.
    ///   - rememberedEra: The era an earlier connection to this server found. It is tried first, and probed once when
    ///     it no longer holds; ``connectionInfo`` then has the new one. Ignored with a pin.
    public func connect(
        transport: Transport,
        protocolPin: MCPProtocolPin = .auto,
        rememberedEra: MCPProtocolEra? = nil
    ) async throws {
        try await establish(
            MCPConnectionEndpoint(
                kind: transport is RemoteTransport ? .http : .stdio, open: { transport }, canRestart: false),
            protocolPin: protocolPin, rememberedEra: rememberedEra)
    }

    /// Connects to a stdio server that this client may have to start twice.
    ///
    /// A server that rejects `initialize` and then exits, or doesn't confirm the modern era, is started once more as a
    /// modern connection. That takes a second call to `launch`, which must stop the process it started before.
    /// ``connect(inPipe:outPipe:protocolPin:rememberedEra:)`` can't do that.
    /// - Parameter launch: Starts the server and returns the pipes to its standard input and output.
    public func connect(
        protocolPin: MCPProtocolPin = .auto,
        rememberedEra: MCPProtocolEra? = nil,
        launch: @escaping @Sendable () async throws -> (inPipe: Pipe, outPipe: Pipe)
    ) async throws {
        let filter = JSONRPCMessageFilter(configuration: messageFilterConfig, logger: logger)
        let logger = logger
        try await establish(
            MCPConnectionEndpoint(
                kind: .stdio,
                open: {
                    let pipes = try await launch()
                    return ClientTransport(
                        inPipe: pipes.inPipe, outPipe: pipes.outPipe, messageFilter: filter, logger: logger)
                },
                canRestart: true),
            protocolPin: protocolPin, rememberedEra: rememberedEra)
        try await getTools()
    }

    private func establish(
        _ endpoint: MCPConnectionEndpoint, protocolPin: MCPProtocolPin, rememberedEra: MCPProtocolEra?
    ) async throws {
        await endSession()
        generation += 1
        let generation = generation
        let negotiator = MCPEraNegotiator(
            endpoint: endpoint, pin: protocolPin, remembered: rememberedEra,
            connectionTimeout: .seconds(connectionTimeout),
            makeClient: { [weak self] mode in await self?.makeClient(mode) ?? Client(name: "", version: "") },
            logger: logger)
        do {
            let connection = try await withWallClock(
                .seconds(connectionTimeout), onTimeout: { await negotiator.abort() }
            ) { try await negotiator.connect() }
            guard generation == self.generation else {
                await connection.client.disconnect()
                throw CancellationError()
            }
            client = connection.client
            connectionInfo = connection.info
            await connection.transport.onSubscriptionReopen { [weak self] count in
                await self?.subscriptionReopened(count, generation: generation)
            }
            detectionTrace = connection.info.detection
            state = .connected
            logger.info(
                "MCP client connected successfully",
                metadata: SwiftAgentKitLogging.metadata(
                    ("client", .string(name)),
                    ("era", .string(connection.info.era.rawValue)),
                    ("protocolVersion", .string(connection.info.protocolVersion))
                )
            )
            watchForDisconnect(of: connection.client, generation: generation)
            await applyServerLogging(to: connection.client, info: connection.info)
        } catch {
            detectionTrace = await negotiator.trace
            await negotiator.abort()
            throw mapConnectionError(error)
        }
    }

    /// The SDK client for one handshake attempt, with everything the host installed.
    private func makeClient(_ mode: Client.ProtocolMode) async -> Client {
        let era: MCPProtocolEra
        if case .handshake = mode { era = .legacy } else { era = .modern }
        let kinds = inputRequestHandler?.kinds(for: era) ?? []
        let client = Client(
            name: name, version: version, capabilities: MCPInputRequestHandler.capabilities(for: kinds),
            configuration: Client.Configuration(
                isStrict: isStrict, protocolMode: mode, multiRoundTrip: .init(isEnabled: false)))
        for kind in kinds {
            switch kind {
            case .formElicitation, .urlElicitation: await install(RawCreateElicitation.self, on: client)
            case .roots: await install(RawListRoots.self, on: client)
            case .sampling: await install(RawCreateMessage.self, on: client)
            }
        }
        await client.addNotificationHandler(for: LogMessageNotification.self) { [weak self] message in
            await self?.receive(message.params)
        }
        _ = await addListChangedHandlers(to: client)
        return client
    }

    private func watchForDisconnect(of client: Client, generation: Int) {
        Task { [weak self] in
            var reason: (any Error)?
            do { try await client.waitUntilDisconnected() } catch { reason = error }
            await self?.connectionEnded(generation: generation, reason: reason)
        }
    }

    /// The server closed the connection: later calls fail fast with ``MCPClientError/notConnected``.
    private func connectionEnded(generation: Int, reason: (any Error)?) {
        guard generation == self.generation, client != nil else { return }
        let message: Logger.Message = reason.flatMap(MCPSessionExpiredError.find) == nil
            ? "The MCP server closed the connection; reconnect before further use"
            : "The MCP server no longer knows the session; reconnect before further use"
        logger.warning(message, metadata: SwiftAgentKitLogging.metadata(("client", .string(name))))
        clearSession()
    }

    /// The session error in `error`, after forgetting the session, when `client` is still this one's.
    private func expiredSession(in error: any Error, of client: Client) -> MCPSessionExpiredError? {
        guard let expired = MCPSessionExpiredError.find(in: error) else { return nil }
        if self.client === client { clearSession() }
        return expired
    }

    /// Runs a request of `client`, reporting a forgotten session as ``MCPSessionExpiredError``.
    private func request<T: Sendable>(
        on client: Client, _ body: @Sendable (Client) async throws -> T
    ) async throws -> T {
        do {
            return try await body(client)
        } catch {
            throw expiredSession(in: error, of: client) ?? error
        }
    }

    private func mapConnectionError(_ error: any Error) -> any Error {
        switch error {
        case is OAuthManualFlowRequired, is RemoteTransport.RemoteTransportError, is MCPModernError,
            is MCPEraDetectionError, is MCPClientError, is CancellationError:
            return error
        case let timeout as WallClockTimeout:
            return MCPClientError.connectionTimeout(timeout.limit.timeInterval)
        default:
            break
        }
        switch Self.posixCode(of: error) {
        case EPIPE: return MCPClientError.pipeError("Broken pipe during connection: \(error.localizedDescription)")
        case ECONNREFUSED: return MCPClientError.connectionFailed("Connection refused: \(error.localizedDescription)")
        case ECONNRESET: return MCPClientError.connectionFailed("Connection reset by peer: \(error.localizedDescription)")
        default: return MCPClientError.connectionFailed("Transport connection error: \(error.localizedDescription)")
        }
    }

    static func posixCode(of error: any Error) -> Int32? {
        if case .transportError(let underlying)? = error as? MCPError { return posixCode(of: underlying) }
        if let errno = error as? Errno { return errno.rawValue }
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return Int32(error.code) }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { posixCode(of: $0) }
    }

    /// Whether the other side is gone, as opposed to having answered with an error.
    static func isClosedConnection(_ error: any Error) -> Bool {
        switch error as? MCPError {
        case .connectionClosed, .notConnected: return true
        default: return posixCode(of: error) == EPIPE
        }
    }
    
    /// Connect to a remote MCP server using HTTP/HTTPS
    /// - Parameters:
    ///   - serverURL: URL of the remote MCP server
    ///   - authProvider: Authentication provider (optional)
    ///   - connectionTimeout: Connection timeout override (optional)
    ///   - requestTimeout: Request timeout override (optional)
    ///   - maxRetries: Maximum retry attempts override (optional)
    ///   - protocolPin: See ``connect(transport:protocolPin:rememberedEra:)``.
    ///   - rememberedEra: See ``connect(transport:protocolPin:rememberedEra:)``.
    public func connectToRemoteServer(
        serverURL: URL,
        authProvider: (any AuthenticationProvider)? = nil,
        connectionTimeout: TimeInterval? = nil,
        requestTimeout: TimeInterval? = nil,
        maxRetries: Int? = nil,
        protocolPin: MCPProtocolPin = .auto,
        rememberedEra: MCPProtocolEra? = nil
    ) async throws {
        let transport = RemoteTransport(
            serverURL: serverURL,
            authProvider: authProvider,
            connectionTimeout: connectionTimeout ?? self.connectionTimeout,
            requestTimeout: requestTimeout ?? 60.0,
            maxRetries: maxRetries ?? 3
        )
        
        try await connect(transport: transport, protocolPin: protocolPin, rememberedEra: rememberedEra)
        try await getTools()
    }
    
    /// Connect to a remote MCP server using a RemoteServerConfig
    /// - Parameters:
    ///   - config: Remote server configuration containing URL, auth, connection settings and the protocol pin
    ///   - rememberedEra: See ``connect(transport:protocolPin:rememberedEra:)``.
    public func connectToRemoteServer(
        config: MCPConfig.RemoteServerConfig, rememberedEra: MCPProtocolEra? = nil
    ) async throws {
        // Parse and validate the server URL
        guard let serverURL = URL(string: config.url),
              let scheme = serverURL.scheme,
              !scheme.isEmpty,
              serverURL.host != nil else {
            logger.error(
                "Invalid server URL in RemoteServerConfig",
                metadata: SwiftAgentKitLogging.metadata(
                    ("server", .string(config.name)),
                    ("url", .string(config.url))
                )
            )
            throw MCPClientError.connectionFailed("Invalid server URL: \(config.url)")
        }
        
        // Create authentication provider: config first, then environment-based (so OAuth discovery still runs when server returns 401 + resource_metadata)
        let authProvider: (any AuthenticationProvider)?
        if let authType = config.authType, let authConfig = config.authConfig {
            do {
                authProvider = try AuthenticationFactory.createAuthProvider(
                    authType: authType,
                    config: authConfig,
                    serverURL: config.url
                )
                logger.info(
                    "Created authentication provider",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("server", .string(config.name)),
                        ("authType", .string(authType))
                    )
                )
            } catch {
                logger.error(
                    "Failed to create authentication provider",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("server", .string(config.name)),
                        ("error", .string(String(describing: error)))
                    )
                )
                throw MCPClientError.connectionFailed("Authentication configuration error: \(error.localizedDescription)")
            }
        } else if let envAuthProvider = AuthenticationFactory.createAuthProviderFromEnvironment(serverName: config.name) {
            authProvider = envAuthProvider
            logger.info(
                "Using environment-based authentication for server",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(config.name)))
            )
        } else {
            authProvider = nil
        }
        
        // Create RemoteTransport with configuration values
        let transport = RemoteTransport(
            serverURL: serverURL,
            authProvider: authProvider,
            connectionTimeout: config.connectionTimeout ?? self.connectionTimeout,
            requestTimeout: config.requestTimeout ?? 60.0,
            maxRetries: config.maxRetries ?? 3
        )
        
        logger.info(
            "Connecting to remote server",
            metadata: SwiftAgentKitLogging.metadata(
                ("server", .string(config.name)),
                ("url", .string(config.url))
            )
        )
        
        do {
            try await connect(transport: transport, protocolPin: config.protocolPin, rememberedEra: rememberedEra)
            try await getTools()
            logger.info(
                "Successfully connected to remote server",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(config.name)))
            )
        } catch let oauthFlowError as OAuthManualFlowRequired {
            logger.info(
                "OAuth manual flow required for MCP server",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(config.name)))
            )
            // Re-throw the OAuth manual flow required error to preserve all metadata
            throw oauthFlowError
        } catch let transportError as RemoteTransport.RemoteTransportError {
            // Check if this is an OAuth discovery requirement
            if case .oauthDiscoveryRequired(let resourceMetadataURL) = transportError {
                logger.info(
                    "OAuth discovery required for MCP server",
                    metadata: SwiftAgentKitLogging.metadata(
                        ("server", .string(config.name)),
                        ("resourceMetadataURL", .string(resourceMetadataURL))
                    )
                )
                
                // Attempt OAuth discovery and retry connection
                try await connectWithOAuthDiscovery(
                    serverURL: serverURL, config: config, resourceMetadataURL: resourceMetadataURL,
                    rememberedEra: rememberedEra)
            } else {
                // Convert RemoteTransportError to MCPClientError
                throw MCPClientError.connectionFailed("Transport connection error: \(transportError.localizedDescription)")
            }
        } catch let error where error is MCPClientError || error is MCPEraDetectionError || error is MCPModernError
            || error is CancellationError
        {
            throw error
        } catch {
            throw MCPClientError.connectionFailed("Unexpected connection error: \(error.localizedDescription)")
        }
    }
    
    /// Attempt OAuth discovery and dynamic client registration for MCP server
    /// - Parameters:
    ///   - serverURL: The MCP server URL
    ///   - config: The remote server configuration
    ///   - resourceMetadataURL: The resource metadata URL from the OAuth challenge
    private func connectWithOAuthDiscovery(
        serverURL: URL, config: MCPConfig.RemoteServerConfig, resourceMetadataURL: String,
        rememberedEra: MCPProtocolEra?
    ) async throws {
        logger.info(
            "Starting OAuth discovery process for MCP server",
            metadata: SwiftAgentKitLogging.metadata(
                ("server", .string(config.name)),
                ("resourceMetadataURL", .string(resourceMetadataURL))
            )
        )
        
        // Extract redirect URI from configuration or use default
        let redirectURIString: String
        if let authConfig = config.authConfig,
           case .object(let authDict) = authConfig,
           case .array(let redirectUris) = authDict["redirectUris"],
           case .string(let firstRedirectURI) = redirectUris.first {
            redirectURIString = firstRedirectURI
        } else {
            // Default fallback redirect URI
            redirectURIString = "http://localhost:8080/oauth/callback"
        }
        
        // Extract scope from configuration or use default
        let scopeString: String
        if let authConfig = config.authConfig,
           case .object(let authDict) = authConfig,
           case .string(let scope) = authDict["scope"] {
            scopeString = scope
        } else {
            // Default scope that works for most MCP servers
            scopeString = "mcp"
        }
        
        guard let redirectURI = URL(string: redirectURIString) else {
            throw MCPClientError.connectionFailed("Invalid redirect URI: \(redirectURIString)")
        }
        
        let clientID = config.clientID ?? self.clientID
        // When config already has a client ID (top-level or in authConfig), skip DCR so we don't attempt
        // registration against servers that don't support it.
        let hasExplicitClientId: Bool
        if config.clientID != nil {
            hasExplicitClientId = true
        } else if let authConfig = config.authConfig, case .object(let authDict) = authConfig, case .string = authDict["clientId"] {
            hasExplicitClientId = true
        } else {
            hasExplicitClientId = false
        }
        let discoveryAuthProvider = try OAuthDiscoveryAuthProvider(
            resourceServerURL: serverURL,
            clientId: clientID,
            scope: scopeString,
            redirectURI: redirectURI,
            resourceType: "mcp",
            preConfiguredAuthServerURL: nil,
            resourceURI: nil,
            resourceMetadataURL: URL(string: resourceMetadataURL),
            attemptDynamicClientRegistration: !hasExplicitClientId
        )
        
        // Create new transport with OAuth discovery provider
        let discoveryTransport = RemoteTransport(
            serverURL: serverURL,
            authProvider: discoveryAuthProvider,
            connectionTimeout: config.connectionTimeout ?? self.connectionTimeout,
            requestTimeout: config.requestTimeout ?? 60.0,
            maxRetries: config.maxRetries ?? 3
        )
        
        do {
            logger.info(
                "Attempting connection with OAuth discovery provider",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(config.name)))
            )
            try await connect(
                transport: discoveryTransport, protocolPin: config.protocolPin, rememberedEra: rememberedEra)
            try await getTools()
            logger.info(
                "Successfully connected to remote server using OAuth discovery",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(config.name)))
            )
        } catch let oauthFlowError as OAuthManualFlowRequired {
            logger.info(
                "OAuth manual flow required for MCP server",
                metadata: SwiftAgentKitLogging.metadata(("server", .string(config.name)))
            )
            // Re-throw the OAuth manual flow required error to preserve all metadata
            throw oauthFlowError
        } catch let error where error is MCPEraDetectionError || error is MCPModernError || error is CancellationError {
            throw error
        } catch {
            logger.error(
                "OAuth discovery failed for MCP server",
                metadata: SwiftAgentKitLogging.metadata(
                    ("server", .string(config.name)),
                    ("error", .string(String(describing: error)))
                )
            )
            throw MCPClientError.connectionFailed("OAuth discovery failed: \(error.localizedDescription)")
        }
    }
    
    /// Connect to an MCP server using stdio pipes
    /// - Parameters:
    ///   - inPipe: Input pipe for receiving data from the server
    ///   - outPipe: Output pipe for sending data to the server
    ///   - protocolPin: See ``connect(transport:protocolPin:rememberedEra:)``.
    ///   - rememberedEra: See ``connect(transport:protocolPin:rememberedEra:)``.
    public func connect(
        inPipe: Pipe, outPipe: Pipe, protocolPin: MCPProtocolPin = .auto, rememberedEra: MCPProtocolEra? = nil
    ) async throws {
        let filter = JSONRPCMessageFilter(configuration: messageFilterConfig, logger: logger)
        let transport = ClientTransport(inPipe: inPipe, outPipe: outPipe, messageFilter: filter, logger: logger)
        try await connect(transport: transport, protocolPin: protocolPin, rememberedEra: rememberedEra)
        try await getTools()
    }

    /// Reads the server's whole tool list again into ``tools`` and ``toolDescriptors``.
    public func refreshTools() async throws {
        try await getTools()
    }
    
    func getTools() async throws {
        let client = try connectedClient()
        // Bound tools/list so a silent server fails closed (same wall clock as connect).
        let tools: [Tool]
        do {
            tools = try await withWallClock(
                .seconds(connectionTimeout), onTimeout: { await client.disconnect() }
            ) { [logger] in
                try await Self.allPages(logger: logger) { cursor in
                    let page = try await client.listTools(cursor: cursor)
                    return (page.tools, page.nextCursor)
                }
            }
        } catch {
            if error is WallClockTimeout { clearSession() }
            if let expired = expiredSession(in: error, of: client) { throw expired }
            throw mapConnectionError(error)
        }
        toolInputSchemasByName = Dictionary(
            tools.compactMap { tool in MCPValueJSONConversion.convert(tool.inputSchema).map { (tool.name, $0) } },
            uniquingKeysWith: { _, last in last })
        toolDescriptors = tools.map { MCPToolDescriptor($0) }
        self.tools = tools.map { ToolDefinition(tool: $0) }
    }

    /// Reads every page of a list. Stops at a cursor the server already gave, or after 1000 pages.
    private static func allPages<Item: Sendable>(
        logger: Logger, _ page: @Sendable (String?) async throws -> ([Item], String?)
    ) async throws -> [Item] {
        var items: [Item] = []
        var cursor: String?
        var seen: Set<String> = []
        while true {
            let (pageItems, next) = try await page(cursor)
            items += pageItems
            guard let next else { return items }
            guard seen.insert(next).inserted, seen.count < 1000 else {
                logger.warning("The MCP server's list doesn't end; using the pages read so far")
                return items
            }
            cursor = next
        }
    }

    /// Returns the preserved MCP `inputSchema` for a tool, if discovered on this client.
    public func rawInputSchema(for toolName: String) -> JSON? {
        toolInputSchemasByName[toolName]
    }

    /// Installs tool definitions and preserved schemas without a live MCP connection (tests only).
    internal func installToolsForTesting(tools: [ToolDefinition], inputSchemasByName: [String: JSON]) {
        self.tools = tools
        self.toolInputSchemasByName = inputSchemasByName
        self.toolDescriptors = tools.map {
            MCPToolDescriptor(
                name: $0.name, title: $0.title, description: $0.description, inputSchema: $0.inputSchema ?? ["type": "object"],
                outputSchema: $0.outputSchema, annotations: $0.annotations)
        }
    }
    
    /// Invokes an MCP `tools/call` RPC with a hard wall-clock timeout.
    ///
    /// On timeout this calls SDK `Client.disconnect()` so hung JSON-RPC waiters resume,
    /// then marks this client ``State/notConnected``. Cooperative `Task` cancellation alone
    /// is not enough for wedged stdio transports — treat a timed-out client as unhealthy
    /// until ``MCPManager/reconnectClient(named:)`` (or a fresh connect).
    ///
    /// - Parameters:
    ///   - toolName: Tool to invoke (must already appear in ``tools``).
    ///   - arguments: MCP tool arguments.
    ///   - timeoutSeconds: Maximum wait. When `nil` or non-positive, uses ``toolCallTimeout``
    ///     if set and positive; otherwise `300`.
    /// - Returns: Tool content, or `nil` if this client does not expose `toolName`
    ///   (including when disconnected — ownership is checked before connectedness).
    /// - Throws: ``MCPClientError/notConnected`` when this client advertises `toolName` but
    ///   has no live session; ``ToolCallTimeoutError`` when the timer wins; other transport/RPC
    ///   errors as thrown by the SDK.
    public func callTool(
        _ toolName: String,
        arguments: [String: Value]? = nil,
        timeoutSeconds: TimeInterval? = nil
    ) async throws -> [Tool.Content]? {
        
        // Ownership first: a disconnected client must soft-skip tools it does not advertise
        // so MCPManager can continue to other clients / fall through to built-ins.
        guard tools.contains(where: { $0.name == toolName }) else {
            return nil
        }
        
        let result = try await performCall(
            CallTool.Parameters(name: toolName, arguments: arguments),
            seconds: Self.resolvedCallToolTimeout(explicit: timeoutSeconds, clientConfigured: toolCallTimeout))
        let outcome = try MCPCallToolOutcome(rawResult: result)
        guard outcome.isComplete else {
            throw MCPUnsupportedResultTypeError(resultType: outcome.resultType ?? "", toolName: toolName)
        }
        return [Tool.Content](rawResult: result)
    }

    /// Calls a tool and returns everything the server answered.
    ///
    /// The call is sent once. When the connection is lost before the answer arrives, this throws
    /// ``MCPCallError/outcomeUnknown(reason:)``, and sending it again is the caller's decision. An `input_required`
    /// result of a modern server is returned as it is: answer ``MCPCallToolOutcome/inputRequests`` with a second call
    /// that passes `inputResponses` and the result's `requestState`. That call needs nothing from the first one, so it
    /// can come later and from another process.
    ///
    /// Cancelling the task cancels the call on the server and keeps the connection. A timeout closes it, as in
    /// ``callTool(_:arguments:timeoutSeconds:)``.
    ///
    /// - Parameters:
    ///   - name: The tool. It isn't checked against ``tools``.
    ///   - arguments: A JSON object, or null for none.
    ///   - meta: Members for the request's `_meta`, such as a progress token.
    ///   - inputResponses: Answers by the keys of `inputRequests`. See ``MCPInputResponse/wireValue``.
    ///   - requestState: The `requestState` of the result being answered, unchanged.
    ///   - timeout: `nil` uses ``toolCallTimeout``, or 300 seconds.
    public func callToolRaw(
        name: String,
        arguments: JSONValue,
        meta: JSONValue? = nil,
        inputResponses: [String: JSONValue]? = nil,
        requestState: String? = nil,
        timeout: Duration? = nil
    ) async throws -> MCPCallToolOutcome {
        guard arguments.isNull || arguments.objectValue != nil else {
            throw MCPError.invalidParams("Tool arguments must be a JSON object")
        }
        guard meta == nil || meta?.objectValue != nil else {
            throw MCPError.invalidParams("_meta must be a JSON object")
        }
        let result = try await performCall(
            CallTool.Parameters(
                name: name,
                arguments: arguments.objectValue?.mapValues(\.mcpValue),
                meta: meta?.objectValue.map { Metadata(fields: $0.mapValues(\.mcpValue)) },
                inputResponses: inputResponses?.mapValues { .unknown($0.mcpValue) },
                requestState: requestState),
            seconds: Self.resolvedCallToolTimeout(
                explicit: timeout?.timeInterval, clientConfigured: toolCallTimeout))
        return try MCPCallToolOutcome(rawResult: result)
    }

    /// The raw `tools/call` result.
    private func performCall(_ parameters: CallTool.Parameters, seconds: TimeInterval) async throws -> MCP.Value {
        let client = try connectedClient()
        var parameters = parameters
        parameters.meta = addingLogLevel(to: parameters.meta)
        let request = RawCallTool.request(parameters)
        let era = connectionInfo?.era
        let callID = UUID()
        activeCalls.insert(callID)
        defer { callEnded(callID) }
        do {
            return try await withWallClock(
                .seconds(seconds), onTimeout: { await client.disconnect() }
            ) { try await client.perform(request) }
        } catch is WallClockTimeout {
            // The server may be wedged, so the connection isn't used again.
            clearSession()
            logger.warning(
                "MCP client disconnected after tools/call timeout; reconnect before further use",
                metadata: SwiftAgentKitLogging.metadata(("client", .string(name))))
            throw ToolCallTimeoutError(timeout: seconds, toolName: parameters.name)
        } catch {
            if let expired = expiredSession(in: error, of: client) { throw expired }
            throw mapCallError(error, era: era)
        }
    }

    private func mapCallError(_ error: any Error, era: MCPProtocolEra?) -> any Error {
        if era == .modern, let modern = MCPModernError(error) { return modern }
        switch error as? MCPError {
        case .connectionClosed:
            return MCPCallError.outcomeUnknown(reason: "the connection closed")
        case .internalError(let detail?) where Self.streamLossMessages.contains(where: detail.hasPrefix):
            return MCPCallError.outcomeUnknown(reason: detail)
        case .notConnected:
            return MCPClientError.notConnected
        default:
            break
        }
        if Self.posixCode(of: error) == EPIPE {
            return MCPClientError.pipeError("The MCP server closed its input: \(error.localizedDescription)")
        }
        return error
    }

    /// The SDK reports a lost HTTP response stream as a JSON-RPC error with one of these messages.
    static let streamLossMessages = [
        "The server closed the response stream without a response",
        "The response stream could not be resumed",
    ]

    private func connectedClient() throws -> Client {
        guard let client else { throw MCPClientError.notConnected }
        return client
    }

    private nonisolated static func resolvedCallToolTimeout(
        explicit: TimeInterval?,
        clientConfigured: TimeInterval?
    ) -> TimeInterval {
        if let explicit, explicit > 0 { return explicit }
        if let clientConfigured, clientConfigured > 0 { return clientConfigured }
        return 300
    }

    // MARK: - Catalog

    /// Runs a read with a time limit. When it runs out the request is cancelled and the connection stays open, so calls
    /// in flight aren't affected.
    private func limited<T: Sendable>(
        _ method: String, _ timeout: Duration?, _ read: @escaping @Sendable (Client) async throws -> T
    ) async throws -> T {
        let client = try connectedClient()
        do {
            return try await withWallClock(timeout ?? .seconds(connectionTimeout), onTimeout: {}) {
                try await read(client)
            }
        } catch let timeout as WallClockTimeout {
            throw MCPRequestTimeoutError(method: method, timeout: timeout.limit.timeInterval)
        } catch {
            throw expiredSession(in: error, of: client) ?? error
        }
    }

    /// One page of the server's tools, with its freshness hints. It doesn't change ``tools``.
    /// - Parameters:
    ///   - cursor: The `nextCursor` of the page before; `nil` for the first one.
    ///   - timeout: How long to wait for this page. `nil` uses ``connectionTimeout``. When it runs out, this throws
    ///     ``MCPRequestTimeoutError`` and the connection stays open.
    public func listTools(
        cursor: String? = nil, timeout: Duration? = nil
    ) async throws -> MCPListPage<MCPToolDescriptor> {
        let page = try await limited(ListTools.name, timeout) { try await $0.listTools(cursor: cursor) }
        return MCPListPage(
            items: page.tools.map { MCPToolDescriptor($0) }, nextCursor: page.nextCursor,
            ttlMs: page.timeToLive?.wholeMilliseconds, cacheScope: MCPCacheScope(page.cacheScope))
    }

    /// One page of the server's resources, with its freshness hints. See ``listTools(cursor:timeout:)``.
    public func listResources(
        cursor: String? = nil, timeout: Duration? = nil
    ) async throws -> MCPListPage<MCPResourceDescriptor> {
        let page = try await limited(ListResources.name, timeout) { try await $0.listResources(cursor: cursor) }
        return MCPListPage(
            items: page.resources.map { MCPResourceDescriptor($0) }, nextCursor: page.nextCursor,
            ttlMs: page.timeToLive?.wholeMilliseconds, cacheScope: MCPCacheScope(page.cacheScope))
    }

    /// One page of the server's resource templates, with its freshness hints. See ``listTools(cursor:timeout:)``.
    public func listResourceTemplates(
        cursor: String? = nil, timeout: Duration? = nil
    ) async throws -> MCPListPage<MCPResourceTemplateDescriptor> {
        let page = try await limited(ListResourceTemplates.name, timeout) { try await $0.listResourceTemplates(cursor: cursor) }
        return MCPListPage(
            items: page.templates.map { MCPResourceTemplateDescriptor($0) }, nextCursor: page.nextCursor,
            ttlMs: page.timeToLive?.wholeMilliseconds, cacheScope: MCPCacheScope(page.cacheScope))
    }

    /// One page of the server's prompts, with its freshness hints. See ``listTools(cursor:timeout:)``.
    public func listPrompts(
        cursor: String? = nil, timeout: Duration? = nil
    ) async throws -> MCPListPage<MCPPromptDescriptor> {
        let page = try await limited(ListPrompts.name, timeout) { try await $0.listPrompts(cursor: cursor) }
        return MCPListPage(
            items: page.prompts.map { MCPPromptDescriptor($0) }, nextCursor: page.nextCursor,
            ttlMs: page.timeToLive?.wholeMilliseconds, cacheScope: MCPCacheScope(page.cacheScope))
    }

    /// A resource's contents, with their freshness hints. A modern server can ask for input first, as in
    /// ``callToolRaw(name:arguments:meta:inputResponses:requestState:timeout:)``.
    public func readResource(
        uri: String, inputResponses: [String: JSONValue]? = nil, requestState: String? = nil
    ) async throws -> MCPReadResourceOutcome {
        let request = RawReadResource.request(
            ReadResource.Parameters(
                uri: uri, inputResponses: inputResponses?.mapValues { .unknown($0.mcpValue) }, requestState: requestState),
            meta: addingLogLevel(to: nil))
        return try MCPReadResourceOutcome(
            rawResult: try await self.request(on: connectedClient()) { try await $0.perform(request) },
            requestedURI: uri)
    }

    /// Calls `handler` when the server says one of its lists changed. `nil` stops it.
    ///
    /// It is off by default. On a modern server this keeps a `subscriptions/listen` request open for `kinds`, and
    /// opens it again with backoff when it ends. The client doesn't read the list again by itself: use
    /// ``listTools(cursor:timeout:)`` or ``refreshTools()``.
    public func onListChanged(
        _ kinds: Set<MCPListKind> = Set(MCPListKind.allCases),
        handler: (@Sendable (MCPListKind) async -> Void)?
    ) async {
        listChangedKinds = handler == nil ? [] : kinds
        listChangedHandler = handler
        guard let client else { return }
        // Add before removing, so a kind that stays doesn't lose its subscription in between.
        let previous = listChangedRegistrations
        listChangedRegistrations = await addListChangedHandlers(to: client)
        for registration in previous { await registration.remove() }
    }

    private func addListChangedHandlers(to client: Client) async -> [NotificationHandlerRegistration] {
        var registrations: [NotificationHandlerRegistration] = []
        for kind in listChangedKinds {
            switch kind {
            case .tools:
                registrations.append(await client.addNotificationHandler(for: ToolListChangedNotification.self) {
                    [weak self] _ in await self?.listChanged(.tools)
                })
            case .resources:
                registrations.append(await client.addNotificationHandler(for: ResourceListChangedNotification.self) {
                    [weak self] _ in await self?.listChanged(.resources)
                })
            case .prompts:
                registrations.append(await client.addNotificationHandler(for: PromptListChangedNotification.self) {
                    [weak self] _ in await self?.listChanged(.prompts)
                })
            }
        }
        listChangedRegistrations = registrations
        return registrations
    }

    private func listChanged(_ kind: MCPListKind) async {
        guard listChangedKinds.contains(kind) else { return }
        await listChangedHandler?(kind)
    }

    /// Calls `handler` each time the client has to ask a modern server again for a subscription, because the server
    /// ended it, the stream was lost or the server refused it. A rising count is the sign of an unstable server.
    ///
    /// `handler` gets the number of times on this connection. A change of ``onListChanged(_:handler:)`` doesn't count.
    /// Attempts are spaced out, from one second up to a minute. The setting is kept for later connections.
    public func onSubscriptionReopen(_ handler: (@Sendable (_ count: Int) async -> Void)?) {
        subscriptionReopenHandler = handler
    }

    private func subscriptionReopened(_ count: Int, generation: Int) async {
        guard generation == self.generation else { return }
        logger.info(
            "Asking the MCP server again for a subscription that ended",
            metadata: SwiftAgentKitLogging.metadata(("client", .string(name)), ("count", .stringConvertible(count))))
        await subscriptionReopenHandler?(count)
    }

    // MARK: - Server logging

    /// Asks the server for its log messages from `level` up and sends them to `handler`. They never become part of a
    /// tool result. Off by default; `nil` turns it off again.
    ///
    /// The setting is kept for later connections.
    public func setServerLogging(
        level: MCPServerLogLevel?, handler: (@Sendable (MCPServerLogMessage) async -> Void)? = nil
    ) async throws {
        logLevel = handler == nil ? nil : level
        logHandler = level == nil ? nil : handler
        guard let client, connectionInfo?.era == .legacy else { return }
        // A legacy server can't be told to stop, only to raise the level. What it still sends is dropped.
        guard let level = logLevel ?? (hasRequestedLogs ? .emergency : nil) else { return }
        try await setLegacyLogLevel(level, on: client)
    }

    private func applyServerLogging(to client: Client, info: MCPServerConnectionInfo) async {
        guard info.era == .legacy, let logLevel, info.capabilities["logging"] != nil else { return }
        do {
            try await setLegacyLogLevel(logLevel, on: client)
        } catch {
            logger.warning(
                "The MCP server refused the log level",
                metadata: SwiftAgentKitLogging.metadata(("error", .string(error.localizedDescription))))
        }
    }

    private func setLegacyLogLevel(_ level: MCPServerLogLevel, on client: Client) async throws {
        guard let level = LogLevel(rawValue: level.rawValue) else { return }
        _ = try await withWallClock(.seconds(connectionTimeout), onTimeout: {}) {
            try await client.perform(SetLoggingLevel.request(.init(level: level)))
        }
        hasRequestedLogs = true
    }

    /// A modern server logs for a request only when that request's `_meta` asks for it.
    private func addingLogLevel(to meta: Metadata?) -> Metadata? {
        guard connectionInfo?.era == .modern, let logLevel else { return meta }
        var meta = meta ?? Metadata()
        if meta[MetaKey.logLevel] == nil { meta[MetaKey.logLevel] = .string(logLevel.rawValue) }
        return meta
    }

    private func receive(_ message: LogMessageNotification.Parameters) async {
        guard let logHandler, let level = MCPServerLogLevel(rawValue: message.level.rawValue) else { return }
        await logHandler(MCPServerLogMessage(level: level, logger: message.logger, data: JSONValue(message.data)))
    }

    // MARK: - Input requests

    /// Installs the handler for what a legacy server asks for during a call, and declares its capabilities.
    ///
    /// Call it before connecting: capabilities are sent with the handshake. The declared kinds also tell a modern
    /// server what it may ask for, but its requests come back from
    /// ``callToolRaw(name:arguments:meta:inputResponses:requestState:timeout:)`` instead of going to the handler.
    /// The kinds can differ by era, see ``MCPInputRequestHandler/init(legacyKinds:modernKinds:respond:)``.
    /// Without a handler the client declares nothing and answers "method not found".
    ///
    /// The handler's task is cancelled when the call it belongs to is cancelled or ends. MCP doesn't say which call a
    /// request belongs to, so with several calls in flight it is cancelled when the last call that was running when the
    /// request arrived ends, or when the server withdraws the request.
    public func setInputRequestHandler(_ handler: MCPInputRequestHandler?) {
        inputRequestHandler = handler
    }

    private func install<M: MCP.Method>(_ method: M.Type, on client: Client) async
    where M.Parameters == MCP.Value, M.Result == MCP.Value {
        await client.setHandler(for: method) { [weak self] params, _ in
            guard let self else { throw MCPError.connectionClosed }
            return try await self.answer(method: M.name, params: params)
        }
    }

    private func answer(method: String, params: MCP.Value) async throws -> MCP.Value {
        let request = MCPInputRequest(method: method, params: params)
        let kind: MCPInputRequest.Kind?
        switch request {
        case .elicitation(_, _, let url):
            kind = params.objectValue?["mode"]?.stringValue == "url" || url != nil ? .urlElicitation : .formElicitation
        case .roots: kind = .roots
        case .sampling: kind = .sampling
        case .unknown: kind = nil
        }
        guard let handler = inputRequestHandler, let kind else {
            throw MCPError.methodNotFound("Unknown method: \(method)")
        }
        guard handler.kinds(for: connectionInfo?.era ?? .legacy).contains(kind) else {
            throw MCPError.invalidParams("The client doesn't support this kind of request")
        }
        let id = UUID()
        let task = Task { try await handler.respond(request) }
        inputTasks[id] = InputTask(task: task, calls: activeCalls)
        defer { inputTasks[id] = nil }
        let response = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        if case .refused(let reason) = response {
            throw MCPError.serverError(code: -1, message: reason, data: nil)
        }
        return response.wireValue?.mcpValue ?? .null
    }

    private func callEnded(_ callID: UUID) {
        activeCalls.remove(callID)
        for (id, input) in inputTasks where input.calls.contains(callID) {
            inputTasks[id]?.calls.remove(callID)
            if input.calls.count == 1 { input.task.cancel() }
        }
    }

    // MARK: - Resources and prompts

    func getResources() async throws {
        let client = try connectedClient()
        resources = try await request(on: client) { [logger] client in
            try await Self.allPages(logger: logger) { cursor in
                let page = try await client.listResources(cursor: cursor)
                return (page.resources, page.nextCursor)
            }
        }
    }

    func subscribeToResource(_ uri: String) async throws {
        try await request(on: connectedClient()) { try await $0.subscribeToResource(uri: uri) }
    }
    
    func getPrompts() async throws {
        let client = try connectedClient()
        prompts = try await request(on: client) { [logger] client in
            try await Self.allPages(logger: logger) { cursor in
                let page = try await client.listPrompts(cursor: cursor)
                return (page.prompts, page.nextCursor)
            }
        }
    }
    
    func getPrompt(_ name: String, arguments: [String: Value]? = nil) async throws -> [Prompt.Message] {
        guard let client = client else {
            throw MCPClientError.notConnected
        }
        let stringArguments = try Self.promptArgumentsAsStrings(arguments)
        return try await request(on: client) { try await $0.getPrompt(name: name, arguments: stringArguments).messages }
    }

    /// Converts MCP ``Value`` arguments to strings for ``Client/getPrompt``, which expects `[String: String]`.
    private nonisolated static func promptArgumentsAsStrings(_ arguments: [String: Value]?) throws -> [String: String]? {
        guard let arguments else { return nil }
        var result: [String: String] = [:]
        result.reserveCapacity(arguments.count)
        for (key, value) in arguments {
            result[key] = try promptArgumentString(value)
        }
        return result
    }

    private nonisolated static func promptArgumentString(_ value: Value) throws -> String {
        switch value {
        case .string(let s):
            return s
        case .bool(let b):
            return b ? "true" : "false"
        case .int(let i):
            return String(i)
        case .double(let d):
            return String(d)
        case .null:
            return ""
        case .array, .object:
            let encoded = try JSONEncoder().encode(value)
            return String(decoding: encoded, as: UTF8.self)
        }
    }

    /// Disconnects the SDK session (unblocking any hung JSON-RPC waiters), then clears cached tools.
    /// Local stdio servers are torn down by ``MCPManager/shutdown()`` via subprocess termination.
    public func shutdown() async {
        generation += 1
        await endSession()
        tools = []
        toolDescriptors = []
        toolInputSchemasByName = [:]
        resources = []
        prompts = []
    }
    
    // MARK: - Private

    private struct InputTask {
        var task: Task<MCPInputResponse, any Error>
        /// The calls in flight when the request arrived that haven't ended yet.
        var calls: Set<UUID>
    }
    
    private var client: Client?
    /// Counts connection attempts, so what belongs to an earlier one is ignored.
    private var generation = 0
    private var inputRequestHandler: MCPInputRequestHandler?
    private var inputTasks: [UUID: InputTask] = [:]
    private var activeCalls: Set<UUID> = []
    private var listChangedKinds: Set<MCPListKind> = []
    private var listChangedHandler: (@Sendable (MCPListKind) async -> Void)?
    private var listChangedRegistrations: [NotificationHandlerRegistration] = []
    private var subscriptionReopenHandler: (@Sendable (_ count: Int) async -> Void)?
    private var logLevel: MCPServerLogLevel?
    private var logHandler: (@Sendable (MCPServerLogMessage) async -> Void)?
    private var hasRequestedLogs = false

    private func endSession() async {
        let previous = client
        clearSession()
        await previous?.disconnect()
    }

    /// Forgets the session, so later calls fail fast with ``MCPClientError/notConnected``.
    ///
    /// Cached ``tools`` (and schemas) are intentionally retained: non-owned names return `nil` from ``callTool`` so
    /// dispatch is not poisoned, while owned names still throw ``MCPClientError/notConnected`` (fail closed until
    /// reconnect).
    private func clearSession() {
        client = nil
        connectionInfo = nil
        state = .notConnected
        hasRequestedLogs = false
        listChangedRegistrations = []
        for input in inputTasks.values { input.task.cancel() }
    }
}

// The SDK's typed results can't carry every answer, so these requests are handled as JSON.

private enum RawCreateElicitation: MCP.Method {
    static let name = CreateElicitation.name
    typealias Parameters = MCP.Value
    typealias Result = MCP.Value
}

private enum RawListRoots: MCP.Method {
    static let name = ListRoots.name
    typealias Parameters = MCP.Value
    typealias Result = MCP.Value
}

private enum RawCreateMessage: MCP.Method {
    static let name = CreateSamplingMessage.name
    typealias Parameters = MCP.Value
    typealias Result = MCP.Value
}


extension ToolDefinition {
    public init(tool: Tool) {
        
        var parameters: [ToolDefinition.Parameter] = []
        if case .object(let inputSchema) = tool.inputSchema {
            if case .object(let propertiesValue) = inputSchema["properties"] {
                
                var requiredArray: [String] = []
                if case .array(let requiredValue) = inputSchema["required"] {
                    requiredArray = requiredValue.compactMap({
                        if case .string(let stringValue) = $0 {
                            return stringValue
                        } else {
                            return nil
                        }
                    })
                    
                }
                
                for (key, value) in propertiesValue {
                    
                    guard case .object(let objectValue) = value else { continue }
                    let name: String = key
                    var description = ""
                    var type: String = ""
                    let required: Bool = requiredArray.contains(key)
                    if case .string(let stringValue) = objectValue["type"] {
                        type = stringValue
                    }
                    if case .string(let stringValue) = objectValue["description"] {
                        description = stringValue
                    }
                    parameters.append(.init(name: name, description: description, type: type, required: required))
                }
            }
        }
        let descriptor = MCPToolDescriptor(tool)
        self.init(
            name: tool.name, description: tool.description ?? "", parameters: parameters, type: .mcpTool,
            title: descriptor.title, annotations: descriptor.annotations, inputSchema: descriptor.inputSchema,
            outputSchema: descriptor.outputSchema)
    }
}
