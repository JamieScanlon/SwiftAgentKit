//
//  MCPConfig.swift
//  SwiftAgentKit
//
//  Created by Marvin Scanlon on 4/12/25.
//

import EasyJSON
import Foundation
import SwiftAgentKit

public struct MCPConfig: Codable, Sendable {
    
    public struct ServerBootCall: Codable, Sendable {
        public let name: String
        public let command: String
        public let arguments: [String]
        public let environment: JSON
        /// When `true`, runs `command` through a shell (legacy; shell syntax in arguments is supported).
        /// When `false` (default), launches via `/usr/bin/env` on Apple/Linux so the subprocess can be terminated reliably.
        public let useShell: Bool
        /// Per-server tool-call limit (seconds); falls back to root ``MCPConfig/toolCallTimeout`` then orchestrator default.
        public let toolCallTimeout: TimeInterval?
        /// Optional working directory for the stdio subprocess when that path exists.
        public let cwd: String?
        /// Which protocol era to speak: `auto` (the default) detects it. The configuration key is `protocol`.
        public let protocolPin: MCPProtocolPin

        public init(
            name: String,
            command: String,
            arguments: [String],
            environment: JSON,
            useShell: Bool = false,
            toolCallTimeout: TimeInterval? = nil,
            cwd: String? = nil,
            protocolPin: MCPProtocolPin = .auto
        ) {
            self.name = name
            self.command = command
            self.arguments = arguments
            self.environment = environment
            self.useShell = useShell
            self.toolCallTimeout = toolCallTimeout
            self.cwd = cwd
            self.protocolPin = protocolPin
        }

        enum CodingKeys: String, CodingKey {
            case name, command, arguments, environment, useShell, toolCallTimeout, cwd
            case protocolPin = "protocol"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            command = try c.decode(String.self, forKey: .command)
            arguments = try c.decode([String].self, forKey: .arguments)
            environment = try c.decode(JSON.self, forKey: .environment)
            useShell = try c.decodeIfPresent(Bool.self, forKey: .useShell) ?? false
            toolCallTimeout = try c.decodeIfPresent(TimeInterval.self, forKey: .toolCallTimeout)
            cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
            protocolPin = try c.decodeIfPresent(MCPProtocolPin.self, forKey: .protocolPin) ?? .auto
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(name, forKey: .name)
            try c.encode(command, forKey: .command)
            try c.encode(arguments, forKey: .arguments)
            try c.encode(environment, forKey: .environment)
            try c.encode(useShell, forKey: .useShell)
            try c.encodeIfPresent(toolCallTimeout, forKey: .toolCallTimeout)
            try c.encodeIfPresent(cwd, forKey: .cwd)
            try c.encode(protocolPin, forKey: .protocolPin)
        }
    }
    
    /// Configuration for remote MCP servers
    public struct RemoteServerConfig: Codable, Sendable {
        public let name: String
        public let url: String
        public let authType: String?
        public let authConfig: JSON?
        public let connectionTimeout: TimeInterval?
        public let requestTimeout: TimeInterval?
        public let maxRetries: Int?
        public let clientID: String?
        /// Per-server tool-call limit (seconds); falls back to root ``MCPConfig/toolCallTimeout`` then orchestrator default.
        public let toolCallTimeout: TimeInterval?
        /// Which protocol era to speak: `auto` (the default) detects it. The configuration key is `protocol`.
        public let protocolPin: MCPProtocolPin
        
        public init(
            name: String,
            url: String,
            authType: String? = nil,
            authConfig: JSON? = nil,
            connectionTimeout: TimeInterval? = nil,
            requestTimeout: TimeInterval? = nil,
            maxRetries: Int? = nil,
            clientID: String? = nil,
            toolCallTimeout: TimeInterval? = nil,
            protocolPin: MCPProtocolPin = .auto
        ) {
            self.name = name
            self.url = url
            self.authType = authType
            self.authConfig = authConfig
            self.connectionTimeout = connectionTimeout
            self.requestTimeout = requestTimeout
            self.maxRetries = maxRetries
            self.clientID = clientID
            self.toolCallTimeout = toolCallTimeout
            self.protocolPin = protocolPin
        }

        enum CodingKeys: String, CodingKey {
            case name, url, authType, authConfig, connectionTimeout, requestTimeout, maxRetries, clientID, toolCallTimeout
            case protocolPin = "protocol"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                name: try c.decode(String.self, forKey: .name),
                url: try c.decode(String.self, forKey: .url),
                authType: try c.decodeIfPresent(String.self, forKey: .authType),
                authConfig: try c.decodeIfPresent(JSON.self, forKey: .authConfig),
                connectionTimeout: try c.decodeIfPresent(TimeInterval.self, forKey: .connectionTimeout),
                requestTimeout: try c.decodeIfPresent(TimeInterval.self, forKey: .requestTimeout),
                maxRetries: try c.decodeIfPresent(Int.self, forKey: .maxRetries),
                clientID: try c.decodeIfPresent(String.self, forKey: .clientID),
                toolCallTimeout: try c.decodeIfPresent(TimeInterval.self, forKey: .toolCallTimeout),
                protocolPin: try c.decodeIfPresent(MCPProtocolPin.self, forKey: .protocolPin) ?? .auto)
        }
    }
    
    /// Configuration for PKCE OAuth authentication
    public struct PKCEOAuthConfig: Codable, Sendable {
        public let issuerURL: String
        public let clientId: String
        public let clientSecret: String?
        public let scope: String?
        public let redirectURI: String
        public let authorizationEndpoint: String?
        public let tokenEndpoint: String?
        public let useOpenIDConnectDiscovery: Bool
        /// Resource URI for RFC 8707 Resource Indicators (required for MCP clients)
        public let resourceURI: String?
        
        public init(
            issuerURL: String,
            clientId: String,
            clientSecret: String? = nil,
            scope: String? = nil,
            redirectURI: String,
            authorizationEndpoint: String? = nil,
            tokenEndpoint: String? = nil,
            useOpenIDConnectDiscovery: Bool = true,
            resourceURI: String? = nil
        ) {
            self.issuerURL = issuerURL
            self.clientId = clientId
            self.clientSecret = clientSecret
            self.scope = scope
            self.redirectURI = redirectURI
            self.authorizationEndpoint = authorizationEndpoint
            self.tokenEndpoint = tokenEndpoint
            self.useOpenIDConnectDiscovery = useOpenIDConnectDiscovery
            self.resourceURI = resourceURI
        }
    }
    
    /// Configuration for OAuth 2.0 Dynamic Client Registration
    public struct DynamicClientRegistrationConfig: Codable, Sendable {
        /// URL of the authorization server's registration endpoint
        public let registrationEndpoint: String
        
        /// Array of redirection URI strings for use in redirect-based flows
        public let redirectUris: [String]
        
        /// Name of the client to be presented to the end-user
        public let clientName: String?
        
        /// String containing a space-separated list of scope values
        public let scope: String?
        
        /// Initial access token for registration (if required by the server)
        public let initialAccessToken: String?
        
        /// Software statement for registration (if applicable)
        public let softwareStatement: String?
        
        /// Whether to use credential storage for persistence
        public let useCredentialStorage: Bool
        
        /// Timeout for registration requests
        public let requestTimeout: TimeInterval?
        
        /// Additional metadata fields
        public let additionalMetadata: [String: String]?
        
        public init(
            registrationEndpoint: String,
            redirectUris: [String],
            clientName: String? = nil,
            scope: String? = nil,
            initialAccessToken: String? = nil,
            softwareStatement: String? = nil,
            useCredentialStorage: Bool = true,
            requestTimeout: TimeInterval? = nil,
            additionalMetadata: [String: String]? = nil
        ) {
            self.registrationEndpoint = registrationEndpoint
            self.redirectUris = redirectUris
            self.clientName = clientName
            self.scope = scope
            self.initialAccessToken = initialAccessToken
            self.softwareStatement = softwareStatement
            self.useCredentialStorage = useCredentialStorage
            self.requestTimeout = requestTimeout
            self.additionalMetadata = additionalMetadata
        }
        
        /// Creates a Dynamic Client Registration configuration optimized for MCP clients
        /// - Parameters:
        ///   - registrationEndpoint: URL of the authorization server's registration endpoint
        ///   - redirectUris: Array of redirection URI strings
        ///   - clientName: Optional client name (defaults to "MCP Client")
        ///   - scope: Optional scope (defaults to "mcp")
        ///   - additionalMetadata: Optional additional metadata
        /// - Returns: Configuration optimized for MCP clients
        public static func mcpClientConfig(
            registrationEndpoint: String,
            redirectUris: [String],
            clientName: String? = nil,
            scope: String? = nil,
            additionalMetadata: [String: String]? = nil
        ) -> DynamicClientRegistrationConfig {
            var metadata = additionalMetadata ?? [:]
            metadata["mcp_client"] = "true"
            metadata["client_type"] = "native"
            
            return DynamicClientRegistrationConfig(
                registrationEndpoint: registrationEndpoint,
                redirectUris: redirectUris,
                clientName: clientName ?? "MCP Client",
                scope: scope ?? "mcp",
                additionalMetadata: metadata
            )
        }
    }
    
    public var serverBootCalls: [ServerBootCall] = []
    public var remoteServers: [RemoteServerConfig] = []
    public var globalEnvironment: JSON = .object([:])
    /// When set from JSON (see ``MCPConfigHelper``), bounds each MCP tool call duration for orchestrators that read ``MCPManager/toolCallTimeout``.
    public var toolCallTimeout: TimeInterval? = nil
    
    public init() {}
}

public struct MCPConfigHelper {
    
    public enum ConfigError: Error {
        case invalidMCPConfig
        /// A server's `protocol` isn't `auto`, `modern` or `legacy`.
        case invalidProtocol(server: String, value: String)
    }
    
    public static func parseMCPConfig(fileURL: URL) throws -> MCPConfig {
        let jsonData = try Data(contentsOf: fileURL)
        
        guard let json = try JSONSerialization.jsonObject(with: jsonData, options: []) as? [String: Any] else {
            throw ConfigError.invalidMCPConfig
        }
        
        var mcpConfig = MCPConfig()
        if let mcpServers = json["mcpServers"] as? [String: Any] {
            
            var serverBootCalls = [MCPConfig.ServerBootCall]()
            for (name, value) in mcpServers {
                guard let mcpServerConfig = value as? [String: Any] else {
                    continue
                }
                guard let command = mcpServerConfig["command"] as? String else {
                    continue
                }
                let arguments = mcpServerConfig["args"] as? [String] ?? []
                let environment = mcpServerConfig["env"] as? [String: Any] ?? [:]
                let envJson = (try? JSON(environment)) ?? .object([:])
                let useShell = mcpServerConfig["useShell"] as? Bool ?? false
                let cwd = mcpServerConfig["cwd"] as? String
                let perServerTimeout = Self.optionalTimeInterval(mcpServerConfig["toolCallTimeout"])
                    ?? Self.optionalTimeInterval(mcpServerConfig["timeout"])
                serverBootCalls.append(
                    MCPConfig.ServerBootCall(
                        name: name,
                        command: command,
                        arguments: arguments,
                        environment: envJson,
                        useShell: useShell,
                        toolCallTimeout: perServerTimeout,
                        cwd: cwd,
                        protocolPin: try protocolPin(in: mcpServerConfig, server: name)
                    )
                )
            }
            mcpConfig.serverBootCalls = serverBootCalls
        }
        
        if let globalEnvironment = json["globalEnv"] as? [String: Any] {
            mcpConfig.globalEnvironment = (try? JSON(globalEnvironment)) ?? .object([:])
        }
        
        mcpConfig.toolCallTimeout = Self.optionalTimeInterval(json["toolCallTimeout"])
            ?? Self.optionalTimeInterval(json["timeout"])
        
        // Parse remote servers configuration
        if let remoteServers = json["remoteServers"] as? [String: Any] {
            var remoteServerConfigs = [MCPConfig.RemoteServerConfig]()
            for (name, value) in remoteServers {
                guard let remoteServerConfig = value as? [String: Any] else {
                    continue
                }
                guard let url = remoteServerConfig["url"] as? String else {
                    continue
                }
                
                let authType = remoteServerConfig["authType"] as? String
                let authConfig = remoteServerConfig["authConfig"] as? [String: Any]
                let connectionTimeout = remoteServerConfig["connectionTimeout"] as? TimeInterval
                let requestTimeout = remoteServerConfig["requestTimeout"] as? TimeInterval
                let maxRetries = remoteServerConfig["maxRetries"] as? Int
                let clientID = remoteServerConfig["clientID"] as? String
                let toolCallTimeout = Self.optionalTimeInterval(remoteServerConfig["toolCallTimeout"])
                    ?? Self.optionalTimeInterval(remoteServerConfig["timeout"])
                
                let authConfigJson = authConfig != nil ? (try? JSON(authConfig!)) : nil
                
                remoteServerConfigs.append(MCPConfig.RemoteServerConfig(
                    name: name,
                    url: url,
                    authType: authType,
                    authConfig: authConfigJson,
                    connectionTimeout: connectionTimeout,
                    requestTimeout: requestTimeout,
                    maxRetries: maxRetries,
                    clientID: clientID,
                    toolCallTimeout: toolCallTimeout,
                    protocolPin: try protocolPin(in: remoteServerConfig, server: name)
                ))
            }
            mcpConfig.remoteServers = remoteServerConfigs
        }
        
        return mcpConfig
    }
    
    private static func protocolPin(in server: [String: Any], server name: String) throws -> MCPProtocolPin {
        guard let value = server["protocol"] else { return .auto }
        guard let pin = (value as? String).flatMap(MCPProtocolPin.init(rawValue:)) else {
            throw ConfigError.invalidProtocol(server: name, value: String(describing: value))
        }
        return pin
    }

    private static func optionalTimeInterval(_ value: Any?) -> TimeInterval? {
        guard let value else { return nil }
        if let d = value as? Double { return d }
        if let i = value as? Int { return TimeInterval(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }
    
    /// Creates a remote server configuration with Dynamic Client Registration authentication
    /// - Parameters:
    ///   - name: Name of the remote server
    ///   - url: URL of the remote MCP server
    ///   - registrationEndpoint: URL of the authorization server's registration endpoint
    ///   - redirectUris: Array of redirection URI strings
    ///   - clientName: Optional client name (defaults to "MCP Client")
    ///   - scope: Optional scope (defaults to "mcp")
    ///   - initialAccessToken: Optional initial access token for registration
    ///   - softwareStatement: Optional software statement for registration
    ///   - useCredentialStorage: Whether to use credential storage for persistence (defaults to true)
    ///   - connectionTimeout: Optional connection timeout
    ///   - requestTimeout: Optional request timeout
    ///   - maxRetries: Optional maximum number of retries
    ///   - clientID: Optional client ID for OAuth discovery (defaults to "swiftagentkit-mcp-client")
    /// - Returns: Remote server configuration with Dynamic Client Registration
    public static func createRemoteServerWithDynamicClientRegistration(
        name: String,
        url: String,
        registrationEndpoint: String,
        redirectUris: [String],
        clientName: String? = nil,
        scope: String? = nil,
        initialAccessToken: String? = nil,
        softwareStatement: String? = nil,
        useCredentialStorage: Bool = true,
        connectionTimeout: TimeInterval? = nil,
        requestTimeout: TimeInterval? = nil,
        maxRetries: Int? = nil,
        clientID: String? = nil,
        toolCallTimeout: TimeInterval? = nil,
        protocolPin: MCPProtocolPin = .auto
    ) -> MCPConfig.RemoteServerConfig {
        
        let dynamicClientRegConfig = MCPConfig.DynamicClientRegistrationConfig.mcpClientConfig(
            registrationEndpoint: registrationEndpoint,
            redirectUris: redirectUris,
            clientName: clientName,
            scope: scope
        )
        
        // Convert to JSON for auth config
        let authConfigDict: [String: Any] = [
            "useDynamicClientRegistration": true,
            "registrationEndpoint": dynamicClientRegConfig.registrationEndpoint,
            "redirectUris": dynamicClientRegConfig.redirectUris,
            "clientName": dynamicClientRegConfig.clientName ?? "MCP Client",
            "scope": dynamicClientRegConfig.scope ?? "mcp",
            "initialAccessToken": initialAccessToken ?? "",
            "softwareStatement": softwareStatement ?? "",
            "useCredentialStorage": useCredentialStorage,
            "requestTimeout": requestTimeout ?? 30.0
        ]
        
        let authConfig = try? JSON(authConfigDict)
        
        return MCPConfig.RemoteServerConfig(
            name: name,
            url: url,
            authType: "OAuth",
            authConfig: authConfig,
            connectionTimeout: connectionTimeout,
            requestTimeout: requestTimeout,
            maxRetries: maxRetries,
            clientID: clientID,
            toolCallTimeout: toolCallTimeout,
            protocolPin: protocolPin
        )
    }
    
    /// Creates a remote server configuration with Dynamic Client Registration from OAuth server metadata
    /// - Parameters:
    ///   - name: Name of the remote server
    ///   - url: URL of the remote MCP server
    ///   - serverMetadata: OAuth server metadata containing registration endpoint
    ///   - redirectUris: Array of redirection URI strings
    ///   - clientName: Optional client name (defaults to "MCP Client")
    ///   - scope: Optional scope (defaults to "mcp")
    ///   - initialAccessToken: Optional initial access token for registration
    ///   - useCredentialStorage: Whether to use credential storage for persistence (defaults to true)
    ///   - connectionTimeout: Optional connection timeout
    ///   - requestTimeout: Optional request timeout
    ///   - maxRetries: Optional maximum number of retries
    ///   - clientID: Optional client ID for OAuth discovery (defaults to "swiftagentkit-mcp-client")
    /// - Returns: Remote server configuration with Dynamic Client Registration, or nil if registration endpoint not available
    public static func createRemoteServerWithDynamicClientRegistrationFromMetadata(
        name: String,
        url: String,
        serverMetadata: OAuthServerMetadata,
        redirectUris: [String],
        clientName: String? = nil,
        scope: String? = nil,
        initialAccessToken: String? = nil,
        useCredentialStorage: Bool = true,
        connectionTimeout: TimeInterval? = nil,
        requestTimeout: TimeInterval? = nil,
        maxRetries: Int? = nil,
        clientID: String? = nil,
        toolCallTimeout: TimeInterval? = nil,
        protocolPin: MCPProtocolPin = .auto
    ) -> MCPConfig.RemoteServerConfig? {
        
        guard let registrationEndpoint = serverMetadata.registrationEndpoint else {
            return nil
        }
        
        return createRemoteServerWithDynamicClientRegistration(
            name: name,
            url: url,
            registrationEndpoint: registrationEndpoint,
            redirectUris: redirectUris,
            clientName: clientName,
            scope: scope,
            initialAccessToken: initialAccessToken,
            useCredentialStorage: useCredentialStorage,
            connectionTimeout: connectionTimeout,
            requestTimeout: requestTimeout,
            maxRetries: maxRetries,
            clientID: clientID,
            toolCallTimeout: toolCallTimeout,
            protocolPin: protocolPin
        )
    }
}
