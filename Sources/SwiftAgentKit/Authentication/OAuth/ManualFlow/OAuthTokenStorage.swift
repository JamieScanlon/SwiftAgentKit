// OAuth Token Storage Protocol and Types
// Defines the interface for storing and retrieving OAuth tokens

import Foundation

/// OAuth token and configuration storage
public struct OAuthTokenWithConfig: Codable, Sendable {
    public let token: OAuthToken
    public let tokenEndpoint: String
    public let clientId: String
    public let clientSecret: String?
    public let scope: String?
    /// The authorization server that issued the token and the client ID. `nil` for tokens stored before this was
    /// recorded.
    public let issuer: String?
    
    public init(
        token: OAuthToken, tokenEndpoint: String, clientId: String, clientSecret: String? = nil, scope: String? = nil,
        issuer: String? = nil
    ) {
        self.token = token
        self.tokenEndpoint = tokenEndpoint
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.scope = scope
        self.issuer = issuer
    }

    /// Whether these credentials belong to the authorization server with this issuer and token endpoint. Without a
    /// recorded issuer the token endpoint decides.
    public func isIssued(by issuer: String?, tokenEndpoint: String?) -> Bool {
        if let own = self.issuer, let issuer { return own == issuer }
        return self.tokenEndpoint == tokenEndpoint
    }
}

/// Token storage protocol for OAuth tokens
public protocol OAuthTokenStorage: Sendable {
    func storeToken(_ token: OAuthToken, for serverName: String) async throws
    func retrieveToken(for serverName: String) async throws -> OAuthToken?
    func removeToken(for serverName: String) async throws
    
    // New methods for storing token with configuration
    func storeTokenWithConfig(_ tokenWithConfig: OAuthTokenWithConfig, for serverName: String) async throws
    func retrieveTokenWithConfig(for serverName: String) async throws -> OAuthTokenWithConfig?
    
    // Method to clear all stored tokens
    func clearAllTokens() async throws
}
