import Foundation

/// Anything that went wrong talking to Google or keeping the sign-in. The
/// `message` carries Google's own text when Google sent one, so the UI can
/// show exactly what happened (docs: CLAUDE.md, "no silent fallbacks").
public struct GoogleContactsError: LocalizedError, Equatable, Sendable {
    public enum Kind: String, Sendable, Equatable {
        /// No usable OAuth client in this build.
        case notConfigured
        /// The browser couldn't be opened, or the loopback listener couldn't start.
        case browser
        case timedOut
        /// The redirect's `state` didn't match the one Relay sent.
        case stateMismatch
        /// Google's OAuth endpoints refused (access_denied, invalid_grant, ...).
        case oauth
        /// A People API error response.
        case api
        /// Couldn't reach Google at all.
        case network
        /// Google answered with something Relay can't read.
        case badResponse
        case keychain
        case cache
        /// The call needs a connected account.
        case notSignedIn
        /// The input can't be saved (no number, no name).
        case invalidInput
    }

    public var kind: Kind
    public var message: String
    public var statusCode: Int?
    /// google.rpc status, e.g. "FAILED_PRECONDITION".
    public var googleStatus: String?
    /// google.rpc.ErrorInfo reason ("EXPIRED_SYNC_TOKEN") or the OAuth error code ("invalid_grant").
    public var reason: String?

    public init(kind: Kind, message: String, statusCode: Int? = nil, googleStatus: String? = nil, reason: String? = nil) {
        self.kind = kind
        self.message = message
        self.statusCode = statusCode
        self.googleStatus = googleStatus
        self.reason = reason
    }

    public var errorDescription: String? {
        if let statusCode { return "\(message) (HTTP \(statusCode))" }
        return message
    }

    /// The incremental sync token is too old: start over with a full sync.
    var isExpiredSyncToken: Bool {
        kind == .api && (statusCode == 410 || reason == "EXPIRED_SYNC_TOKEN")
    }

    /// updateContact refused because the contact changed since we read it.
    var isEtagConflict: Bool {
        kind == .api && !isExpiredSyncToken
            && (googleStatus == "FAILED_PRECONDITION" || statusCode == 409 || statusCode == 412)
    }

    /// The refresh token is dead (revoked, expired, password change).
    public var isRevokedSignIn: Bool { kind == .oauth && reason == "invalid_grant" }

    static func describe(_ error: Error) -> String {
        if let e = error as? GoogleContactsError { return e.errorDescription ?? e.message }
        return error.localizedDescription
    }
}
