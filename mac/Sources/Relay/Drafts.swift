import Foundation
import RelayCore
import RelayUI

/// Unsent text per conversation, kept across launches on this Mac (v1 Drafts).
/// Reads are instant; saving and the sidebar notification wait until typing
/// pauses (0.6 s), and a cleared draft goes out at once.
@MainActor
final class AppDrafts: DraftsProviding {
    private static let key = "drafts"
    private let defaults: UserDefaults
    private var live: [String: String]
    private var dirty: Set<String> = []
    private var pending: DispatchWorkItem?
    private let handlers = AppHandlers<Set<String>>()

    init(defaults: UserDefaults) {
        self.defaults = defaults
        live = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
    }

    func draft(for conversationId: String) -> String? { live[conversationId] }

    func setDraft(_ text: String, for conversationId: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        guard live[conversationId] != value else { return }
        live[conversationId] = value
        dirty.insert(conversationId)
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (value == nil ? 0 : 0.6), execute: work)
    }

    func subscribe(_ onChange: @escaping @MainActor (Set<String>) -> Void) -> FeedSubscription {
        handlers.add(onChange)
    }

    /// Writes now (app quit).
    func flush() {
        pending?.cancel()
        pending = nil
        guard !dirty.isEmpty else { return }
        let changed = dirty
        dirty = []
        defaults.set(live, forKey: Self.key)
        handlers.notify(changed)
    }
}
