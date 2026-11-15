import Foundation
import GRDB

/// A live window onto one conversation's newest messages (v1 ThreadModel),
/// with the DB read, ThreadLayout, row mapping, dedupe and update
/// classification all on a background queue.
@MainActor
public final class ThreadFeed: ThreadFeeding {
    public nonisolated static let pageSize = 300

    public let conversationId: String
    public private(set) var current: ThreadSnapshot?
    /// Messages in the window (grows with loadEarlier / ensureLoaded).
    public private(set) var limit: Int

    private let store: LocalStore
    private let handlers = FeedHandlers<ThreadSnapshot>()
    private let pipe = FeedPipe<ThreadSnapshot>()
    private let builder: ThreadBuilder
    private var cancellable: AnyDatabaseCancellable?
    private var namesSubscription: FeedSubscription?
    private var epoch = 0
    /// GRDB ends an observation at its first error: restart it after this
    /// long (doubling to 30 s) while the error stays in the snapshot.
    private var retryDelay: TimeInterval = 1

    /// `names`: contact names for unnamed participants (Google Contacts); the
    /// snapshot is rebuilt whenever they change.
    public init(store: LocalStore, conversationId: String, limit: Int = ThreadFeed.pageSize, names: FeedNames? = nil) {
        self.store = store
        self.conversationId = conversationId
        self.limit = max(1, limit)
        let builder = ThreadBuilder(conversationId: conversationId, pipe: pipe, names: names)
        self.builder = builder
        pipe.onDeliver = { [weak self] snapshot in self?.apply(snapshot) }
        namesSubscription = names?.observe { builder.queue.async { builder.renamed() } }
        observe()
    }

    public func subscribe(_ onChange: @escaping @MainActor @Sendable (ThreadSnapshot) -> Void) -> FeedSubscription {
        handlers.add(onChange)
    }

    /// Build and delivery timings (lab, diagnostics).
    public var stats: FeedStats { pipe.currentStats }

    public func loadEarlier() {
        guard current?.hasEarlier == true else { return }
        limit += Self.pageSize
        observe()
    }

    /// v1 ThreadModel.ensureLoaded: when the message isn't in the window, grow
    /// it to the messages since then plus 50. The lookup runs off main.
    public func ensureLoaded(messageId: String) {
        let builder = self.builder
        let store = self.store
        let cid = conversationId
        builder.queue.async { [weak self] in
            if builder.windowContains(messageId) { return }
            let result = Result { try store.messagesSince(messageId: messageId, conversationId: cid) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch result {
                    case .success(let needed):
                        if needed + 20 > self.limit {
                            self.limit = needed + 50
                            self.observe()
                        }
                    case .failure(let error):
                        // Show it, then re-read: nothing else would clear it while the
                        // thread itself is healthy (only a write re-runs the observation).
                        builder.queue.async { builder.fail(error) }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                            MainActor.assumeIsolated { self?.observe() }
                        }
                    }
                }
            }
        }
    }

    private func observe() {
        epoch += 1
        let epoch = self.epoch
        let builder = self.builder
        builder.setActiveEpoch(epoch)
        let cid = conversationId
        let lim = limit
        let observation = ValueObservation.tracking { db in
            let t0 = FeedClockTime.now()
            let raw = ThreadBuilder.Raw(thread: try LocalStore.fetchThread(db, conversationId: cid, limit: lim),
                                        conversation: try LocalStore.fetchConversation(db, id: cid))
            return ThreadBuilder.Fetched(raw: raw, ms: FeedClockTime.ms(since: t0))
        }
        cancellable?.cancel()
        cancellable = observation.start(
            in: store.writer,
            scheduling: .async(onQueue: builder.queue),
            onError: { [weak self] error in
                builder.queue.async { builder.fail(error, epoch: epoch) }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.restartAfterError(epoch: epoch) } }
            },
            onChange: { fetched in builder.receive(fetched, epoch: epoch) })
    }

    private func restartAfterError(epoch failed: Int) {
        guard failed == epoch else { return }   // already replaced (loadEarlier / ensureLoaded)
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.epoch == failed else { return }
                self.observe()
            }
        }
    }

    private func apply(_ snapshot: ThreadSnapshot) {
        if snapshot.error == nil { retryDelay = 1 }
        current = snapshot
        handlers.notify(snapshot)
    }
}

@MainActor
public final class ThreadFeedProvider: ThreadFeedProviding {
    private let store: LocalStore
    private let names: FeedNames?

    public init(store: LocalStore, names: FeedNames? = nil) {
        self.store = store
        self.names = names
    }

    public func threadFeed(conversationId: String) -> ThreadFeeding {
        ThreadFeed(store: store, conversationId: conversationId, names: names)
    }
}

/// Background half of ThreadFeed. Everything except `setActiveEpoch` runs on `queue`.
final class ThreadBuilder: @unchecked Sendable {
    struct Raw: Equatable, Sendable {
        var thread: LocalStore.Thread
        var conversation: Conversation?
    }

    struct Fetched: Sendable {
        var raw: Raw
        var ms: Double
    }

    let queue: DispatchQueue
    private let conversationId: String
    private let pipe: FeedPipe<ThreadSnapshot>
    private let names: FeedNames?
    private let lock = NSLock()
    private var activeEpoch = 0
    private var raw: Raw?
    private var rows: [ThreadRow] = []
    private var ids: Set<String> = []
    private var error: String?

    init(conversationId: String, pipe: FeedPipe<ThreadSnapshot>, names: FeedNames? = nil) {
        self.conversationId = conversationId
        self.pipe = pipe
        self.names = names
        queue = DispatchQueue(label: "relay.feed.thread", qos: .userInitiated)
    }

    func setActiveEpoch(_ e: Int) {
        lock.lock()
        activeEpoch = e
        lock.unlock()
    }

    private func isActive(_ e: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return e == activeEpoch
    }

    func windowContains(_ messageId: String) -> Bool { ids.contains(messageId) }

    func receive(_ fetched: Fetched, epoch: Int) {
        // Values from an observation replaced by loadEarlier/ensureLoaded are stale.
        guard isActive(epoch) else { return }
        let t0 = FeedClockTime.now()
        if fetched.raw == raw && error == nil {
            pipe.recordBuild(ms: fetched.ms)
            return
        }
        raw = fetched.raw
        error = nil
        rows = Self.rows(fetched.raw, names: names?.current ?? [:])
        ids = Set(fetched.raw.thread.messages.map(\.id))
        pipe.recordBuild(ms: fetched.ms + FeedClockTime.ms(since: t0))
        publish()
    }

    /// The contact names changed: rebuild the rows from the last read.
    func renamed() {
        guard let raw else { return }
        rows = Self.rows(raw, names: names?.current ?? [:])
        publish()
    }

    func fail(_ err: Error, epoch: Int? = nil) {
        if let epoch, !isActive(epoch) { return }
        error = "Couldn't read messages: \(err.localizedDescription)"
        publish()
    }

    private func publish() {
        let cid = conversationId
        let rows = self.rows
        let names = self.names?.current ?? [:]
        let conversation = raw?.conversation.map { FeedNames.apply($0, names) }
        let hasEarlier = raw?.thread.hasEarlier ?? false
        let error = self.error
        pipe.offer { base, generation in
            if let base, base.rows == rows, base.conversation == conversation, base.hasEarlier == hasEarlier, base.error == error {
                return nil
            }
            return ThreadSnapshot(conversationId: cid, generation: generation, conversation: conversation, rows: rows,
                                  hasEarlier: hasEarlier, reason: Self.classify(old: base?.rows, new: rows), error: error)
        }
    }

    /// ThreadLayout.items for the window, as contract rows.
    static func rows(_ raw: Raw, names: [String: String] = [:]) -> [ThreadRow] {
        let messages = names.isEmpty ? raw.thread.messages : raw.thread.messages.map { FeedNames.apply($0, names) }
        let items = ThreadLayout.items(for: messages, isGroup: raw.conversation?.isGroup ?? false)
        let replied = names.isEmpty ? raw.thread.repliedTo : raw.thread.repliedTo.mapValues { FeedNames.apply($0, names) }
        return items.map { item in
            switch item {
            case .timestamp(let id, let date):
                return ThreadRow(id: id, kind: .timestamp(date))
            case .info(let m):
                return ThreadRow(id: m.id, kind: .info(m))
            case .bubble(let m, let flags):
                let quoted = m.replyToId.isEmpty ? nil : replied[m.replyToId]
                return ThreadRow(id: m.id, kind: .bubble(m, flags, repliedTo: quoted))
            }
        }
    }

    /// Why the rows changed, relative to what the UI last applied (`old`).
    static func classify(old: [ThreadRow]?, new: [ThreadRow]) -> ThreadUpdateReason {
        guard let old else { return .initial }
        let o = old.filter(\.isMessage)
        let n = new.filter(\.isMessage)
        if o.isEmpty { return n.isEmpty ? .edit : .newer }
        let oIds = o.map(\.id)
        let nIds = n.map(\.id)
        // Rows whose flags legitimately change when the end of the thread changes:
        // the last message (tail/run) and the bubbles carrying the status line.
        var endRows = Set([oIds.last, nIds.last].compactMap { $0 })
        if let s = o.last(where: \.hasStatusLine)?.id { endRows.insert(s) }
        if let s = n.last(where: \.hasStatusLine)?.id { endRows.insert(s) }

        if oIds == nIds {
            for i in o.indices where o[i] != n[i] && !endRows.contains(oIds[i]) { return .edit }
            return o == n ? .edit : .newer   // only timestamps/conversation changed → edit
        }
        // An older page above: the old messages are the new list's tail, unchanged.
        if nIds.count > oIds.count, nIds.suffix(oIds.count).elementsEqual(oIds) {
            let offset = nIds.count - oIds.count
            for i in o.indices where o[i] != n[i + offset] && i != 0 { return .edit }   // the old first row may gain/lose run flags
            return .older
        }
        // New messages at the end; a full window drops as many from the top.
        if let first = nIds.first, let k = oIds.firstIndex(of: first) {
            let kept = oIds.count - k
            if nIds.count > kept, nIds.prefix(kept).elementsEqual(oIds[k...]) {
                for i in 0..<kept where n[i] != o[k + i] && !endRows.contains(nIds[i]) && i != 0 { return .edit }
                return .newer
            }
        }
        return .edit
    }
}

extension ThreadRow {
    var isMessage: Bool {
        if case .timestamp = kind { return false }
        return true
    }

    var hasStatusLine: Bool {
        if case .bubble(_, let flags, _) = kind { return flags.statusLine != nil }
        return false
    }
}
