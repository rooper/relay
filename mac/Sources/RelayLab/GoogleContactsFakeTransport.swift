import Foundation
import RelayCore

/// An in-memory stand-in for Google's token endpoint and the People API, for
/// unit tests and lab scenarios. Never used by the app; it never touches the
/// network. Synthetic contacts only (555 numbers, example.com emails).
public final class GoogleContactsFakeTransport: GoogleHTTPTransport, @unchecked Sendable {
    public struct Recorded: Sendable {
        public var method: String
        public var url: URL
        public var body: Data?
        public var authorization: String?
    }

    private struct Stored {
        var contact: GoogleContact
        var company: String
        var modifiedVersion: Int
        var deleted: Bool
    }

    private let lock = NSLock()
    public let email: String
    private var _latency: TimeInterval = 0
    private var _grantedScope = GoogleOAuthClient.scopes
    private var _expiredSyncTokenResponses = 0
    private var _expiredSyncTokenStatus = 400
    private var _etagConflicts = 0
    private var _refreshRevoked = false
    private var _createFailure: (status: Int, googleStatus: String, message: String)?
    private var _failures: (path: String, status: Int, googleStatus: String, message: String, times: Int)?
    private var people: [String: Stored] = [:]
    private var order: [String] = []
    private var version = 1
    private var nextId = 1
    private var issued: Set<String> = []
    private var accessCounter = 0
    private var _revoked: [String] = []
    private var _requests: [Recorded] = []

    public init(email: String = "lab@example.com") {
        self.email = email
    }

    // MARK: Knobs

    /// Delay before each answer (simulates the network, off the caller's thread).
    public var latency: TimeInterval {
        get { lock.withLock { _latency } }
        set { lock.withLock { _latency = newValue } }
    }

    /// The `scope` the token endpoint reports as granted.
    public var grantedScope: String {
        get { lock.withLock { _grantedScope } }
        set { lock.withLock { _grantedScope = newValue } }
    }

    /// The next N incremental syncs fail as expired. `status` 410 (old
    /// behaviour) or 400 with ErrorInfo reason EXPIRED_SYNC_TOKEN.
    public func expireSyncTokens(times: Int = 1, status: Int = 400) {
        lock.withLock {
            _expiredSyncTokenResponses = times
            _expiredSyncTokenStatus = status
        }
    }

    /// The next N updateContact calls fail with FAILED_PRECONDITION, as if
    /// the contact had been edited elsewhere (its etag moves on).
    public func conflictNextUpdates(_ n: Int) { lock.withLock { _etagConflicts = n } }

    /// Refresh requests answer invalid_grant (revoked in Google Account settings).
    public var refreshRevoked: Bool {
        get { lock.withLock { _refreshRevoked } }
        set { lock.withLock { _refreshRevoked = newValue } }
    }

    /// Makes createContact fail with this Google error (nil: succeed).
    public func failCreates(status: Int, googleStatus: String, message: String) {
        lock.withLock { _createFailure = (status, googleStatus, message) }
    }

    public func clearCreateFailure() { lock.withLock { _createFailure = nil } }

    /// The next `times` People API requests whose URL contains `path` fail
    /// with this Google error (`times: 0` clears it).
    public func failRequests(pathContaining path: String, status: Int, googleStatus: String, message: String, times: Int = 1) {
        lock.withLock { _failures = times > 0 ? (path, status, googleStatus, message, times) : nil }
    }

    /// Access tokens stop working (the next People call gets a 401).
    public func invalidateAccessTokens() { lock.withLock { issued.removeAll() } }

    // MARK: Inspection

    public var requests: [Recorded] { lock.withLock { _requests } }
    public var revokedTokens: [String] { lock.withLock { _revoked } }
    public var contactCount: Int { lock.withLock { people.values.filter { !$0.deleted }.count } }

    public func requests(pathContaining s: String) -> [Recorded] {
        requests.filter { $0.url.absoluteString.contains(s) }
    }

    public func storedContact(_ resourceName: String) -> GoogleContact? {
        lock.withLock {
            guard let s = people[resourceName], !s.deleted else { return nil }
            return s.contact
        }
    }

    // MARK: Data

    /// Tokens as if the user had signed in already (valid access token).
    public func signedInTokens(expiresIn: TimeInterval = 3600, now: Date = Date()) -> GoogleTokens {
        lock.withLock {
            accessCounter += 1
            let access = "fake-access-\(accessCounter)"
            issued.insert(access)
            return GoogleTokens(accessToken: access, refreshToken: "fake-refresh-1",
                                expiresAt: now.addingTimeInterval(expiresIn), email: email, scope: _grantedScope)
        }
    }

    /// `count` deterministic synthetic contacts. Some have two numbers, some
    /// an email, a few no name.
    public func seed(count: Int) {
        lock.withLock {
            for i in 0..<count {
                let first = Self.firstNames[i % Self.firstNames.count]
                let last = Self.lastNames[(i / Self.firstNames.count) % Self.lastNames.count]
                let nameless = i % 97 == 96
                var phones = [Self.phone(i, type: "mobile")]
                if i % 17 == 3 { phones.append(Self.phone(500_000 + i, type: "home")) }
                let emails = i % 5 == 0 ? ["\(first.lowercased()).\(last.lowercased())\(i)@example.com"] : []
                insertLocked(given: nameless ? "" : first, family: nameless ? "" : "\(last)\(i >= 400 ? " \(i)" : "")",
                             company: "", phones: phones, emails: emails)
            }
        }
    }

    /// Adds one contact (as if created on the phone). Returns it.
    @discardableResult
    public func addContact(given: String, family: String = "", number: String, type: String = "mobile",
                           emails: [String] = []) -> GoogleContact {
        lock.withLock {
            insertLocked(given: given, family: family, company: "",
                         phones: [GoogleContactPhone(value: number, canonicalForm: Self.canonical(number), type: type,
                                                     formattedType: type.capitalized)],
                         emails: emails)
        }
    }

    /// Renames a contact (as if edited on the phone).
    public func rename(_ resourceName: String, given: String, family: String) {
        lock.withLock {
            guard var s = people[resourceName], !s.deleted else { return }
            version += 1
            s.contact.givenName = given
            s.contact.familyName = family
            s.contact.displayName = [given, family].filter { !$0.isEmpty }.joined(separator: " ")
            s.contact.etag = "%etag-\(resourceName)-\(version)"
            s.modifiedVersion = version
            people[resourceName] = s
        }
    }

    public func delete(_ resourceName: String) {
        lock.withLock {
            guard var s = people[resourceName], !s.deleted else { return }
            version += 1
            s.deleted = true
            s.modifiedVersion = version
            people[resourceName] = s
        }
    }

    /// resourceNames of live contacts, in creation order.
    public var resourceNames: [String] {
        lock.withLock { order.filter { people[$0]?.deleted == false } }
    }

    // MARK: Transport

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let delay = latency
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        try Task.checkCancellation()
        guard let url = request.url else {
            throw GoogleContactsError(kind: .badResponse, message: "fake: request without URL")
        }
        let (status, body) = handle(request, url: url)
        guard let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                         headerFields: ["Content-Type": "application/json; charset=utf-8"]) else {
            throw GoogleContactsError(kind: .badResponse, message: "fake: couldn't build a response")
        }
        return (body, resp)
    }

    private func handle(_ req: URLRequest, url: URL) -> (Int, Data) {
        lock.withLock {
            _requests.append(Recorded(method: req.httpMethod ?? "GET", url: url, body: req.httpBody,
                                      authorization: req.value(forHTTPHeaderField: "Authorization")))
            let host = url.host ?? ""
            if host == "oauth2.googleapis.com" {
                let form = GoogleHTTP.parseForm(req.httpBody)
                if url.path == "/token" { return tokenLocked(form) }
                if url.path == "/revoke" {
                    _revoked.append(form["token"] ?? "")
                    issued.removeAll()
                    return (200, Data("{}".utf8))
                }
            }
            guard host == "people.googleapis.com" else {
                return Self.apiError(404, "NOT_FOUND", "fake: unknown host \(host)")
            }
            let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
            guard auth.hasPrefix("Bearer "), issued.contains(String(auth.dropFirst(7))) else {
                return Self.apiError(401, "UNAUTHENTICATED", "Request had invalid authentication credentials. Expected OAuth 2 access token, login cookie or other valid authentication credential.")
            }
            if let f = _failures, url.absoluteString.contains(f.path) {
                _failures = f.times > 1 ? (f.path, f.status, f.googleStatus, f.message, f.times - 1) : nil
                return Self.apiError(f.status, f.googleStatus, f.message)
            }
            var query: [String: String] = [:]
            for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { query[item.name] = item.value ?? "" }
            let path = url.path
            let method = req.httpMethod ?? "GET"
            if path == "/v1/people/me/connections", method == "GET" { return listLocked(query) }
            if path == "/v1/people:createContact", method == "POST" { return createLocked(req.httpBody) }
            if path.hasPrefix("/v1/people/"), path.hasSuffix(":updateContact"), method == "PATCH" {
                let rn = String(path.dropFirst("/v1/".count).dropLast(":updateContact".count))
                return updateLocked(rn, body: req.httpBody, query: query)
            }
            if path.hasPrefix("/v1/people/"), method == "GET" {
                let rn = String(path.dropFirst("/v1/".count))
                guard let s = people[rn], !s.deleted else { return Self.apiError(404, "NOT_FOUND", "Requested entity was not found.") }
                return (200, Self.json(Self.personJSON(s.contact, deleted: false)))
            }
            return Self.apiError(404, "NOT_FOUND", "fake: no route for \(method) \(path)")
        }
    }

    private func tokenLocked(_ form: [String: String]) -> (Int, Data) {
        guard !(form["client_id"] ?? "").isEmpty, !(form["client_secret"] ?? "").isEmpty else {
            return Self.oauthError("invalid_client", "The OAuth client was not found.")
        }
        switch form["grant_type"] ?? "" {
        case "authorization_code":
            guard let code = form["code"], !code.isEmpty, !(form["redirect_uri"] ?? "").isEmpty else {
                return Self.oauthError("invalid_request", "Missing required parameter: code")
            }
            guard !(form["code_verifier"] ?? "").isEmpty else {
                return Self.oauthError("invalid_grant", "Missing code verifier.")
            }
            if code == "bad-code" { return Self.oauthError("invalid_grant", "Malformed auth code.") }
            accessCounter += 1
            let access = "fake-access-\(accessCounter)"
            issued.insert(access)
            return (200, Self.json([
                "access_token": access, "expires_in": 3599, "refresh_token": "fake-refresh-1",
                "scope": _grantedScope, "token_type": "Bearer", "id_token": Self.idToken(email: email),
            ]))
        case "refresh_token":
            let rt = form["refresh_token"] ?? ""
            if _refreshRevoked || _revoked.contains(rt) || rt.isEmpty {
                return Self.oauthError("invalid_grant", "Token has been expired or revoked.")
            }
            accessCounter += 1
            let access = "fake-access-\(accessCounter)"
            issued.insert(access)
            return (200, Self.json(["access_token": access, "expires_in": 3599, "scope": _grantedScope, "token_type": "Bearer"]))
        default:
            return Self.oauthError("unsupported_grant_type", "Invalid grant_type: \(form["grant_type"] ?? "")")
        }
    }

    private func listLocked(_ q: [String: String]) -> (Int, Data) {
        guard q["personFields"]?.isEmpty == false else {
            return Self.apiError(400, "INVALID_ARGUMENT", "personFields mask is required. Please specify one or more valid paths.")
        }
        let pageSize = min(1000, max(1, Int(q["pageSize"] ?? "") ?? 100))
        var since: Int?
        if let st = q["syncToken"] {
            if _expiredSyncTokenResponses > 0 {
                _expiredSyncTokenResponses -= 1
                if _expiredSyncTokenStatus == 410 {
                    return Self.apiError(410, "GONE", "Sync token is expired. Clear local cache and retry call without the sync token.")
                }
                return Self.apiError(400, "FAILED_PRECONDITION", "Sync token is expired. Clear local cache and retry call without the sync token.",
                                     reason: "EXPIRED_SYNC_TOKEN")
            }
            guard st.hasPrefix("fake-sync-"), let v = Int(st.dropFirst("fake-sync-".count)) else {
                return Self.apiError(400, "INVALID_ARGUMENT", "Sync token is invalid.")
            }
            since = v
        }
        let items = order.filter { rn in
            guard let s = people[rn] else { return false }
            if let since { return s.modifiedVersion > since }
            return !s.deleted
        }
        let offset = q["pageToken"].flatMap { Int($0.dropFirst("page-".count)) } ?? 0
        let end = min(items.count, offset + pageSize)
        let slice = offset < end ? Array(items[offset..<end]) : []
        var body: [String: Any] = [
            "connections": slice.compactMap { rn in people[rn].map { Self.personJSON($0.contact, deleted: $0.deleted) } },
            "totalItems": items.count,
        ]
        if end < items.count {
            body["nextPageToken"] = "page-\(end)"
        } else if q["requestSyncToken"] == "true" {
            body["nextSyncToken"] = "fake-sync-\(version)"
        }
        return (200, Self.json(body))
    }

    private func createLocked(_ body: Data?) -> (Int, Data) {
        if let f = _createFailure { return Self.apiError(f.status, f.googleStatus, f.message) }
        guard let body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return Self.apiError(400, "INVALID_ARGUMENT", "Invalid JSON payload received.")
        }
        let name = (obj["names"] as? [[String: Any]])?.first
        let phones = ((obj["phoneNumbers"] as? [[String: Any]]) ?? []).compactMap { p -> GoogleContactPhone? in
            guard let v = p["value"] as? String else { return nil }
            let t = p["type"] as? String ?? ""
            return GoogleContactPhone(value: v, canonicalForm: Self.canonical(v), type: t, formattedType: t.capitalized)
        }
        let company = ((obj["organizations"] as? [[String: Any]])?.first?["name"] as? String) ?? ""
        let c = insertLocked(given: name?["givenName"] as? String ?? "", family: name?["familyName"] as? String ?? "",
                             company: company, phones: phones, emails: [])
        return (200, Self.json(Self.personJSON(c, deleted: false)))
    }

    private func updateLocked(_ rn: String, body: Data?, query: [String: String]) -> (Int, Data) {
        guard query["updatePersonFields"] == "phoneNumbers" else {
            return Self.apiError(400, "INVALID_ARGUMENT", "updatePersonFields mask is required.")
        }
        guard var s = people[rn], !s.deleted else { return Self.apiError(404, "NOT_FOUND", "Requested entity was not found.") }
        guard let body, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return Self.apiError(400, "INVALID_ARGUMENT", "Invalid JSON payload received.")
        }
        let conflictMessage = "Request person.etag is different than the current person.etag. Clear local cache and get the latest person."
        if _etagConflicts > 0 {
            _etagConflicts -= 1
            version += 1
            s.contact.etag = "%etag-\(rn)-\(version)"
            s.modifiedVersion = version
            people[rn] = s
            return Self.apiError(400, "FAILED_PRECONDITION", conflictMessage)
        }
        guard (obj["etag"] as? String) == s.contact.etag else { return Self.apiError(400, "FAILED_PRECONDITION", conflictMessage) }
        let phones = ((obj["phoneNumbers"] as? [[String: Any]]) ?? []).compactMap { p -> GoogleContactPhone? in
            guard let v = p["value"] as? String else { return nil }
            let t = p["type"] as? String ?? ""
            return GoogleContactPhone(value: v, canonicalForm: Self.canonical(v), type: t, formattedType: t.capitalized)
        }
        version += 1
        s.contact.phones = phones
        s.contact.etag = "%etag-\(rn)-\(version)"
        s.modifiedVersion = version
        people[rn] = s
        return (200, Self.json(Self.personJSON(s.contact, deleted: false)))
    }

    @discardableResult
    private func insertLocked(given: String, family: String, company: String, phones: [GoogleContactPhone], emails: [String]) -> GoogleContact {
        version += 1
        let id = nextId
        nextId += 1
        let rn = "people/c\(id)"
        let c = GoogleContact(resourceName: rn, etag: "%etag-\(rn)-\(version)", givenName: given, familyName: family,
                              displayName: [given, family].filter { !$0.isEmpty }.joined(separator: " "),
                              phones: phones, emails: emails,
                              sources: [GoogleContactSource(type: "CONTACT", id: String(id, radix: 16), etag: "#src-\(id)")])
        people[rn] = Stored(contact: c, company: company, modifiedVersion: version, deleted: false)
        order.append(rn)
        return c
    }

    // MARK: JSON

    static let firstNames = ["Ann", "Ben", "Cara", "Dev", "Eli", "Fay", "Gus", "Hana", "Ivo", "Jun", "Kai", "Lena",
                             "Moe", "Nia", "Oz", "Pia", "Quin", "Rae", "Sol", "Tia", "Uma", "Vic", "Wren", "Xia",
                             "Yuri", "Zoë", "Ángel", "Søren"]
    static let lastNames = ["Fake", "Sample", "Tester", "Demo", "Mock", "Lab", "Fixture", "Stub", "Dummy", "Proxy",
                            "Example", "Placeholder", "Synthetic", "Ersatz"]

    static func phone(_ i: Int, type: String) -> GoogleContactPhone {
        let n = 1_000_000 + i % 9_000_000
        let digits = String(format: "%07d", n)
        let value = "(555) \(digits.prefix(3))-\(digits.suffix(4))"
        return GoogleContactPhone(value: value, canonicalForm: "+1555\(digits)", type: type, formattedType: type.capitalized)
    }

    /// Naive E.164 for NANP numbers, like Google's canonicalForm.
    static func canonical(_ s: String) -> String {
        let d = s.filter { $0.isASCII && $0.isNumber }
        if d.count == 10 { return "+1" + d }
        if d.count == 11, d.hasPrefix("1") { return "+" + d }
        return s.hasPrefix("+") ? "+" + d : ""
    }

    static func personJSON(_ c: GoogleContact, deleted: Bool) -> [String: Any] {
        var meta: [String: Any] = [
            "sources": c.sources.map { ["type": $0.type, "id": $0.id, "etag": $0.etag] },
            "objectType": "PERSON",
        ]
        if deleted {
            meta["deleted"] = true
            return ["resourceName": c.resourceName, "etag": c.etag, "metadata": meta]
        }
        var d: [String: Any] = ["resourceName": c.resourceName, "etag": c.etag, "metadata": meta]
        if !c.name.isEmpty {
            d["names"] = [["metadata": ["primary": true, "source": ["type": "CONTACT"]],
                           "displayName": c.name, "givenName": c.givenName, "familyName": c.familyName]]
        }
        if !c.phones.isEmpty {
            d["phoneNumbers"] = c.phones.map { p -> [String: Any] in
                ["metadata": ["source": ["type": p.sourceType]], "value": p.value, "canonicalForm": p.canonicalForm,
                 "type": p.type, "formattedType": p.formattedType]
            }
        }
        if !c.emails.isEmpty {
            d["emailAddresses"] = c.emails.map { ["metadata": ["source": ["type": "CONTACT"]], "value": $0, "type": "home"] }
        }
        return d
    }

    /// An unsigned id_token carrying `email` (Relay only reads the claims).
    public static func idToken(email: String) -> String {
        let header = GooglePKCE.base64URL(Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8))
        let payload = (try? JSONSerialization.data(withJSONObject: [
            "iss": "https://accounts.google.com", "email": email, "email_verified": true, "sub": "1234567890",
        ], options: [.sortedKeys])) ?? Data()
        return "\(header).\(GooglePKCE.base64URL(payload)).fake-signature"
    }

    static func json(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    static func apiError(_ status: Int, _ googleStatus: String, _ message: String, reason: String? = nil) -> (Int, Data) {
        var err: [String: Any] = ["code": status, "message": message, "status": googleStatus]
        if let reason {
            err["details"] = [["@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": reason, "domain": "people.googleapis.com"]]
        }
        return (status, json(["error": err]))
    }

    static func oauthError(_ code: String, _ description: String) -> (Int, Data) {
        (400, json(["error": code, "error_description": description]))
    }
}

/// Plays the browser in tests and the lab: instead of opening the consent
/// page, it sends the redirect straight to Relay's loopback listener
/// (127.0.0.1 only; nothing leaves the machine).
public enum GoogleContactsFakeBrowser {
    public enum Behavior: Sendable {
        /// Redirects with `?code=…&state=<the right state>`.
        case approve(code: String)
        /// Redirects with `?error=access_denied`.
        case deny
        /// Redirects with a different state (CSRF check).
        case wrongState
        /// Does nothing (the user never finishes; tests timeouts/cancel).
        case ignore
    }

    /// An opener that records the URL and performs `behavior`.
    public static func opener(_ behavior: Behavior, after delay: TimeInterval = 0.05,
                              opened: (@Sendable (URL) -> Void)? = nil) -> GoogleURLOpener {
        return { url in
            opened?(url)
            var q: [String: String] = [:]
            for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { q[item.name] = item.value ?? "" }
            guard let redirect = q["redirect_uri"], let state = q["state"] else { return true }
            let target: String
            switch behavior {
            case .approve(let code): target = "\(redirect)/?state=\(GoogleHTTP.escape(state))&code=\(GoogleHTTP.escape(code))&scope=contacts"
            case .deny: target = "\(redirect)/?state=\(GoogleHTTP.escape(state))&error=access_denied"
            case .wrongState: target = "\(redirect)/?state=forged&code=stolen"
            case .ignore: return true
            }
            guard let targetURL = URL(string: target), targetURL.host == "127.0.0.1" else { return true }
            Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                let session = URLSession(configuration: .ephemeral)
                _ = try? await session.data(from: targetURL)
                session.invalidateAndCancel()
            }
            return true
        }
    }
}
