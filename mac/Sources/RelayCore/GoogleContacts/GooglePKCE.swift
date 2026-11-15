import CryptoKit
import Foundation

/// PKCE (RFC 7636) with the S256 method, plus the OAuth `state` value.
public enum GooglePKCE {
    /// 32 random bytes as base64url: 43 characters from the unreserved set.
    public static func makeVerifier() -> String { base64URL(randomBytes(32)) }

    /// BASE64URL(SHA256(ASCII(verifier))).
    public static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// Unguessable value tying the redirect to this sign-in (CSRF guard).
    public static func makeState() -> String { base64URL(randomBytes(24)) }

    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// base64url → bytes (padding optional). Nil when it isn't base64url.
    static func decodeBase64URL(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b.append("=") }
        return Data(base64Encoded: b)
    }

    private static func randomBytes(_ n: Int) -> Data {
        // SystemRandomNumberGenerator is a CSPRNG on Apple platforms.
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: .min ... .max, using: &g) })
    }
}
