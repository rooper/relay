import AppKit
import RelayCore

/// What differs between the real app and an app-lab run. The real app uses
/// `AppEnvironment.live`; lab scenarios build their own (a fresh store path,
/// a fake Google Contacts service, recorded alerts).
@MainActor
struct AppEnvironment {
    /// The local message database.
    var storePath: String
    /// Preferences (last conversation, drafts): DevEnv.defaults.
    var defaults: UserDefaults
    /// Hub config (ConfigStore: RELAY_DEV_DIR/config.json in dev runs).
    var loadConfig: () -> Result<ConfigStore.Loaded, ConfigError>
    /// Google Contacts. The only real one comes from `live`.
    var contacts: GoogleContactsService
    /// Whether the app is frontmost (mark-read rules). The lab overrides it.
    var isActive: () -> Bool
    /// Lab runs: alerts, confirmations, notifications, Quick Look and Finder
    /// reveals are recorded here instead of shown.
    var lab: AppLabRecorder?

    static func live() -> AppEnvironment {
        AppEnvironment(storePath: LocalStore.defaultPath(),
                       defaults: DevEnv.defaults,
                       loadConfig: { ConfigStore.load() },
                       contacts: GoogleContactsService.live(opener: { NSWorkspace.shared.open($0) }),
                       isActive: { NSApp.isActive },
                       lab: nil)
    }
}

/// Everything a lab run would otherwise put on screen, recorded for checks.
@MainActor
final class AppLabRecorder {
    /// Action errors (the NSAlert text).
    private(set) var errors: [String] = []
    /// Confirmation titles, in order.
    private(set) var confirmations: [String] = []
    /// What the next confirmation answers (true: the destructive button).
    var confirmAnswer = false
    /// Notification banners ("Title: body").
    private(set) var notifications: [String] = []
    /// Sheets presented on the main window (class names).
    private(set) var sheets: [String] = []
    /// Files that would open in Quick Look or be revealed in Finder.
    private(set) var opened: [String] = []

    func recordError(_ s: String) { errors.append(s) }
    func recordConfirmation(_ s: String) { confirmations.append(s) }
    func recordNotification(_ s: String) { notifications.append(s) }
    func recordSheet(_ s: String) { sheets.append(s) }
    func recordOpened(_ s: String) { opened.append(s) }

    func reset() {
        errors = []
        confirmations = []
        notifications = []
        sheets = []
        opened = []
    }
}

/// Main-thread change handlers that can be cancelled from any thread.
final class AppHandlers<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var nextId = 0
    private var handlers: [(id: Int, fn: @MainActor (Value) -> Void)] = []

    func add(_ fn: @escaping @MainActor (Value) -> Void) -> FeedSubscription {
        lock.lock()
        nextId += 1
        let id = nextId
        handlers.append((id, fn))
        lock.unlock()
        return FeedSubscription { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.handlers.removeAll { $0.id == id }
            self.lock.unlock()
        }
    }

    @MainActor
    func notify(_ value: Value) {
        lock.lock()
        let list = handlers
        lock.unlock()
        for h in list {
            // A handler cancelled by an earlier one in this loop doesn't run.
            lock.lock()
            let live = handlers.contains { $0.id == h.id }
            lock.unlock()
            if live { h.fn(value) }
        }
    }
}
