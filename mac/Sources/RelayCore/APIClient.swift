import Foundation

public struct RelayConfig: Equatable, Sendable {
    public var hubURL: URL
    public var token: String
    /// SHA-256 of the hub's TLS certificate (hex). Required for https hubs
    /// with a self-signed certificate; empty means system trust.
    public var certSHA256: String

    public init(hubURL: URL, token: String, certSHA256: String = "") {
        self.hubURL = hubURL
        self.token = token
        self.certSHA256 = PinnedTrustDelegate.normalize(certSHA256)
    }
}

/// A failed hub call. `message` is the hub's own `{"error": ...}` text when it
/// sent one, so the UI can show exactly what went wrong.
public struct APIError: LocalizedError, Sendable {
    public var statusCode: Int?
    public var message: String
    /// For incidents: what happened, without `message`.
    public var code: String

    public init(statusCode: Int?, message: String, code: String? = nil) {
        self.statusCode = statusCode
        self.message = message
        self.code = code ?? statusCode.map { "hub HTTP \($0)" } ?? "hub connection"
    }

    public var errorDescription: String? {
        if let statusCode { return "\(message) (HTTP \(statusCode))" }
        return message
    }
}

public final class APIClient: @unchecked Sendable {
    public let config: RelayConfig
    private let session: URLSession
    let pinning: PinnedTrustDelegate?

    public init(config: RelayConfig) {
        self.config = config
        pinning = config.certSHA256.isEmpty ? nil : PinnedTrustDelegate(pin: config.certSHA256)
        let cfg = URLSessionConfiguration.default
        // Seconds of silence before a request is abandoned. A connection that died
        // (sleep, Wi-Fi or VPN change) then fails fast and idempotent calls retry once.
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 600
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = config.makeSession(cfg, delegate: pinning)
    }

    /// A session for long-lived streams that shares this client's pinning.
    func makeStreamSession(_ cfg: URLSessionConfiguration) -> URLSession {
        config.makeSession(cfg, delegate: pinning)
    }

    /// Turns a transport error into the message the UI shows.
    func unreachableMessage(_ err: URLError) -> String {
        if err.code == .cancelled, let why = pinning?.lastMismatch {
            return "Refusing to connect: \(why)"
        }
        return "Can't reach hub at \(config.hubURL.absoluteString): \(err.localizedDescription)"
    }

    // MARK: Request plumbing

    public func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var comps = URLComponents(url: config.hubURL, resolvingAgainstBaseURL: false)!
        let base = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.percentEncodedPath = base + path
        if !query.isEmpty { comps.queryItems = query }
        return comps.url!
    }

    public func authorizedRequest(_ url: URL, method: String = "GET") -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        return req
    }

    static func pathComponent(_ s: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// Transport failures worth one immediate retry on a fresh connection.
    static let retryableCodes: Set<URLError.Code> = [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                                                     .notConnectedToInternet, .secureConnectionFailed]

    private func perform(_ req: URLRequest, retryable: Bool = false) async throws -> (Data, HTTPURLResponse) {
        var data = Data()
        var resp: URLResponse?
        var attempt = 0
        while true {
            do {
                (data, resp) = try await session.data(for: req)
                break
            } catch let err as URLError {
                if retryable, attempt == 0, Self.retryableCodes.contains(err.code) {
                    attempt += 1
                    continue
                }
                throw APIError(statusCode: nil, message: unreachableMessage(err), code: "NSURLErrorDomain code \(err.errorCode)")
            }
        }
        guard let http = resp as? HTTPURLResponse else {
            throw APIError(statusCode: nil, message: "Hub sent a non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw APIError(statusCode: http.statusCode, message: Self.errorMessage(from: data, status: http.statusCode))
        }
        return (data, http)
    }

    static func errorMessage(from data: Data, status: Int) -> String {
        struct ErrBody: Decodable { var error: String }
        if let body = try? JSONDecoder().decode(ErrBody.self, from: data), !body.error.isEmpty {
            return body.error
        }
        if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
        return HTTPURLResponse.localizedString(forStatusCode: status)
    }

    private func getJSON<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        let (data, _) = try await perform(authorizedRequest(url(path, query: query)), retryable: true)
        return try decode(T.self, data, path: path)
    }

    /// `retryable`: safe to repeat if the first attempt's fate is unknown.
    private func postJSON<T: Decodable>(_ path: String, body: [String: Any] = [:], retryable: Bool = false) async throws -> T {
        var req = authorizedRequest(url(path), method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await perform(req, retryable: retryable)
        return try decode(T.self, data, path: path)
    }

    /// Resends a message that failed (same tmp id, so the phone can spot a duplicate).
    public func retryMessage(id: String) async throws {
        let _: OK = try await postJSON("/v1/messages/\(Self.pathComponent(id))/retry")
    }

    /// Deletes a message on the phone (a failed send is just removed).
    public func deleteMessage(id: String) async throws {
        let _: OK = try await postJSON("/v1/messages/\(Self.pathComponent(id))/delete", retryable: true)
    }

    /// Conversation menu actions: mark_unread, pin, unpin, mute, unmute (Relay-only),
    /// archive, unarchive, delete, block (sent to the phone).
    public func conversationAction(id: String, action: String) async throws {
        let _: OK = try await postJSON("/v1/conversations/\(Self.pathComponent(id))/action", body: ["action": action], retryable: true)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data, path: String) throws -> T {
        do {
            return try JSONCoding.decoder().decode(T.self, from: data)
        } catch {
            throw APIError(statusCode: nil, message: "Hub response for \(path) didn't match the API contract: \(error)",
                           code: "response \(T.self): \(Incidents.code(error))")
        }
    }

    private struct OK: Decodable { var ok: Bool? }

    // MARK: Endpoints

    public func status() async throws -> HubStatus {
        try await getJSON("/v1/status")
    }

    public func sync(since: Int64, limit: Int = 1000) async throws -> SyncPage {
        try await getJSON("/v1/sync", query: [
            URLQueryItem(name: "since", value: String(since)),
            URLQueryItem(name: "limit", value: String(limit)),
        ])
    }

    public func send(conversationId: String, text: String, replyToId: String?) async throws -> SendResponse {
        var body: [String: Any] = ["conversation_id": conversationId, "text": text]
        if let replyToId, !replyToId.isEmpty { body["reply_to_id"] = replyToId }
        return try await postJSON("/v1/send", body: body)
    }

    public func sendMedia(conversationId: String, fileURL: URL, caption: String?) async throws -> SendResponse {
        let boundary = "relay-\(UUID().uuidString)"
        var req = authorizedRequest(url("/v1/send-media"), method: "POST")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 300
        let fileData = try Data(contentsOf: fileURL)
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("conversation_id", conversationId)
        if let caption, !caption.isEmpty { field("text", caption) }
        let filename = fileURL.lastPathComponent.replacingOccurrences(of: "\"", with: "")
        let mime = MimeTypes.mime(forExtension: fileURL.pathExtension)
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: \(mime)\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body
        let (data, _) = try await perform(req)
        return try decode(SendResponse.self, data, path: "/v1/send-media")
    }

    public func markRead(conversationId: String, messageId: String) async throws {
        let _: OK = try await postJSON("/v1/read", body: ["conversation_id": conversationId, "message_id": messageId], retryable: true)
    }

    public func react(messageId: String, emoji: String, action: String) async throws {
        let _: OK = try await postJSON("/v1/react", body: ["message_id": messageId, "emoji": emoji, "action": action])
    }

    public func typing(conversationId: String) async throws {
        let _: OK = try await postJSON("/v1/typing", body: ["conversation_id": conversationId])
    }

    /// Finds or creates the conversation with these numbers (one for a 1:1,
    /// several for a group). `name` names a new RCS group.
    public func createConversation(numbers: [String], name: String = "") async throws -> String {
        struct Resp: Decodable { var conversationId: String }
        var body: [String: Any] = ["numbers": numbers]
        if !name.isEmpty { body["name"] = name }
        let r: Resp = try await postJSON("/v1/conversations", body: body)
        return r.conversationId
    }

    /// The phone's address book as cached by the hub (refreshed at most daily).
    public func contacts() async throws -> ContactList {
        try await getJSON("/v1/contacts")
    }

    public func reportIncident(_ i: Incidents.Item) async throws {
        let _: OK = try await postJSON("/v1/incidents", body: ["kind": i.kind, "detail": i.detail, "version": i.version])
    }

    public func pairStart() async throws { let _: OK = try await postJSON("/v1/pair/start") }
    /// Google-account pairing with the cookies from the sign-in window.
    /// Returns the emoji to tap on the phone.
    public func pairGoogle(cookies: [String: String]) async throws -> String {
        struct R: Decodable { var emoji: String }
        let r: R = try await postJSON("/v1/pair/google", body: ["cookies": cookies])
        return r.emoji
    }
    public func pairCancel() async throws { let _: OK = try await postJSON("/v1/pair/cancel") }
    public func unpair() async throws { let _: OK = try await postJSON("/v1/unpair") }
    public func reclaim() async throws { let _: OK = try await postJSON("/v1/reclaim") }
    public func resync() async throws { let _: OK = try await postJSON("/v1/resync") }

    /// Raw bytes for a media or avatar path. Returns nil on 404 (no thumbnail / no photo).
    public func fetchBytes(path: String, query: [URLQueryItem] = []) async throws -> (Data, String?)? {
        var req = authorizedRequest(url(path, query: query))
        // The hub may first have to download the file from Google (or batch an
        // avatar request to the phone) before it sends a byte.
        req.timeoutInterval = 120
        do {
            let (data, http) = try await perform(req, retryable: true)
            return (data, http.value(forHTTPHeaderField: "Content-Type"))
        } catch let err as APIError where err.statusCode == 404 {
            return nil
        }
    }

    public static func mediaPath(messageId: String, index: Int) -> String {
        "/v1/media/\(pathComponent(messageId))/\(index)"
    }

    public static func avatarPath(participantId: String) -> String {
        "/v1/avatar/\(pathComponent(participantId))"
    }
}

public enum MimeTypes {
    public static func mime(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "heic": return "image/heic"
        case "webp": return "image/webp"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "3gp": return "video/3gpp"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "aac": return "audio/aac"
        case "amr": return "audio/amr"
        case "wav": return "audio/wav"
        case "pdf": return "application/pdf"
        case "vcf": return "text/vcard"
        case "txt": return "text/plain"
        default: return "application/octet-stream"
        }
    }

    public static func fileExtension(forMime mime: String) -> String {
        let m = mime.lowercased().split(separator: ";").first.map(String.init) ?? mime
        switch m {
        case "image/jpeg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/heic", "image/heif": return "heic"
        case "image/webp": return "webp"
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/3gpp": return "3gp"
        case "audio/mp4", "audio/m4a", "audio/x-m4a": return "m4a"
        case "audio/mpeg": return "mp3"
        case "audio/aac": return "aac"
        case "audio/amr": return "amr"
        case "audio/wav", "audio/x-wav": return "wav"
        case "application/pdf": return "pdf"
        case "text/vcard", "text/x-vcard": return "vcf"
        case "text/plain": return "txt"
        default: return "bin"
        }
    }
}
