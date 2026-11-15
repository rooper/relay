import Foundation
import GRDB

/// The sidebar's rows, built off the main thread from a GRDB observation.
///
/// Every commit that touches conversations or messages re-reads the inbox,
/// the archive and the unread count in one read on a background queue, turns
/// them into prepared `ConversationRow`s there, drops snapshots identical to
/// what main last applied, and hands the newest one to main (latest wins).
/// Time labels are rebuilt after local midnight and on clock, time zone or
/// locale changes.
@MainActor
public final class InboxFeed: InboxFeeding {
    public private(set) var current: InboxSnapshot = .empty
    /// The newest snapshot built (readable from any thread; may be ahead of `current`).
    public nonisolated let latest = FeedLatest<InboxSnapshot>(.empty)

    private let store: LocalStore
    private let handlers = FeedHandlers<InboxSnapshot>()
    private let pipe = FeedPipe<InboxSnapshot>()
    private let builder: InboxBuilder
    private var cancellable: AnyDatabaseCancellable?
    private var namesSubscription: FeedSubscription?
    /// GRDB ends an observation at its first error: restart it after this
    /// long (doubling to 30 s) while the error stays in the snapshot.
    private var retryDelay: TimeInterval = 1

    /// `names`: contact names for unnamed participants (Google Contacts); the
    /// rows are rebuilt whenever they change.
    public convenience init(store: LocalStore, names: FeedNames? = nil) {
        self.init(store: store, clock: .system, names: names)
    }

    init(store: LocalStore, clock: FeedClock, names: FeedNames? = nil) {
        self.store = store
        let builder = InboxBuilder(clock: clock, pipe: pipe, latest: latest, names: names)
        self.builder = builder
        pipe.onDeliver = { [weak self] snapshot in self?.apply(snapshot) }
        namesSubscription = names?.observe { builder.queue.async { builder.relabel() } }
        start()
    }

    public func subscribe(_ onChange: @escaping @MainActor @Sendable (InboxSnapshot) -> Void) -> FeedSubscription {
        handlers.add(onChange)
    }

    /// Build and delivery timings (lab, diagnostics).
    public var stats: FeedStats { pipe.currentStats }

    private func start() {
        let builder = self.builder
        let observation = ValueObservation.tracking { db in
            let t0 = FeedClockTime.now()
            let raw = InboxBuilder.Raw(inbox: try LocalStore.fetchConversations(db),
                                       archive: try LocalStore.fetchConversations(db, archived: true),
                                       unread: try LocalStore.unreadCount(db))
            return InboxBuilder.Fetched(raw: raw, ms: FeedClockTime.ms(since: t0))
        }
        cancellable = observation.start(
            in: store.writer,
            scheduling: .async(onQueue: builder.queue),
            onError: { [weak self] error in
                builder.queue.async { builder.fail(error) }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.restartAfterError() } }
            },
            onChange: { fetched in builder.receive(fetched.raw, fetchMs: fetched.ms) })
    }

    private func restartAfterError() {
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.start() }
        }
    }

    private func apply(_ snapshot: InboxSnapshot) {
        if snapshot.error == nil { retryDelay = 1 }
        current = snapshot
        handlers.notify(snapshot)
    }

    /// Rebuilds the time labels now (tests; the feed does it by itself at midnight).
    func relabelForTesting() {
        let builder = self.builder
        builder.queue.async { builder.relabel() }
    }
}

/// Background half of InboxFeed. Everything here runs on `queue`.
final class InboxBuilder: @unchecked Sendable {
    struct Raw: Equatable, Sendable {
        var inbox: [Conversation]
        var archive: [Conversation]
        var unread: Int
    }

    struct Fetched: Sendable {
        var raw: Raw
        /// Time spent reading the database (counted in the build time).
        var ms: Double
    }

    /// Previews longer than this are cut: two sidebar lines can't show more,
    /// and a 5,000-character snippet would cost every cell layout.
    static let snippetLimit = 300

    let queue = DispatchQueue(label: "relay.feed.inbox", qos: .userInitiated)
    private let clock: FeedClock
    private let pipe: FeedPipe<InboxSnapshot>
    private let latest: FeedLatest<InboxSnapshot>
    private let names: FeedNames?
    private var format: FeedFormat
    private var raw: Raw?
    private var error: String?
    private var labelledDay: Date?
    private var midnight: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []

    init(clock: FeedClock, pipe: FeedPipe<InboxSnapshot>, latest: FeedLatest<InboxSnapshot>, names: FeedNames? = nil) {
        self.clock = clock
        self.pipe = pipe
        self.latest = latest
        self.names = names
        format = FeedFormat(calendar: clock.calendar())
        let center = NotificationCenter.default
        let names: [Notification.Name] = [.NSCalendarDayChanged, .NSSystemClockDidChange, .NSSystemTimeZoneDidChange,
                                          NSLocale.currentLocaleDidChangeNotification]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.queue.async { self.relabel(newFormatters: true) }
            })
        }
    }

    deinit {
        midnight?.cancel()
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    func receive(_ raw: Raw, fetchMs: Double = 0) {
        if raw == self.raw && error == nil {
            pipe.recordBuild(ms: fetchMs)
            return
        }
        self.raw = raw
        error = nil
        publish(fetchMs: fetchMs)
    }

    func fail(_ err: Error) {
        error = "Local database error: \(err.localizedDescription)"
        publish()
    }

    func relabel(newFormatters: Bool = false) {
        if newFormatters { format = FeedFormat(calendar: clock.calendar()) }
        guard raw != nil else { return }
        publish()
    }

    private func publish(fetchMs: Double = 0) {
        let t0 = FeedClockTime.now()
        let now = clock.now()
        let names = self.names?.current ?? [:]
        let inbox = raw.map { rows($0.inbox, now: now, names: names) } ?? latest.value.inbox
        let archive = raw.map { rows($0.archive, now: now, names: names) } ?? latest.value.archive
        let unread = raw?.unread ?? latest.value.unreadCount
        let error = self.error
        latest.set(InboxSnapshot(generation: 0, inbox: inbox, archive: archive, unreadCount: unread, error: error))
        pipe.recordBuild(ms: fetchMs + FeedClockTime.ms(since: t0))
        pipe.offer { base, generation in
            if let base, base.inbox == inbox, base.archive == archive, base.unreadCount == unread, base.error == error {
                return nil
            }
            return InboxSnapshot(generation: generation, inbox: inbox, archive: archive, unreadCount: unread, error: error)
        }
        scheduleMidnight(after: now)
    }

    private func rows(_ convs: [Conversation], now: Date, names: [String: String]) -> [ConversationRow] {
        if names.isEmpty { return convs.map { Self.row($0, now: now, format: format) } }
        return convs.map { Self.row(FeedNames.apply($0, names), now: now, format: format) }
    }

    static func row(_ c: Conversation, now: Date, format: FeedFormat) -> ConversationRow {
        let time = c.lastTs > 0 ? format.listTime(FeedFormat.date(micros: c.lastTs), now: now) : ""
        return ConversationRow(conversation: c, title: c.displayName, snippet: snippet(c), timeLabel: time)
    }

    /// v1 ConversationRow.snippet: " " when empty; "You: " for your own
    /// message; "Sender: " in groups.
    static func snippet(_ c: Conversation) -> String {
        var s = c.preview
        if s.isEmpty { return " " }
        if s.count > snippetLimit { s = String(s.prefix(snippetLimit)) + "…" }
        if c.snippetFromMe { s = "You: " + s }
        else if c.isGroup && !c.snippetSender.isEmpty { s = "\(c.snippetSender): " + s }
        return s
    }

    /// Re-labels once the local day changes ("3:41 PM" becomes "Yesterday").
    private func scheduleMidnight(after now: Date) {
        let day = clock.calendar().startOfDay(for: now)
        if day == labelledDay, midnight != nil { return }
        labelledDay = day
        midnight?.cancel()
        let fire = clock.nextMidnight(after: now).addingTimeInterval(1)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Wall-clock deadline: still fires right after the Mac wakes past midnight.
        timer.schedule(wallDeadline: DispatchWallTime(timespec: timespec(tv_sec: Int(fire.timeIntervalSince1970), tv_nsec: 0)),
                       leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.midnight?.cancel()
            self.midnight = nil
            self.relabel()
        }
        midnight = timer
        timer.resume()
    }
}
