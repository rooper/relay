import Foundation

/// Every request to Google goes through this seam. The app uses
/// `URLSessionGoogleTransport`; tests and the lab use stubs, so nothing they
/// run ever reaches the network.
public protocol GoogleHTTPTransport: Sendable {
    /// Any HTTP status comes back as a response (callers check it). Throws
    /// only for transport failures and cancellation.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// The real transport: an ephemeral session (no cookies, no cache).
public final class URLSessionGoogleTransport: GoogleHTTPTransport {
    private let session: URLSession

    public init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 120
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpShouldSetCookies = false
        session = URLSession(configuration: cfg)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, resp) = try await session.data(for: request)
            guard let http = resp as? HTTPURLResponse else {
                throw GoogleContactsError(kind: .badResponse, message: "Google sent a non-HTTP response")
            }
            return (data, http)
        } catch let err as URLError {
            if err.code == .cancelled { throw CancellationError() }
            throw GoogleContactsError(kind: .network, message: "Can't reach Google: \(err.localizedDescription)")
        }
    }
}

public enum GoogleHTTP {
    static func url(_ string: String) throws -> URL {
        guard let url = URL(string: string) else {
            throw GoogleContactsError(kind: .badResponse, message: "Invalid Google URL: \(string)")
        }
        return url
    }

    static func url(_ base: String, query: [(String, String)]) throws -> URL {
        guard var comps = URLComponents(string: base) else {
            throw GoogleContactsError(kind: .badResponse, message: "Invalid Google URL: \(base)")
        }
        if !query.isEmpty {
            comps.percentEncodedQuery = query.map { "\(escape($0.0))=\(escape($0.1))" }.joined(separator: "&")
        }
        guard let url = comps.url else {
            throw GoogleContactsError(kind: .badResponse, message: "Invalid Google URL: \(base)")
        }
        return url
    }

    /// RFC 3986 unreserved characters stay; everything else is %-escaped
    /// (form bodies and query strings).
    public static func escape(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        // `alphanumerics` includes non-ASCII letters; escape those too.
        return s.unicodeScalars.map { u -> String in
            if u.isASCII, allowed.contains(u) { return String(u) }
            return String(u).utf8.map { String(format: "%%%02X", $0) }.joined()
        }.joined()
    }

    static func formBody(_ fields: [(String, String)]) -> Data {
        Data(fields.map { "\(escape($0.0))=\(escape($0.1))" }.joined(separator: "&").utf8)
    }

    /// Decodes an `application/x-www-form-urlencoded` body (fake server, tests).
    public static func parseForm(_ data: Data?) -> [String: String] {
        guard let data, let s = String(data: data, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for pair in s.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            let key = (kv.first ?? "").replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            let value = (kv.count > 1 ? kv[1] : "").replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            out[key] = value
        }
        return out
    }

    static func formRequest(_ url: URL, _ fields: [(String, String)]) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formBody(fields)
        return req
    }

    /// People API error body: `{"error":{"code":400,"message":"…","status":"FAILED_PRECONDITION",
    /// "details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"EXPIRED_SYNC_TOKEN"}]}}`.
    static func apiError(_ data: Data, status: Int, context: String) -> GoogleContactsError {
        struct Detail: Decodable { var reason: String? }
        struct Inner: Decodable {
            var message: String?
            var status: String?
            var details: [Detail]?
        }
        struct Body: Decodable { var error: Inner? }
        if let body = try? JSONDecoder().decode(Body.self, from: data), let inner = body.error {
            let text = (inner.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return GoogleContactsError(
                kind: .api,
                message: "\(context): \(text.isEmpty ? (inner.status ?? HTTPURLResponse.localizedString(forStatusCode: status)) : text)",
                statusCode: status, googleStatus: inner.status,
                reason: inner.details?.compactMap(\.reason).first)
        }
        return GoogleContactsError(kind: .api, message: "\(context): \(plainText(data, status: status))", statusCode: status)
    }

    /// OAuth endpoint error body: `{"error":"invalid_grant","error_description":"Bad Request"}`.
    static func oauthError(_ data: Data, status: Int, context: String) -> GoogleContactsError {
        struct Body: Decodable {
            var error: String?
            var error_description: String?
        }
        if let body = try? JSONDecoder().decode(Body.self, from: data), let code = body.error, !code.isEmpty {
            let desc = (body.error_description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let text = desc.isEmpty ? code : "\(desc) (\(code))"
            return GoogleContactsError(kind: .oauth, message: "\(context): \(text)", statusCode: status, reason: code)
        }
        return GoogleContactsError(kind: .oauth, message: "\(context): \(plainText(data, status: status))", statusCode: status)
    }

    static func plainText(_ data: Data, status: Int) -> String {
        if let s = String(data: data.prefix(500), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        return HTTPURLResponse.localizedString(forStatusCode: status)
    }
}
