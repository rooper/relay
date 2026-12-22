import Foundation

/// Keeps the local store in step with the hub: holds the event stream open,
/// runs the sync loop on `hello`/`seq`, reconnects with backoff, and exposes
/// the hub's status and our link state for the UI.
@MainActor
public final class SyncEngine: ObservableObject {
    public enum Link: Equatable, Sendable {
        case connecting
        case live
        case unreachable(String)
    }

    @Published public private(set) var link: Link = .connecting { didSet { changed(.session) } }
    @Published public private(set) var hubStatus: HubStatus? { didSet { changed(.session) } }
    /// Why syncing keeps failing; nil after the next successful sync. One
    /// failure is retried quietly: it's set after `syncFailuresShown` in a row.
    @Published public private(set) var syncError: String? { didSet { changed(.session) } }
    /// conversationId -> participantId -> expiry
    @Published public private(set) var typing: [String: [String: Date]] = [:] { didSet { changed(.typing) } }
    @Published public private(set) var lastSyncedAt: Date? { didSet { changed(.session) } }

    /// v2 feeds (SessionFeed, TypingFeed) listen here instead of to objectWillChange.
    private let changeHandlers = FeedHandlers<FeedSourceChange>()

    /// Calls `onChange` on main after the link, hub status, sync error, last
    /// sync time (`.session`) or the typing map (`.typing`) changed.
    public func observeChanges(_ onChange: @escaping @MainActor @Sendable (FeedSourceChange) -> Void) -> FeedSubscription {
        changeHandlers.add(onChange)
    }

    private func changed(_ change: FeedSourceChange) {
        changeHandlers.notify(change)
    }

    public let api: APIClient
    public let store: LocalStore
    /// Called on the main actor with messages that were new to the local store.
    public var onInserted: (([Message]) -> Void)?
    /// Called on the main actor when someone reacted to one of your messages.
    public var onReactions: (([LocalStore.ReactionEvent]) -> Void)?

    private var runTask: Task<Void, Never>?
    private var syncing = false
    private var syncAgain = false
    private var openedThisAttempt = false
    static let syncFailuresShown = 4
    /// How long the hub must stay away before it's `.unreachable` (sleep,
    /// Wi-Fi and VPN changes recover well within this).
    static let unreachableAfter: TimeInterval = 45
    private var downSince: Date?
    private var syncFailures = 0
    private var syncRetry: Task<Void, Never>?

    private func markOpened() { openedThisAttempt = true }

    public init(api: APIClient, store: LocalStore) {
        self.api = api
        self.store = store
    }

    public func start() {
        guard runTask == nil else { return }
        runTask = Task { [weak self] in await self?.runLoop() }
    }

    public func stop() {
        runTask?.cancel()
        runTask = nil
        syncRetry?.cancel()
        syncRetry = nil
    }

    /// The Mac woke up or the network changed: don't wait for the old
    /// connection to time out or the backoff to end.
    public func reconnectNow() {
        guard runTask != nil else { return }
        stop()
        start()
    }

    /// Updates hub status immediately (e.g. after an action) without waiting for an event.
    public func refreshStatus() async {
        do {
            hubStatus = try await api.status()
        } catch {
            triggerSync() // retries, and shows the error if it persists
        }
    }

    // MARK: Event stream

    private func runLoop() async {
        var backoff: UInt64 = 1
        while !Task.isCancelled {
            if case .unreachable = link {} else { link = .connecting }
            openedThisAttempt = false
            do {
                let conn = SSEConnection(api: api)
                try await conn.run(
                    onOpen: { [weak self] in
                        await self?.markOpened()
                    },
                    onEvent: { [weak self] ev in
                        await self?.handle(ev)
                    })
            } catch {
                if Task.isCancelled { return }
                let since = downSince ?? Date()
                downSince = since
                if Date().timeIntervalSince(since) >= Self.unreachableAfter {
                    link = .unreachable(error.localizedDescription)
                } else if link != .connecting {
                    link = .connecting
                }
            }
            if Task.isCancelled { return }
            if openedThisAttempt { backoff = 1 }
            try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
            backoff = min(backoff * 2, 30)
        }
    }

    func handle(_ ev: SSEEvent) {
        let dec = JSONCoding.decoder()
        let data = Data(ev.data.utf8)
        do {
            switch ev.event {
            case "hello":
                let hello = try dec.decode(HelloEvent.self, from: data)
                if let s = hello.status { hubStatus = s }
                link = .live
                downSince = nil
                Incidents.shared.retry()
                triggerSync()
            case "status":
                hubStatus = try dec.decode(HubStatus.self, from: data)
            case "seq":
                _ = try dec.decode(SeqEvent.self, from: data)
                triggerSync()
            case "typing":
                let t = try dec.decode(TypingEvent.self, from: data)
                applyTyping(t)
            default:
                break
            }
        } catch {
            Incidents.shared.report("Hub event didn't match the API contract", "\(ev.event): \(error)")
            triggerSync()
        }
    }

    private func applyTyping(_ t: TypingEvent) {
        var conv = typing[t.conversationId] ?? [:]
        if t.typing {
            let expiry = Date().addingTimeInterval(15)
            conv[t.participantId] = expiry
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_500_000_000)
                self?.pruneTyping()
            }
        } else {
            conv[t.participantId] = nil
        }
        typing[t.conversationId] = conv.isEmpty ? nil : conv
    }

    private func pruneTyping() {
        let now = Date()
        var next: [String: [String: Date]] = [:]
        for (cid, parts) in typing {
            let live = parts.filter { $0.value > now }
            if !live.isEmpty { next[cid] = live }
        }
        if next != typing { typing = next }
    }

    public func typingParticipants(in conversationId: String) -> [String] {
        let now = Date()
        return (typing[conversationId] ?? [:]).filter { $0.value > now }.map(\.key).sorted()
    }

    /// Local echo: when we receive a message from a participant, they've stopped typing.
    public func clearTyping(conversationId: String, participantId: String) {
        guard typing[conversationId]?[participantId] != nil else { return }
        typing[conversationId]?[participantId] = nil
        if typing[conversationId]?.isEmpty == true { typing[conversationId] = nil }
    }

    // MARK: Sync loop

    public func triggerSync() {
        if syncing { syncAgain = true; return }
        syncing = true
        Task { [weak self] in
            guard let self else { return }
            repeat {
                self.syncAgain = false
                do {
                    try await self.syncAll()
                    self.syncError = nil
                    self.syncFailures = 0
                    self.lastSyncedAt = Date()
                } catch {
                    self.syncFailed(error)
                }
            } while self.syncAgain
            self.syncing = false
        }
    }

    private func syncFailed(_ error: Error) {
        syncFailures += 1
        if syncFailures == Self.syncFailuresShown {
            Incidents.shared.report("Sync keeps failing", error.localizedDescription)
        }
        if syncFailures >= Self.syncFailuresShown { syncError = "Sync failed: \(error.localizedDescription)" }
        guard runTask != nil else { return }
        let wait = min(60, 2 << min(syncFailures, 5))
        syncRetry?.cancel()
        syncRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            if !Task.isCancelled { self?.triggerSync() }
        }
    }

    private func syncAll() async throws {
        let store = self.store
        var since = try await Task.detached { try store.syncSeq() }.value
        while true {
            let page = try await api.sync(since: since, limit: 1000)
            let result = try await Task.detached { try store.apply(page) }.value
            if !result.inserted.isEmpty {
                for m in result.inserted where !m.fromMe {
                    clearTyping(conversationId: m.conversationId, participantId: m.senderId)
                }
                onInserted?(result.inserted)
            }
            if !result.reactionsToMine.isEmpty { onReactions?(result.reactionsToMine) }
            if !page.more { break }
            guard result.next > since else {
                throw APIError(statusCode: nil, message: "Hub said more rows exist but its sync cursor did not advance past \(since)")
            }
            since = result.next
        }
    }
}

extension SyncEngine: SessionSource, TypingSource {}
