import Foundation

/// Holds the current tokens and refreshes the access token before it expires.
actor GoogleTokenManager {
    private let client: GoogleOAuthClient
    private let store: GoogleTokenStoring
    private var tokens: GoogleTokens
    private var refreshing: Task<GoogleTokens, Error>?

    init(client: GoogleOAuthClient, store: GoogleTokenStoring, tokens: GoogleTokens) {
        self.client = client
        self.store = store
        self.tokens = tokens
    }

    var current: GoogleTokens { tokens }

    func accessToken() async throws -> String {
        if !tokens.needsRefresh(now: client.now()) { return tokens.accessToken }
        return try await refresh().accessToken
    }

    /// After a 401: the access token died early (revoked, clock skew).
    func forceRefresh() async throws -> String {
        try await refresh().accessToken
    }

    private func refresh() async throws -> GoogleTokens {
        if let refreshing { return try await refreshing.value }
        let client = self.client
        let old = tokens
        let task = Task { try await client.refresh(old) }
        refreshing = task
        defer { refreshing = nil }
        let fresh = try await task.value
        tokens = fresh
        do {
            try store.save(fresh)
        } catch {
            // The new access token still works for this run; the Keychain
            // problem must be visible, not swallowed.
            throw GoogleContactsError(kind: .keychain, message: "Google Contacts renewed its sign-in but couldn't save it: \(GoogleContactsError.describe(error))")
        }
        return fresh
    }
}

/// People API calls for the signed-in user. One instance per account.
struct GooglePeopleClient: Sendable {
    static let base = "https://people.googleapis.com/v1/"
    static let personFields = "names,phoneNumbers,emailAddresses,metadata"
    static let pageSize = 1000
    /// 25,000 contacts is Google's account limit; this only stops a broken
    /// server from paging forever.
    static let maxPages = 200

    let transport: GoogleHTTPTransport
    let tokens: GoogleTokenManager

    struct ListResult: Sendable {
        var people: [GoogleContact]
        /// resourceNames with `metadata.deleted` (incremental syncs only).
        var deleted: [String]
        var nextSyncToken: String?
    }

    /// Every page of `people/me/connections`. With `syncToken`, only what
    /// changed since then. Throws GoogleContactsError with
    /// `isExpiredSyncToken` when the token is too old.
    func list(syncToken: String?) async throws -> ListResult {
        var people: [GoogleContact] = []
        var deleted: [String] = []
        var pageToken: String?
        var seenTokens: Set<String> = []
        for _ in 0..<Self.maxPages {
            try Task.checkCancellation()
            var query: [(String, String)] = [
                ("personFields", Self.personFields),
                ("pageSize", String(Self.pageSize)),
                ("requestSyncToken", "true"),
            ]
            if let syncToken { query.append(("syncToken", syncToken)) }
            if let pageToken { query.append(("pageToken", pageToken)) }
            let url = try GoogleHTTP.url(Self.base + "people/me/connections", query: query)
            let data = try await send(context: "Couldn't load your Google contacts") { token in
                Self.request(url, method: "GET", token: token)
            }
            let page = try Self.decode(GoogleConnectionsPage.self, data, context: "Google's contact list")
            for p in page.connections ?? [] {
                if p.deleted {
                    if let rn = p.resourceName { deleted.append(rn) }
                } else if let c = p.contact() {
                    people.append(c)
                }
            }
            guard let next = page.nextPageToken, !next.isEmpty else {
                return ListResult(people: people, deleted: deleted, nextSyncToken: page.nextSyncToken)
            }
            guard seenTokens.insert(next).inserted else {
                throw GoogleContactsError(kind: .badResponse, message: "Google's contact list repeated a page (page token \(next)).")
            }
            pageToken = next
        }
        throw GoogleContactsError(kind: .badResponse, message: "Google's contact list didn't end after \(Self.maxPages) pages.")
    }

    func get(_ resourceName: String) async throws -> GoogleContact {
        let url = try GoogleHTTP.url(Self.base + (try Self.checked(resourceName)), query: [("personFields", Self.personFields)])
        let data = try await send(context: "Couldn't load the contact from Google") { token in
            Self.request(url, method: "GET", token: token)
        }
        return try Self.contact(from: data, context: "Google's contact")
    }

    func create(_ draft: GoogleContactDraft) async throws -> GoogleContact {
        var person: [String: Any] = [
            "names": [["givenName": draft.givenName, "familyName": draft.familyName]],
            "phoneNumbers": [["value": draft.number, "type": draft.label.rawValue]],
        ]
        if !draft.company.isEmpty { person["organizations"] = [["name": draft.company]] }
        let body = try JSONSerialization.data(withJSONObject: person, options: [.sortedKeys])
        let url = try GoogleHTTP.url(Self.base + "people:createContact", query: [("personFields", Self.personFields)])
        let data = try await send(context: "Couldn't save the contact to Google") { token in
            Self.request(url, method: "POST", token: token, body: body)
        }
        return try Self.contact(from: data, context: "Google's new contact")
    }

    /// Replaces the contact's own phone numbers (updatePersonFields=phoneNumbers).
    /// Throws with `isEtagConflict` when the contact changed since `contact.etag`.
    func updatePhones(_ contact: GoogleContact, phones: [GoogleContactPhone]) async throws -> GoogleContact {
        var person: [String: Any] = [
            "resourceName": contact.resourceName,
            "etag": contact.etag,
            "phoneNumbers": phones.map { p -> [String: Any] in
                var d: [String: Any] = ["value": p.value]
                if !p.type.isEmpty { d["type"] = p.type }
                return d
            },
        ]
        let contactSources = contact.sources.filter { $0.type == "CONTACT" }
        if !contactSources.isEmpty {
            person["metadata"] = ["sources": contactSources.map { ["type": $0.type, "id": $0.id, "etag": $0.etag] }]
        }
        let body = try JSONSerialization.data(withJSONObject: person, options: [.sortedKeys])
        let url = try GoogleHTTP.url(Self.base + (try Self.checked(contact.resourceName)) + ":updateContact", query: [
            ("updatePersonFields", "phoneNumbers"),
            ("personFields", Self.personFields),
        ])
        let data = try await send(context: "Couldn't add the number in Google Contacts") { token in
            Self.request(url, method: "PATCH", token: token, body: body)
        }
        return try Self.contact(from: data, context: "Google's updated contact")
    }

    // MARK: - Plumbing

    /// Sends with a bearer token; on 401 refreshes once and retries.
    private func send(context: String, _ build: (String) -> URLRequest) async throws -> Data {
        var token = try await tokens.accessToken()
        for attempt in 0..<2 {
            let (data, http) = try await transport.send(build(token))
            if (200..<300).contains(http.statusCode) { return data }
            if http.statusCode == 401, attempt == 0 {
                token = try await tokens.forceRefresh()
                continue
            }
            throw GoogleHTTP.apiError(data, status: http.statusCode, context: context)
        }
        throw GoogleContactsError(kind: .api, message: "\(context): Google kept refusing Relay's sign-in", statusCode: 401)
    }

    static func request(_ url: URL, method: String, token: String, body: Data? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        return req
    }

    /// resourceName goes into the URL path: only "people/<id>".
    static func checked(_ resourceName: String) throws -> String {
        let id = resourceName.hasPrefix("people/") ? resourceName.dropFirst("people/".count) : ""
        let ok = !id.isEmpty && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
        guard ok else { throw GoogleContactsError(kind: .invalidInput, message: "Not a Google contact id: \(resourceName)") }
        return resourceName
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data, context: String) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw GoogleContactsError(kind: .badResponse, message: "\(context) couldn't be read: \(error.localizedDescription)")
        }
    }

    static func contact(from data: Data, context: String) throws -> GoogleContact {
        guard let c = try decode(GooglePersonJSON.self, data, context: context).contact() else {
            throw GoogleContactsError(kind: .badResponse, message: "\(context) had no resourceName")
        }
        return c
    }
}
