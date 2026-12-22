import Foundation

public enum GoogleContactsState: Equatable, Sendable {
    /// No OAuth client in this build (or a broken one); the message says which.
    case notConfigured(String)
    case signedOut
    /// The consent page is open in the browser; waiting for the redirect.
    case signingIn
    /// `email` is "" if Google didn't share it.
    case connected(email: String)
    /// Can't work until the user connects again (failed sign-in, revoked
    /// access, unreadable Keychain item).
    case error(String)
}

/// Everything the Settings pane and the Add to Contacts sheet show.
public struct GoogleContactsSnapshot: Equatable, Sendable {
    /// Increases with every change.
    public var generation: UInt64
    public var state: GoogleContactsState
    /// Prebuilt contacts index (sorted list, number lookup, search).
    public var index: GoogleContactsIndex
    public var lastSyncedAt: Date?
    public var syncing: Bool
    /// The last sync/cache/sign-out problem while the state stays usable;
    /// nil after the next successful sync.
    public var error: String?

    public init(generation: UInt64, state: GoogleContactsState, index: GoogleContactsIndex,
                lastSyncedAt: Date?, syncing: Bool, error: String?) {
        self.generation = generation
        self.state = state
        self.index = index
        self.lastSyncedAt = lastSyncedAt
        self.syncing = syncing
        self.error = error
    }

    public var contacts: [GoogleContact] { index.contacts }
    public var count: Int { index.count }
    public var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    /// O(1): the index is compared by identity, not element by element.
    public static func == (a: GoogleContactsSnapshot, b: GoogleContactsSnapshot) -> Bool {
        a.generation == b.generation && a.state == b.state && a.index === b.index
            && a.lastSyncedAt == b.lastSyncedAt && a.syncing == b.syncing && a.error == b.error
    }
}

/// Google Contacts for Relay: sign-in (browser, loopback + PKCE), the
/// Keychain token, a cached copy of every contact (synced at most every 30
/// minutes, on sign-in and on Refresh) and saving new contacts/numbers.
///
/// Delivery follows the feeds' rules (FeedContracts.swift): `current` is
/// updated first; handlers run later on the main actor, never re-entrantly,
/// latest wins. All network, Keychain, disk, parsing and indexing work runs
/// off the main thread, one operation at a time.
@MainActor
public final class GoogleContactsService {
    /// Background syncs (launch, app activation, opening the sheet) happen at most this often.
    public static let backgroundSyncInterval: TimeInterval = 30 * 60

    public private(set) var current: GoogleContactsSnapshot

    private let config: Result<GoogleOAuthConfig, GoogleContactsError>
    private let transport: GoogleHTTPTransport
    private let tokenStore: GoogleTokenStoring
    private let cache: GoogleContactsCache
    private let opener: GoogleURLOpener
    private let now: @Sendable () -> Date
    private let signInTimeout: TimeInterval

    private var engine: GoogleContactsEngine?
    /// Bumped by sign-in/out; results from an older session are dropped.
    private var session: UInt64 = 0
    private var started = false
    private var signInTask: Task<Void, Never>?
    private var stateBeforeSignIn: GoogleContactsState = .signedOut
    private var syncTask: Task<Void, Never>?
    /// Identifies the sync in `syncTask` (a finished sync clears only its own slot).
    private var syncToken: UInt64 = 0
    private var lastSyncAttempt: Date?
    private var appliedVersion: UInt64 = 0
    private var opTail: Task<Void, Never>?
    private var handlers: [HandlerBox] = []
    private var delivered: UInt64 = 0
    private var deliveryScheduled = false

    /// - Parameters:
    ///   - opener: opens the consent page; the app passes `{ NSWorkspace.shared.open($0) }`.
    ///   - cacheURL: where the contacts cache lives (`GoogleContactsEnv.defaultCacheURL()`).
    public init(config: Result<GoogleOAuthConfig, GoogleContactsError>,
                transport: GoogleHTTPTransport,
                tokenStore: GoogleTokenStoring,
                cacheURL: URL,
                opener: @escaping GoogleURLOpener,
                signInTimeout: TimeInterval = GoogleSignInFlow.defaultTimeout,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.config = config
        self.transport = transport
        self.tokenStore = tokenStore
        self.cache = GoogleContactsCache(url: cacheURL)
        self.opener = opener
        self.signInTimeout = signInTimeout
        self.now = now
        let state: GoogleContactsState
        switch config {
        case .success: state = .signedOut
        case .failure(let e): state = .notConfigured(e.message)
        }
        current = GoogleContactsSnapshot(generation: 0, state: state, index: .empty, lastSyncedAt: nil, syncing: false, error: nil)
    }

    /// The app's instance: bundled/env OAuth client, real network, Keychain,
    /// cache in Application Support (or RELAY_DEV_DIR).
    public static func live(opener: @escaping GoogleURLOpener) -> GoogleContactsService {
        GoogleContactsService(config: GoogleOAuthConfig.load(), transport: URLSessionGoogleTransport(),
                              tokenStore: GoogleKeychainTokenStore(), cacheURL: GoogleContactsEnv.defaultCacheURL(),
                              opener: opener)
    }

    // MARK: - Lifecycle

    /// Reads the saved sign-in and cache, then syncs if the cache is older
    /// than 30 minutes. Call once at launch.
    public func start() {
        guard !started else { return }
        started = true
        guard case .success = config else { return }
        let store = tokenStore
        let session = self.session
        Task { [weak self] in
            // macOS may hold this call until someone answers a Keychain prompt.
            // A thread of its own, so nothing else waits for that.
            let loaded: Result<GoogleTokens?, Error> = await withCheckedContinuation { c in
                Thread.detachNewThread { c.resume(returning: Result { try store.load() }) }
            }
            guard let self, self.session == session else { return }
            switch loaded {
            case .success(nil):
                break
            case .success(let tokens?):
                self.connect(tokens, fresh: false)
            case .failure(let e):
                self.update { $0.state = .error(GoogleContactsError.describe(e)) }
            }
        }
    }

    /// Opens Google's consent page in the browser and waits (5 minutes at
    /// most) for the redirect. No-op unless signed out or in error.
    public func signIn() {
        guard case .success(let cfg) = config else { return }
        switch current.state {
        case .signingIn, .connected, .notConfigured: return
        case .signedOut, .error: break
        }
        stateBeforeSignIn = current.state
        session &+= 1
        let session = self.session
        update { $0.state = .signingIn; $0.error = nil }
        let flow = GoogleSignInFlow(client: GoogleOAuthClient(config: cfg, transport: transport, now: now),
                                    opener: opener, timeout: signInTimeout)
        let store = tokenStore
        let revoker = GoogleOAuthClient(config: cfg, transport: transport, now: now)
        // Google issued a grant we won't keep: take it back (best effort; the
        // reason the sign-in failed is what the user sees).
        func revokeOrphan(_ tokens: GoogleTokens) {
            Task.detached { try? await revoker.revoke(token: tokens.refreshToken) }
        }
        signInTask = Task { [weak self] in
            do {
                let tokens = try await flow.run()
                guard let self, self.session == session else { revokeOrphan(tokens); return }
                // Queued, so it lands after any earlier sign-out's Keychain delete.
                do {
                    try await self.enqueue { try store.save(tokens) }
                } catch {
                    revokeOrphan(tokens)
                    throw error
                }
                guard self.session == session else { revokeOrphan(tokens); return }
                self.signInTask = nil
                self.connect(tokens, fresh: true)
            } catch {
                guard let self, self.session == session else { return }
                self.signInTask = nil
                // Back to where it started (signed out, or the old error), with
                // Google's text in `error`.
                let message = error is CancellationError ? nil : GoogleContactsError.describe(error)
                self.update {
                    $0.state = self.stateBeforeSignIn
                    $0.error = message
                }
            }
        }
    }

    public func cancelSignIn() {
        guard case .signingIn = current.state else { return }
        session &+= 1
        signInTask?.cancel()
        signInTask = nil
        update { $0.state = stateBeforeSignIn }
    }

    /// Forgets the account on this Mac (Keychain item, cache) and revokes
    /// Relay's access at Google. A failure is shown in `error`.
    public func signOut() {
        signInTask?.cancel()
        signInTask = nil
        syncTask?.cancel()
        syncTask = nil
        session &+= 1
        let session = self.session
        let oldEngine = engine
        engine = nil
        lastSyncAttempt = nil
        let signedOutState: GoogleContactsState
        let client: GoogleOAuthClient?
        switch config {
        case .success(let cfg):
            signedOutState = .signedOut
            client = GoogleOAuthClient(config: cfg, transport: transport, now: now)
        case .failure(let e):
            signedOutState = .notConfigured(e.message)
            client = nil
        }
        update {
            $0.state = signedOutState
            $0.index = .empty
            $0.lastSyncedAt = nil
            $0.syncing = false
            $0.error = nil
        }
        let store = tokenStore
        let cache = self.cache
        Task { [weak self] in
            guard let self else { return }
            // Local cleanup is queued so it can't race a later sign-in's save.
            let (problems, token) = (try? await self.enqueue { () async -> ([String], String?) in
                var problems: [String] = []
                var token: String?
                if let oldEngine {
                    token = await oldEngine.currentTokens().refreshToken
                } else {
                    do { token = try store.load()?.refreshToken } catch { problems.append(GoogleContactsError.describe(error)) }
                }
                do {
                    if let oldEngine { try await oldEngine.invalidate(deleteCache: true) } else { try cache.delete() }
                } catch { problems.append(GoogleContactsError.describe(error)) }
                do { try store.delete() } catch { problems.append(GoogleContactsError.describe(error)) }
                return (problems, token)
            }) ?? ([], nil)
            var all = problems
            if let token, let client {
                do {
                    try await Task.detached { try await client.revoke(token: token) }.value
                } catch {
                    all.append("Signed out on this Mac, but Google didn't confirm removing Relay's access (\(GoogleContactsError.describe(error))). You can remove it at myaccount.google.com/permissions.")
                }
            }
            guard self.session == session, !all.isEmpty else { return }
            self.update { $0.error = all.joined(separator: "\n") }
        }
    }

    /// Explicit refresh (Settings button): syncs now unless a sync is running.
    public func refresh() { startSync() }

    /// Syncs if the last sync (or attempt) was 30+ minutes ago. Call on app
    /// activation or when the sheet opens; it never schedules anything itself.
    public func syncIfStale() {
        guard current.isConnected, syncTask == nil else { return }
        let last = [current.lastSyncedAt, lastSyncAttempt].compactMap { $0 }.max()
        if let last, now().timeIntervalSince(last) < Self.backgroundSyncInterval { return }
        startSync()
    }

    // MARK: - Contacts

    /// O(1) via `PhoneNumber.key`.
    public func contact(forNumber number: String) -> GoogleContact? {
        current.index.contact(forNumber: number)
    }

    /// For `PeopleIndex.build(contacts:conversations:)`, one entry per number.
    public var relayContacts: [Contact] { current.index.relayContacts }

    /// Names for unnamed participants (`PhoneNumber.key` → name).
    public var nameByNumberKey: [String: String] { current.index.nameByNumberKey }

    /// Off-main search over the cached contacts (empty query: everyone).
    public func search(_ query: String, limit: Int = 500) async -> [GoogleContact] {
        let index = current.index
        let task = Task.detached(priority: .userInitiated) { index.search(query, limit: limit) }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Creates a contact in Google Contacts. It's in `current` (and the
    /// cache) as soon as this returns.
    public func createContact(_ draft: GoogleContactDraft) async throws -> GoogleContact {
        let engine = try connectedEngine()
        let d = draft.trimmed()
        if let problem = d.problem { throw GoogleContactsError(kind: .invalidInput, message: problem) }
        let session = self.session
        do {
            let (contact, out) = try await enqueue { try await engine.create(d) }
            apply(out, session: session, synced: false)
            return contact
        } catch {
            noteMutationFailure(error, session: session)
            throw error
        }
    }

    public func createContact(givenName: String, familyName: String, company: String = "", number: String,
                              label: GoogleContactPhoneLabel = .mobile) async throws -> GoogleContact {
        try await createContact(GoogleContactDraft(givenName: givenName, familyName: familyName, company: company,
                                                   number: number, label: label))
    }

    /// Adds `number` to an existing contact (no-op if it already has it).
    /// Retries once after re-reading the contact if it changed meanwhile.
    @discardableResult
    public func addNumber(_ number: String, label: GoogleContactPhoneLabel = .mobile, to contact: GoogleContact) async throws -> GoogleContact {
        let engine = try connectedEngine()
        let n = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PhoneNumber.key(n).count >= 3 else { throw GoogleContactsError(kind: .invalidInput, message: "Enter a phone number.") }
        let session = self.session
        let rn = contact.resourceName
        do {
            let (updated, out) = try await enqueue { try await engine.addPhone(n, label: label, to: rn) }
            apply(out, session: session, synced: false)
            return updated
        } catch {
            noteMutationFailure(error, session: session)
            throw error
        }
    }

    // MARK: - Subscribing

    /// Never calls `onChange` synchronously; read `current` for the first render.
    public func subscribe(_ onChange: @escaping @MainActor @Sendable (GoogleContactsSnapshot) -> Void) -> FeedSubscription {
        let box = HandlerBox(onChange)
        handlers.append(box)
        return FeedSubscription { box.deactivate() }
    }

    // MARK: - Internals

    private func connectedEngine() throws -> GoogleContactsEngine {
        guard current.isConnected, let engine else {
            throw GoogleContactsError(kind: .notSignedIn, message: "Connect Google Contacts first.")
        }
        return engine
    }

    private func connect(_ tokens: GoogleTokens, fresh: Bool) {
        guard case .success(let cfg) = config else { return }
        session &+= 1
        let session = self.session
        let client = GoogleOAuthClient(config: cfg, transport: transport, now: now)
        let manager = GoogleTokenManager(client: client, store: tokenStore, tokens: tokens)
        let engine = GoogleContactsEngine(people: GooglePeopleClient(transport: transport, tokens: manager),
                                          tokens: manager, cache: cache, email: tokens.email, now: now)
        self.engine = engine
        // A new engine numbers its outputs from 1 again, and the old engine's
        // sync (if any) belongs to the old session: reset both, or results
        // from this connection are dropped as stale and Refresh stays a no-op.
        appliedVersion = 0
        syncTask?.cancel()
        syncTask = nil
        syncToken &+= 1
        lastSyncAttempt = nil
        update {
            $0.state = .connected(email: tokens.email)
            $0.index = .empty
            $0.lastSyncedAt = nil
            $0.syncing = false
            $0.error = nil
        }
        if fresh {
            startSync()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let loaded: Result<GoogleContactsEngine.Output?, Error>
            do {
                loaded = .success(try await self.enqueue { try await engine.loadCache() })
            } catch {
                loaded = .failure(error)
            }
            guard self.session == session else { return }
            switch loaded {
            case .success(let out?):
                self.apply(out, session: session, synced: false)
            case .success(nil):
                break
            case .failure(let e):
                self.update { $0.error = "\(GoogleContactsError.describe(e)). Downloading them again." }
                self.lastSyncAttempt = nil
            }
            self.syncIfStale()
        }
    }

    private func startSync() {
        guard current.isConnected, let engine, syncTask == nil else { return }
        lastSyncAttempt = now()
        let session = self.session
        syncToken &+= 1
        let token = syncToken
        update { $0.syncing = true }
        syncTask = Task { [weak self] in
            guard let self else { return }
            let result: Result<GoogleContactsEngine.Output, Error>
            do {
                result = .success(try await self.enqueue { try await engine.sync() })
            } catch {
                result = .failure(error)
            }
            // Clear the slot whenever it's still ours, even if the session moved
            // on, so a later sync can start.
            if self.syncToken == token { self.syncTask = nil }
            guard self.session == session else { return }
            switch result {
            case .success(let out):
                self.apply(out, session: session, synced: true)
            case .failure(let e):
                self.update { $0.syncing = false }
                if !(e is CancellationError) { self.noteFailure(e, session: session) }
            }
        }
    }

    private func apply(_ out: GoogleContactsEngine.Output, session: UInt64, synced: Bool) {
        guard session == self.session else { return }
        let fresh = out.version > appliedVersion
        if fresh { appliedVersion = out.version }
        update {
            if fresh {
                $0.index = out.index
                $0.lastSyncedAt = out.lastSyncedAt
            }
            if synced {
                $0.syncing = false
                $0.error = out.cacheError
            } else if let ce = out.cacheError {
                $0.error = ce
            }
        }
    }

    /// A failed save is the caller's to show (inline, with Google's text);
    /// only a dead sign-in changes the shared state.
    private func noteMutationFailure(_ error: Error, session: UInt64) {
        guard session == self.session, let e = error as? GoogleContactsError, e.isRevokedSignIn else { return }
        noteFailure(e, session: session)
    }

    /// Sync failures go to `error`; a dead refresh token puts the service in
    /// the error state (the user has to connect again).
    private func noteFailure(_ error: Error, session: UInt64) {
        guard session == self.session, !(error is CancellationError) else { return }
        let message = GoogleContactsError.describe(error)
        if let e = error as? GoogleContactsError, e.isRevokedSignIn {
            update {
                $0.state = .error("\(message). Connect Google Contacts again.")
                $0.syncing = false
            }
        } else if let e = error as? GoogleContactsError, e.kind == .invalidInput {
            return
        } else {
            update { $0.error = message }
        }
    }

    /// Runs `op` off the main thread after every earlier operation finished
    /// (Google asks for sequential mutations; syncs and saves never interleave).
    private func enqueue<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) async throws -> T {
        let prev = opTail
        let task = Task.detached(priority: .userInitiated) { () async throws -> T in
            await prev?.value
            try Task.checkCancellation()
            return try await op()
        }
        opTail = Task.detached { _ = try? await task.value }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func update(_ change: (inout GoogleContactsSnapshot) -> Void) {
        var s = current
        change(&s)
        s.generation = current.generation &+ 1
        current = s
        scheduleDelivery()
    }

    private func scheduleDelivery() {
        guard !deliveryScheduled else { return }
        deliveryScheduled = true
        Task { @MainActor [weak self] in self?.deliver() }
    }

    private func deliver() {
        deliveryScheduled = false
        handlers.removeAll { !$0.isActive }
        let snap = current
        guard snap.generation != delivered else { return }
        delivered = snap.generation
        for h in handlers where h.isActive { h.handler(snap) }
    }

    private final class HandlerBox: @unchecked Sendable {
        let handler: @MainActor @Sendable (GoogleContactsSnapshot) -> Void
        private let lock = NSLock()
        private var active = true

        init(_ handler: @escaping @MainActor @Sendable (GoogleContactsSnapshot) -> Void) { self.handler = handler }

        var isActive: Bool {
            lock.lock(); defer { lock.unlock() }
            return active
        }

        func deactivate() {
            lock.lock(); active = false; lock.unlock()
        }
    }
}
