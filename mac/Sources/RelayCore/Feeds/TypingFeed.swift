import Foundation

/// The typing map the typing feed reads (SyncEngine, or a fake).
@MainActor
public protocol TypingSource: AnyObject {
    /// conversationId -> participantId -> expiry.
    var typing: [String: [String: Date]] { get }
    func observeChanges(_ onChange: @escaping @MainActor @Sendable (FeedSourceChange) -> Void) -> FeedSubscription
}

/// Who's typing where. Subscribers hear only about their own conversation,
/// and only when its set of typists changes (including when one expires).
@MainActor
public final class TypingFeed: TypingFeeding {
    private var source: TypingSource?
    private var sourceSubscription: FeedSubscription?
    private let now: () -> Date
    private var sets: [String: [String]] = [:]
    private var handlers: [String: FeedHandlers<[String]>] = [:]
    private var expiryCheck: DispatchWorkItem?

    public convenience init(source: TypingSource?) {
        self.init(source: source, now: { Date() })
    }

    init(source: TypingSource?, now: @escaping () -> Date) {
        self.now = now
        setSource(source)
    }

    public func setSource(_ source: TypingSource?) {
        sourceSubscription?.cancel()
        self.source = source
        sourceSubscription = source?.observeChanges { [weak self] change in
            if change == .typing { self?.recompute() }
        }
        recompute()
    }

    public func typingParticipants(in conversationId: String) -> [String] {
        sets[conversationId] ?? []
    }

    public func subscribe(conversationId: String, _ onChange: @escaping @MainActor @Sendable ([String]) -> Void) -> FeedSubscription {
        let list: FeedHandlers<[String]>
        if let existing = handlers[conversationId] {
            list = existing
        } else {
            list = FeedHandlers<[String]>()
            handlers[conversationId] = list
        }
        return list.add(onChange)
    }

    /// Recomputes the sets from the source (live entries only) and notifies
    /// the conversations whose set changed.
    func recompute() {
        let t = now()
        var next: [String: [String]] = [:]
        var soonest: Date?
        for (cid, parts) in source?.typing ?? [:] {
            let live = parts.filter { $0.value > t }
            guard !live.isEmpty else { continue }
            next[cid] = live.keys.sorted()
            if let m = live.values.min(), soonest.map({ m < $0 }) ?? true { soonest = m }
        }
        let changed = Set(sets.keys).union(next.keys).filter { sets[$0] != next[$0] }
        sets = next
        for cid in changed.sorted() {
            handlers[cid]?.notify(next[cid] ?? [])
        }
        handlers = handlers.filter { !$0.value.isEmpty }
        scheduleExpiryCheck(at: soonest)
    }

    /// The engine prunes expired typists itself; this makes the feed exact
    /// even when that prune is late.
    private func scheduleExpiryCheck(at date: Date?) {
        expiryCheck?.cancel()
        expiryCheck = nil
        guard let date else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.recompute() }
        }
        expiryCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, date.timeIntervalSince(now())) + 0.05, execute: work)
    }
}
