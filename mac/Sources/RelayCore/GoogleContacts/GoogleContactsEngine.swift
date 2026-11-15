import Foundation

/// Owns one account's contacts off the main thread: syncs, mutations, the
/// disk cache. The service calls it one operation at a time (a serial
/// queue), so a full sync can never interleave with a create.
actor GoogleContactsEngine {
    struct Output: Sendable {
        var index: GoogleContactsIndex
        var lastSyncedAt: Date?
        /// The cache file couldn't be written (the change itself succeeded).
        var cacheError: String?
        /// Increases with every output, so the service never applies an older one.
        var version: UInt64
    }

    let tokens: GoogleTokenManager
    private let people: GooglePeopleClient
    private let cache: GoogleContactsCache
    private let email: String
    private let now: @Sendable () -> Date
    private var byResource: [String: GoogleContact] = [:]
    private var syncToken: String?
    private var lastSyncedAt: Date?
    /// Set on sign-out: late results are dropped and nothing is written.
    private var invalidated = false
    private var version: UInt64 = 0

    init(people: GooglePeopleClient, tokens: GoogleTokenManager, cache: GoogleContactsCache, email: String,
         now: @escaping @Sendable () -> Date) {
        self.people = people
        self.tokens = tokens
        self.cache = cache
        self.email = email
        self.now = now
    }

    /// The saved contacts for this account, if any. A cache from another
    /// account is ignored (the next sync replaces it).
    func loadCache() throws -> Output? {
        guard let file = try cache.load(), file.email == email else { return nil }
        byResource = Dictionary(file.contacts.map { ($0.resourceName, $0) }, uniquingKeysWith: { _, b in b })
        syncToken = file.syncToken
        lastSyncedAt = file.lastSyncedAt
        return output()
    }

    /// Incremental when there's a sync token, otherwise full. An expired
    /// token (410 / EXPIRED_SYNC_TOKEN) falls through to a full sync.
    func sync() async throws -> Output {
        if let token = syncToken {
            do {
                let r = try await people.list(syncToken: token)
                try checkValid()
                for rn in r.deleted { byResource[rn] = nil }
                for c in r.people { byResource[c.resourceName] = c }
                syncToken = r.nextSyncToken ?? syncToken
                return commit()
            } catch let e as GoogleContactsError where e.isExpiredSyncToken {
                syncToken = nil
            }
        }
        let r = try await people.list(syncToken: nil)
        try checkValid()
        byResource = Dictionary(r.people.map { ($0.resourceName, $0) }, uniquingKeysWith: { _, b in b })
        syncToken = r.nextSyncToken
        return commit()
    }

    func create(_ draft: GoogleContactDraft) async throws -> (GoogleContact, Output) {
        let c = try await people.create(draft)
        try checkValid()
        byResource[c.resourceName] = c
        return (c, commit(markSynced: false))
    }

    /// Adds the number unless the contact already has it. On an etag
    /// conflict, re-reads the contact once and tries again.
    func addPhone(_ number: String, label: GoogleContactPhoneLabel, to resourceName: String) async throws -> (GoogleContact, Output) {
        var contact: GoogleContact
        if let cached = byResource[resourceName] {
            contact = cached
        } else {
            contact = try await people.get(resourceName)
        }
        let phone = GoogleContactPhone(value: number, type: label.rawValue)
        var updated: GoogleContact
        do {
            updated = try await addIfMissing(phone, to: contact)
        } catch let e as GoogleContactsError where e.isEtagConflict {
            contact = try await people.get(resourceName)
            updated = try await addIfMissing(phone, to: contact)
        }
        try checkValid()
        byResource[updated.resourceName] = updated
        return (updated, commit(markSynced: false))
    }

    private func addIfMissing(_ phone: GoogleContactPhone, to contact: GoogleContact) async throws -> GoogleContact {
        if contact.hasNumber(key: phone.key) { return contact }
        let own = contact.phones.filter { $0.sourceType == "CONTACT" }
        return try await people.updatePhones(contact, phones: own + [phone])
    }

    /// Sign-out: forget everything and (optionally) delete the cache file.
    func invalidate(deleteCache: Bool) throws {
        invalidated = true
        byResource = [:]
        syncToken = nil
        if deleteCache { try cache.delete() }
    }

    func currentTokens() async -> GoogleTokens { await tokens.current }

    // MARK: -

    private func checkValid() throws {
        if invalidated { throw CancellationError() }
    }

    private func output() -> Output {
        version &+= 1
        return Output(index: GoogleContactsIndex(contacts: Array(byResource.values)), lastSyncedAt: lastSyncedAt,
                      cacheError: nil, version: version)
    }

    /// Builds the new index and writes the cache. A cache write failure
    /// doesn't undo the change (it's in Google already); it's reported in
    /// `cacheError` for the UI to show.
    private func commit(markSynced: Bool = true) -> Output {
        if markSynced { lastSyncedAt = now() }
        var out = output()
        do {
            try cache.save(GoogleContactsCacheFile(version: GoogleContactsCacheFile.currentVersion, email: email,
                                                   syncToken: syncToken, lastSyncedAt: lastSyncedAt,
                                                   contacts: out.index.contacts))
        } catch {
            out.cacheError = GoogleContactsError.describe(error)
        }
        return out
    }
}
