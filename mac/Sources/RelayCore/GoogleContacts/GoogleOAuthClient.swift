import Foundation

/// What the Keychain keeps for the connected account.
public struct GoogleTokens: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    /// From the id_token's `email` claim; "" if Google didn't include one.
    public var email: String
    /// Space-separated scopes Google granted.
    public var scope: String

    public init(accessToken: String, refreshToken: String, expiresAt: Date, email: String, scope: String) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.email = email
        self.scope = scope
    }

    /// Refresh a little before Google's expiry so a request never races it.
    public func needsRefresh(now: Date) -> Bool { now.addingTimeInterval(120) >= expiresAt }
}

/// Google's OAuth 2.0 endpoints for an installed (desktop) app.
public struct GoogleOAuthClient: Sendable {
    public static let authorizationEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
    public static let tokenEndpoint = "https://oauth2.googleapis.com/token"
    public static let revokeEndpoint = "https://oauth2.googleapis.com/revoke"
    public static let contactsScope = "https://www.googleapis.com/auth/contacts"
    public static let scopes = "\(contactsScope) openid email"

    public let config: GoogleOAuthConfig
    let transport: GoogleHTTPTransport
    let now: @Sendable () -> Date

    public init(config: GoogleOAuthConfig, transport: GoogleHTTPTransport, now: @escaping @Sendable () -> Date = { Date() }) {
        self.config = config
        self.transport = transport
        self.now = now
    }

    /// The consent page URL: code flow, PKCE S256, offline access, consent prompt.
    public func authorizationURL(redirectURI: String, state: String, codeChallenge: String) throws -> URL {
        try GoogleHTTP.url(Self.authorizationEndpoint, query: [
            ("client_id", config.clientId),
            ("redirect_uri", redirectURI),
            ("response_type", "code"),
            ("scope", Self.scopes),
            ("state", state),
            ("code_challenge", codeChallenge),
            ("code_challenge_method", "S256"),
            ("access_type", "offline"),
            ("prompt", "consent"),
        ])
    }

    /// Trades the redirect's code for tokens.
    public func exchange(code: String, verifier: String, redirectURI: String) async throws -> GoogleTokens {
        let req = GoogleHTTP.formRequest(try GoogleHTTP.url(Self.tokenEndpoint), [
            ("code", code),
            ("client_id", config.clientId),
            ("client_secret", config.clientSecret),
            ("redirect_uri", redirectURI),
            ("grant_type", "authorization_code"),
            ("code_verifier", verifier),
        ])
        let r = try await post(req, context: "Google sign-in failed")
        guard let access = r.access_token, !access.isEmpty else {
            throw GoogleContactsError(kind: .badResponse, message: "Google's sign-in response had no access token.")
        }
        guard let refresh = r.refresh_token, !refresh.isEmpty else {
            throw GoogleContactsError(kind: .oauth, message: "Google didn't return a refresh token, so Relay can't stay connected. Click Connect to try again.")
        }
        let scope = r.scope ?? ""
        if !scope.isEmpty, !scope.split(separator: " ").contains(Substring(Self.contactsScope)) {
            // The grant is useless without contacts access; don't leave it live at Google.
            try? await revoke(token: refresh)
            throw GoogleContactsError(kind: .oauth,
                                      message: "Google didn't grant access to your contacts. Click Connect again and allow Relay to see and edit your contacts.")
        }
        return GoogleTokens(accessToken: access, refreshToken: refresh,
                            expiresAt: now().addingTimeInterval(r.expires_in ?? 3600),
                            email: r.id_token.flatMap(Self.email(fromIDToken:)) ?? "",
                            scope: scope)
    }

    /// A fresh access token. Google usually doesn't send a new refresh token
    /// or id_token here; the old ones are kept.
    public func refresh(_ tokens: GoogleTokens) async throws -> GoogleTokens {
        let req = GoogleHTTP.formRequest(try GoogleHTTP.url(Self.tokenEndpoint), [
            ("client_id", config.clientId),
            ("client_secret", config.clientSecret),
            ("grant_type", "refresh_token"),
            ("refresh_token", tokens.refreshToken),
        ])
        let r = try await post(req, context: "Google Contacts sign-in couldn't be renewed")
        guard let access = r.access_token, !access.isEmpty else {
            throw GoogleContactsError(kind: .badResponse, message: "Google's token refresh had no access token.")
        }
        var out = tokens
        out.accessToken = access
        out.expiresAt = now().addingTimeInterval(r.expires_in ?? 3600)
        if let rt = r.refresh_token, !rt.isEmpty { out.refreshToken = rt }
        if let email = r.id_token.flatMap(Self.email(fromIDToken:)), !email.isEmpty { out.email = email }
        if let scope = r.scope, !scope.isEmpty { out.scope = scope }
        return out
    }

    /// Revokes the grant (revoking the refresh token also kills its access
    /// tokens). A token Google already considers invalid counts as revoked.
    public func revoke(token: String) async throws {
        let req = GoogleHTTP.formRequest(try GoogleHTTP.url(Self.revokeEndpoint), [("token", token)])
        let (data, http) = try await transport.send(req)
        if (200..<300).contains(http.statusCode) { return }
        let err = GoogleHTTP.oauthError(data, status: http.statusCode, context: "Google didn't revoke Relay's access")
        if err.reason == "invalid_token" { return }
        throw err
    }

    /// The `email` claim of an id_token (JWT payload, base64url JSON). Not
    /// verified: it's only shown as "Connected as …".
    public static func email(fromIDToken jwt: String) -> String? {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let payload = GooglePKCE.decodeBase64URL(String(parts[1])),
              let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let email = obj["email"] as? String, !email.isEmpty else { return nil }
        return email
    }

    private struct TokenResponse: Decodable {
        var access_token: String?
        var expires_in: Double?
        var refresh_token: String?
        var scope: String?
        var id_token: String?
    }

    private func post(_ req: URLRequest, context: String) async throws -> TokenResponse {
        let (data, http) = try await transport.send(req)
        guard (200..<300).contains(http.statusCode) else {
            throw GoogleHTTP.oauthError(data, status: http.statusCode, context: context)
        }
        do {
            return try JSONDecoder().decode(TokenResponse.self, from: data)
        } catch {
            throw GoogleContactsError(kind: .badResponse, message: "\(context): Google's response couldn't be read (\(error.localizedDescription))")
        }
    }
}

/// Opens a URL in the default browser. The app passes
/// `{ NSWorkspace.shared.open($0) }`; tests and the lab pass fakes.
public typealias GoogleURLOpener = @MainActor @Sendable (URL) -> Bool

/// The whole browser sign-in: listener, consent page, redirect, token exchange.
public struct GoogleSignInFlow: Sendable {
    public static let defaultTimeout: TimeInterval = 300

    let client: GoogleOAuthClient
    let opener: GoogleURLOpener
    let timeout: TimeInterval

    public init(client: GoogleOAuthClient, opener: @escaping GoogleURLOpener, timeout: TimeInterval = GoogleSignInFlow.defaultTimeout) {
        self.client = client
        self.opener = opener
        self.timeout = timeout
    }

    /// Throws CancellationError when the calling task is cancelled.
    public func run() async throws -> GoogleTokens {
        let state = GooglePKCE.makeState()
        let verifier = GooglePKCE.makeVerifier()
        let listener = GoogleLoopbackListener(expectedState: state)
        defer { listener.cancel() }
        let port = try await listener.start()
        let redirectURI = "http://127.0.0.1:\(port)"
        let url = try client.authorizationURL(redirectURI: redirectURI, state: state,
                                              codeChallenge: GooglePKCE.challenge(for: verifier))
        let opened = await opener(url)
        guard opened else {
            throw GoogleContactsError(kind: .browser, message: "Relay couldn't open your web browser to sign in to Google.")
        }
        let timeout = self.timeout
        let code: String = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await listener.waitForCode() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                let mins = Int((timeout / 60).rounded())
                throw GoogleContactsError(kind: .timedOut, message: mins >= 1
                    ? "Google sign-in timed out after \(mins) minute\(mins == 1 ? "" : "s"). Click Connect to try again."
                    : "Google sign-in timed out. Click Connect to try again.")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
        try Task.checkCancellation()
        return try await client.exchange(code: code, verifier: verifier, redirectURI: redirectURI)
    }
}
