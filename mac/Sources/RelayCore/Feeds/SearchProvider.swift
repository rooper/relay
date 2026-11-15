import Foundation

/// Sidebar search: full-text message hits from the local store plus the
/// conversations whose name or people match (v1 AppModel.scheduleSearch),
/// computed on a background queue. Cancelling the calling Task throws
/// CancellationError and discards the work.
public final class SearchProvider: SearchProviding, @unchecked Sendable {
    /// Message hits shown at most ("200+" beyond).
    public static let limit = 200

    private let store: LocalStore
    private let rows: @Sendable () -> [ConversationRow]
    private let names: FeedNames?
    private let queue = DispatchQueue(label: "relay.feed.search", qos: .userInitiated, attributes: .concurrent)

    /// `conversations`: the current inbox and archive rows (any thread).
    /// `names`: contact names for unnamed participants in message hits.
    public init(store: LocalStore, names: FeedNames? = nil, conversations: @escaping @Sendable () -> [ConversationRow]) {
        self.store = store
        self.names = names
        rows = conversations
    }

    /// Searches the conversations of `inbox`'s newest snapshot.
    public convenience init(store: LocalStore, inbox: InboxFeed, names: FeedNames? = nil) {
        let latest = inbox.latest
        self.init(store: store, names: names) {
            let s = latest.value
            return s.inbox + s.archive
        }
    }

    public func search(_ query: String) async throws -> SearchResults {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return SearchResults(query: query, conversations: [], messages: [], capped: false)
        }
        try Task.checkCancellation()
        let store = self.store
        let rows = self.rows
        let names = self.names?.current ?? [:]
        return try await FeedWork.run(on: queue) { isCancelled in
            let all = rows()
            let matched = PeopleIndex.conversations(matching: query, in: all.map(\.conversation))
            let byId = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let convs = matched.compactMap { byId[$0.id] }
            if isCancelled() { throw CancellationError() }
            var hits = try store.search(query, limit: Self.limit + 1)
            let capped = hits.count > Self.limit
            if capped { hits.removeLast(hits.count - Self.limit) }
            if !names.isEmpty {
                hits = hits.map { h in
                    LocalStore.SearchHit(message: FeedNames.apply(h.message, names),
                                         conversation: FeedNames.apply(h.conversation, names), snippet: h.snippet)
                }
            }
            return SearchResults(query: query, conversations: convs, messages: hits, capped: capped)
        }
    }
}
