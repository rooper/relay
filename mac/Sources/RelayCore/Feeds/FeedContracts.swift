import Foundation

// Contract between the feeds and their consumers (UI components, the app,
// lab fakes). A change here means updating every implementation.
//
// Delivery rules for every feed below:
// - Snapshots are immutable values built OFF the main thread (DB reads,
//   ThreadLayout, string formatting all happen on the feed's queue).
// - Handlers run on the main actor, never re-entrantly, in generation order.
// - Latest wins: if snapshots arrive faster than main applies them, stale
//   ones are dropped. A handler always sees the newest state.
// - `current` is updated before handlers run. `subscribe` never calls the
//   handler synchronously; read `current` for the initial render.
// - Errors are part of the snapshot (`error`), never swallowed.

/// Keeps a subscription alive. Cancel it (or let it deinit) to stop updates.
public final class FeedSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var onCancel: (@Sendable () -> Void)?

    public init(_ onCancel: @escaping @Sendable () -> Void) { self.onCancel = onCancel }

    public func cancel() {
        lock.lock()
        let c = onCancel
        onCancel = nil
        lock.unlock()
        c?()
    }

    deinit { cancel() }
}

// MARK: - Inbox (sidebar)

/// One sidebar row with everything the cell shows already prepared.
public struct ConversationRow: Sendable, Hashable, Identifiable {
    public var conversation: Conversation
    /// `conversation.displayName`.
    public var title: String
    /// Preview with "You: " / "Sender: " prefix (groups); " " when empty.
    public var snippet: String
    /// "3:41 PM" / "Yesterday" / "Monday" / "3/2/26"; "" when there's no timestamp.
    /// The feed re-labels all rows after local midnight.
    public var timeLabel: String

    public var id: String { conversation.id }

    public init(conversation: Conversation, title: String, snippet: String, timeLabel: String) {
        self.conversation = conversation
        self.title = title
        self.snippet = snippet
        self.timeLabel = timeLabel
    }
}

public struct InboxSnapshot: Sendable, Equatable {
    /// Increases with every delivered snapshot.
    public var generation: UInt64
    /// Active conversations, pinned first, then newest first.
    public var inbox: [ConversationRow]
    /// Archived conversations, pinned first, then newest first.
    public var archive: [ConversationRow]
    /// Dock badge: unread active conversations whose alerts aren't hidden.
    public var unreadCount: Int
    /// Local database error, shown visibly by the sidebar.
    public var error: String?

    public init(generation: UInt64, inbox: [ConversationRow], archive: [ConversationRow], unreadCount: Int, error: String?) {
        self.generation = generation
        self.inbox = inbox
        self.archive = archive
        self.unreadCount = unreadCount
        self.error = error
    }

    public static let empty = InboxSnapshot(generation: 0, inbox: [], archive: [], unreadCount: 0, error: nil)
}

@MainActor
public protocol InboxFeeding: AnyObject {
    var current: InboxSnapshot { get }
    func subscribe(_ onChange: @escaping @MainActor @Sendable (InboxSnapshot) -> Void) -> FeedSubscription
}

// MARK: - Thread

public enum ThreadRowKind: Sendable, Hashable {
    /// Separator before a message more than 15 min after the previous one.
    case timestamp(Date)
    /// Conversation update ("Ann left", ...). Shown as centered caption text.
    case info(Message)
    /// A message bubble. `repliedTo` is the quoted message when it's in the store.
    case bubble(Message, BubbleFlags, repliedTo: Message?)
}

public struct ThreadRow: Sendable, Hashable, Identifiable {
    /// Stable across snapshots: the message id, or "ts-<message id>" for separators.
    public var id: String
    public var kind: ThreadRowKind

    public init(id: String, kind: ThreadRowKind) {
        self.id = id
        self.kind = kind
    }
}

/// A hint for the UI. Position rules don't depend on it: the UI stays at the
/// bottom when it was at the bottom, and otherwise keeps the first visible row put.
public enum ThreadUpdateReason: Sendable, Equatable {
    /// First snapshot after the feed opened.
    case initial
    /// Rows changed at the end (new messages, the latest message's status).
    case newer
    /// An older page was prepended (loadEarlier / ensureLoaded).
    case older
    /// Anything else (reactions, deletes, statuses higher up).
    case edit
}

public struct ThreadSnapshot: Sendable, Equatable {
    public var conversationId: String
    public var generation: UInt64
    /// nil while unknown (not in the local store yet).
    public var conversation: Conversation?
    /// Oldest first: ThreadLayout.items for the loaded window.
    public var rows: [ThreadRow]
    /// More messages exist above the loaded window.
    public var hasEarlier: Bool
    public var reason: ThreadUpdateReason
    /// Local database error, shown visibly by the thread.
    public var error: String?

    public init(conversationId: String, generation: UInt64, conversation: Conversation?, rows: [ThreadRow],
                hasEarlier: Bool, reason: ThreadUpdateReason, error: String?) {
        self.conversationId = conversationId
        self.generation = generation
        self.conversation = conversation
        self.rows = rows
        self.hasEarlier = hasEarlier
        self.reason = reason
        self.error = error
    }
}

/// A live window onto one conversation's newest messages (300 at first).
@MainActor
public protocol ThreadFeeding: AnyObject {
    var conversationId: String { get }
    /// nil until the first snapshot arrives (normally well under 50 ms).
    var current: ThreadSnapshot? { get }
    func subscribe(_ onChange: @escaping @MainActor @Sendable (ThreadSnapshot) -> Void) -> FeedSubscription
    /// Grows the window by one page (300 messages). No-op without `hasEarlier`.
    func loadEarlier()
    /// Grows the window until `messageId` is inside it (search hits).
    func ensureLoaded(messageId: String)
}

@MainActor
public protocol ThreadFeedProviding: AnyObject {
    /// A new feed for the conversation. The caller owns it; dropping it stops observation.
    func threadFeed(conversationId: String) -> ThreadFeeding
}

// MARK: - Session (hub link, hub status, sync)

public struct SessionSnapshot: Sendable, Equatable {
    public var link: SyncEngine.Link
    public var hub: HubStatus?
    /// Last sync/decoding failure; nil after the next successful sync.
    public var syncError: String?
    public var lastSyncedAt: Date?
    /// No usable hub configuration (the user must open Settings).
    public var configError: String?

    public init(link: SyncEngine.Link, hub: HubStatus?, syncError: String?, lastSyncedAt: Date?, configError: String?) {
        self.link = link
        self.hub = hub
        self.syncError = syncError
        self.lastSyncedAt = lastSyncedAt
        self.configError = configError
    }

    public static let initial = SessionSnapshot(link: .connecting, hub: nil, syncError: nil, lastSyncedAt: nil, configError: nil)
}

/// Engine state for the banner, footer and title. Coalesced to at most 4 Hz.
@MainActor
public protocol SessionFeeding: AnyObject {
    var current: SessionSnapshot { get }
    func subscribe(_ onChange: @escaping @MainActor @Sendable (SessionSnapshot) -> Void) -> FeedSubscription
}

// MARK: - Typing

@MainActor
public protocol TypingFeeding: AnyObject {
    /// Participant ids typing right now in the conversation (sorted).
    func typingParticipants(in conversationId: String) -> [String]
    /// Fires only when that conversation's typing set changes.
    func subscribe(conversationId: String, _ onChange: @escaping @MainActor @Sendable ([String]) -> Void) -> FeedSubscription
}

// MARK: - Search

public struct SearchResults: Sendable, Equatable {
    public var query: String
    /// Conversations whose name or people match (PeopleIndex.conversations).
    public var conversations: [ConversationRow]
    /// Newest first. Snippets carry LocalStore.SearchHit.markStart/markEnd.
    public var messages: [LocalStore.SearchHit]
    /// `messages` hit the limit (show "200+").
    public var capped: Bool

    public init(query: String, conversations: [ConversationRow], messages: [LocalStore.SearchHit], capped: Bool) {
        self.query = query
        self.conversations = conversations
        self.messages = messages
        self.capped = capped
    }
}

public protocol SearchProviding: Sendable {
    /// Runs entirely off the main thread; honours Task cancellation (throws
    /// CancellationError). Empty/whitespace query returns empty results.
    func search(_ query: String) async throws -> SearchResults
}

// MARK: - People (New Message)

public struct PeopleSnapshot: Sendable, Equatable {
    /// Phone contacts plus everyone in your conversations (PeopleIndex.build).
    public var people: [Person]
    public var loading: Bool
    /// "Couldn't load your phone's contacts: …" (people from conversations still listed).
    public var error: String?

    public init(people: [Person], loading: Bool, error: String?) {
        self.people = people
        self.loading = loading
        self.error = error
    }

    public static let empty = PeopleSnapshot(people: [], loading: false, error: nil)
}

@MainActor
public protocol PeopleProviding: AnyObject {
    var current: PeopleSnapshot { get }
    func subscribe(_ onChange: @escaping @MainActor @Sendable (PeopleSnapshot) -> Void) -> FeedSubscription
    /// Asks the hub for contacts (the hub only goes to the phone once a day).
    func refresh()
    /// Off-main search for the To: field (PeopleIndex.search semantics).
    func search(_ query: String, excluding: Set<String>) async -> [Person]
    /// The existing conversation with exactly these people, if any (PeopleIndex.conversation).
    func conversation(with people: [Person]) async -> Conversation?
}
