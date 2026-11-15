import CryptoKit
import Foundation
import Security

/// Trusts exactly one server certificate: the hub's self-signed certificate,
/// identified by the SHA-256 of its DER bytes (`relay-hub fingerprint`).
/// Anything else is refused, and the reason is kept so the UI can show it
/// instead of a bare "cancelled".
public final class PinnedTrustDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public let pin: String
    private let lock = NSLock()
    private var mismatch: String?

    public init(pin: String) {
        self.pin = Self.normalize(pin)
    }

    /// Lowercase hex, no separators ("AB:CD…" and "abcd…" both work).
    public static func normalize(_ s: String) -> String {
        String(s.lowercased().filter { $0.isHexDigit })
    }

    public static func fingerprint(_ cert: SecCertificate) -> String {
        let der = SecCertificateCopyData(cert) as Data
        return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    /// Why the last connection was refused, if it was.
    public var lastMismatch: String? {
        lock.lock(); defer { lock.unlock() }
        return mismatch
    }

    private func record(_ why: String?) {
        lock.lock(); mismatch = why; lock.unlock()
    }

    // Session-level challenges (data tasks)...
    public func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?)
    {
        evaluate(challenge)
    }

    // ...and task-level ones, which is where streaming (bytes) tasks send them.
    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?)
    {
        evaluate(challenge)
    }

    private func evaluate(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust
        else {
            return (.performDefaultHandling, nil)
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            record("The hub sent no certificate")
            return (.cancelAuthenticationChallenge, nil)
        }
        let got = Self.fingerprint(leaf)
        guard got == pin else {
            record("The hub's certificate doesn't match the one this copy of Relay trusts (got \(got.prefix(12))…, expected \(pin.prefix(12))…)")
            return (.cancelAuthenticationChallenge, nil)
        }
        record(nil)
        return (.useCredential, URLCredential(trust: trust))
    }
}

extension RelayConfig {
    /// A URLSession for this hub: pinned when a certificate fingerprint is
    /// configured, otherwise the system default trust.
    func makeSession(_ cfg: URLSessionConfiguration, delegate: PinnedTrustDelegate?) -> URLSession {
        if let delegate {
            return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        }
        return URLSession(configuration: cfg)
    }
}
