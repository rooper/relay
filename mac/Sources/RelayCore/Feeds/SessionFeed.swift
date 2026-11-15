import Foundation

/// Engine state the session feed reads (SyncEngine, or a fake in tests and the lab).
@MainActor
public protocol SessionSource: AnyObject {
    var link: SyncEngine.Link { get }
    var hubStatus: HubStatus? { get }
    var syncError: String? { get }
    var lastSyncedAt: Date? { get }
    /// Calls `onChange` on main after any of the above (or the typing map) changed.
    func observeChanges(_ onChange: @escaping @MainActor @Sendable (FeedSourceChange) -> Void) -> FeedSubscription
}

/// Hub link, hub status and sync state for the banner, footer and title,
/// coalesced to at most 4 snapshots a second (latest state wins; identical
/// snapshots aren't delivered).
@MainActor
public final class SessionFeed: SessionFeeding {
    /// Minimum time between two deliveries (4 Hz).
    public static let minInterval: TimeInterval = 0.25

    public private(set) var current: SessionSnapshot
    public private(set) var deliveries = 0

    private let handlers = FeedHandlers<SessionSnapshot>()
    private var source: SessionSource?
    private var sourceSubscription: FeedSubscription?
    private var configError: String?
    private var lastDelivery = -Double.infinity
    private var scheduled = false

    public init(source: SessionSource? = nil, configError: String? = nil) {
        self.configError = configError
        current = .initial
        setSource(source)
        current = snapshot()
    }

    public func subscribe(_ onChange: @escaping @MainActor @Sendable (SessionSnapshot) -> Void) -> FeedSubscription {
        handlers.add(onChange)
    }

    /// Switches to another engine (the app makes a new one when the hub config changes); nil when there's none.
    public func setSource(_ source: SessionSource?) {
        sourceSubscription?.cancel()
        self.source = source
        sourceSubscription = source?.observeChanges { [weak self] change in
            if change == .session { self?.sourceChanged() }
        }
        sourceChanged()
    }

    /// No usable hub configuration (ConfigError.message), or nil once there is one.
    public func setConfigError(_ message: String?) {
        guard message != configError else { return }
        configError = message
        sourceChanged()
    }

    private func sourceChanged() {
        guard !scheduled else { return }
        scheduled = true
        let now = ProcessInfo.processInfo.systemUptime
        let wait = max(0, lastDelivery + Self.minInterval - now)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated { self?.deliver() }
        }
    }

    private func deliver() {
        scheduled = false
        let next = snapshot()
        guard next != current else { return }
        current = next
        lastDelivery = ProcessInfo.processInfo.systemUptime
        deliveries += 1
        handlers.notify(next)
    }

    private func snapshot() -> SessionSnapshot {
        guard let source else {
            return SessionSnapshot(link: .connecting, hub: nil, syncError: nil, lastSyncedAt: nil, configError: configError)
        }
        return SessionSnapshot(link: source.link, hub: source.hubStatus, syncError: source.syncError,
                               lastSyncedAt: source.lastSyncedAt, configError: configError)
    }
}
