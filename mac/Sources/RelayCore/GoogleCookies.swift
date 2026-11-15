import Foundation

/// The Google sign-in cookies the hub needs for Google-account pairing.
public enum GoogleCookies {
    /// Same set the hub requires. OSID belongs to messages.google.com, the
    /// rest to .google.com.
    public static let required = ["SID", "HSID", "SSID", "APISID", "SAPISID", "OSID"]

    /// Picks the cookies to send, or nil until all required ones exist.
    public static func pick(_ cookies: [HTTPCookie]) -> [String: String]? {
        var out: [String: String] = [:]
        var osid: String?
        for c in cookies {
            let domain = c.domain.lowercased()
            if c.name == "OSID" {
                if domain == "messages.google.com" || domain == ".messages.google.com" { osid = c.value }
                continue
            }
            if domain == ".google.com" || domain == "google.com" { out[c.name] = c.value }
        }
        guard let osid, !osid.isEmpty else { return nil }
        out["OSID"] = osid
        for name in required where (out[name] ?? "").isEmpty { return nil }
        return out
    }
}
