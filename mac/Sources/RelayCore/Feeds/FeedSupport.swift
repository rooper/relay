import Foundation

// Plumbing shared by the feeds, so main never blocks on feed work:
// latest-wins hand-off of snapshots built off main, subscriber
// lists that are safe to cancel from any thread, and timing counters so the
// lab can prove where the time goes.

/// What changed in an engine-like source (SyncEngine, or a fake in tests).
public enum FeedSourceChange: Sendable, Equatable {
    /// Link, hub status, sync error or last-synced time.
    case session
    /// The typing map.
    case typing
}

/// Timing counters for one feed (read on main; for the lab and diagnostics).
public struct FeedStats: Sendable, Equatable {
    /// Snapshots built off main.
    public var builds = 0
    public var lastBuildMs = 0.0
    public var maxBuildMs = 0.0
    public var totalBuildMs = 0.0
    /// Snapshots handed to main.
    public var deliveries = 0
    /// Built snapshots replaced by a newer one before main applied them (latest wins).
    public var dropped = 0
    /// Main-thread cost of one delivery: setting `current` and running the handlers.
    public var lastDeliveryMs = 0.0
    public var maxDeliveryMs = 0.0
    public var totalDeliveryMs = 0.0
    /// From the snapshot being offered (off main) to main having applied it.
    public var lastLatencyMs = 0.0
    public var maxLatencyMs = 0.0

    public init() {}

    public var averageBuildMs: Double { builds == 0 ? 0 : totalBuildMs / Double(builds) }
    public var averageDeliveryMs: Double { deliveries == 0 ? 0 : totalDeliveryMs / Double(deliveries) }
}

enum FeedClockTime {
    static func now() -> Double { ProcessInfo.processInfo.systemUptime }
    static func ms(since t0: Double) -> Double { (now() - t0) * 1000 }
}

/// A value readable from any thread (the newest snapshot a feed built).
public final class FeedLatest<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    public init(_ value: Value) { stored = value }

    public var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ value: Value) {
        lock.lock()
        stored = value
        lock.unlock()
    }
}

/// Subscriber list. `add` returns a subscription whose cancel removes the
/// handler synchronously (from any thread); `notify` runs on main and skips
/// handlers cancelled while an earlier handler ran.
final class FeedHandlers<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var nextId = 0
    private var handlers: [(id: Int, fn: @MainActor (Value) -> Void)] = []

    func add(_ fn: @escaping @MainActor (Value) -> Void) -> FeedSubscription {
        lock.lock()
        nextId += 1
        let id = nextId
        handlers.append((id, fn))
        lock.unlock()
        return FeedSubscription { [weak self] in self?.remove(id) }
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handlers.isEmpty
    }

    private func remove(_ id: Int) {
        lock.lock()
        handlers.removeAll { $0.id == id }
        lock.unlock()
    }

    private func isLive(_ id: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return handlers.contains { $0.id == id }
    }

    @MainActor
    func notify(_ value: Value) {
        lock.lock()
        let snapshot = handlers
        lock.unlock()
        for h in snapshot where isLive(h.id) {
            h.fn(value)
        }
    }
}

/// Latest-wins hand-off from a background builder to the main actor.
///
/// The builder calls `offer` with a closure that makes the next snapshot from
/// the last one main applied (so diffs and update reasons are always relative
/// to what the UI shows). If main hasn't applied the previous offer yet, the
/// new one replaces it. Main applies at most one snapshot per run-loop turn,
/// never re-entrantly, in order.
final class FeedPipe<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Value?
    private var pendingAt = 0.0
    private var scheduled = false
    private var delivering = false
    private var lastDelivered: Value?
    private var deliveredCount: UInt64 = 0
    private var stats = FeedStats()
    /// Set once by the owner on main before the first offer.
    var onDeliver: (@MainActor (Value) -> Void)?

    /// `make(lastDelivered, nextGeneration)` returns the snapshot to deliver,
    /// or nil when it would be identical to `lastDelivered` (which also
    /// cancels a pending, now outdated, one). Runs on the caller's thread,
    /// outside the lock; it runs again if main delivered in the meantime.
    func offer(_ make: (_ lastDelivered: Value?, _ generation: UInt64) -> Value?) {
        while true {
            lock.lock()
            let base = lastDelivered
            let count = deliveredCount
            lock.unlock()
            let value = make(base, count &+ 1)
            lock.lock()
            if deliveredCount != count {
                lock.unlock()
                continue
            }
            if pending != nil { stats.dropped += 1 }
            pending = value
            pendingAt = FeedClockTime.now()
            var schedule = false
            if value != nil && !scheduled && !delivering {
                scheduled = true
                schedule = true
            }
            lock.unlock()
            if schedule { scheduleDrain() }
            return
        }
    }

    func recordBuild(ms: Double) {
        lock.lock()
        stats.builds += 1
        stats.lastBuildMs = ms
        stats.maxBuildMs = max(stats.maxBuildMs, ms)
        stats.totalBuildMs += ms
        lock.unlock()
    }

    var currentStats: FeedStats {
        lock.lock()
        defer { lock.unlock() }
        return stats
    }

    private func scheduleDrain() {
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated { drain() }
        }
    }

    @MainActor
    private func drain() {
        lock.lock()
        scheduled = false
        guard !delivering, let value = pending else {
            lock.unlock()
            return
        }
        pending = nil
        lastDelivered = value
        deliveredCount &+= 1
        delivering = true
        let offeredAt = pendingAt
        lock.unlock()

        let t0 = FeedClockTime.now()
        onDeliver?(value)
        let t1 = FeedClockTime.now()

        lock.lock()
        delivering = false
        let ms = (t1 - t0) * 1000
        let latency = (t1 - offeredAt) * 1000
        stats.deliveries += 1
        stats.lastDeliveryMs = ms
        stats.maxDeliveryMs = max(stats.maxDeliveryMs, ms)
        stats.totalDeliveryMs += ms
        stats.lastLatencyMs = latency
        stats.maxLatencyMs = max(stats.maxLatencyMs, latency)
        var again = false
        if pending != nil && !scheduled {
            scheduled = true
            again = true
        }
        lock.unlock()
        if again { scheduleDrain() }
    }
}

/// Runs blocking work (DB reads, index searches) on a dispatch queue from
/// async code, honouring Task cancellation: a cancelled task throws
/// CancellationError and its result is discarded.
enum FeedWork {
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var set = false
        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return set
        }
        func raise() {
            lock.lock()
            set = true
            lock.unlock()
        }
    }

    static func run<T>(on queue: DispatchQueue,
                       _ body: @escaping @Sendable (_ isCancelled: @Sendable () -> Bool) throws -> T) async throws -> T {
        let flag = Flag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
                queue.async {
                    if flag.isSet {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let value = try body { flag.isSet }
                        if flag.isSet { cont.resume(throwing: CancellationError()) } else { cont.resume(returning: value) }
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            flag.raise()
        }
    }

    /// Non-throwing variant for work that can't fail and isn't cancelled.
    static func value<T>(on queue: DispatchQueue, _ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
            queue.async { cont.resume(returning: body()) }
        }
    }
}
