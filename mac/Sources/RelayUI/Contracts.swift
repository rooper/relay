import AppKit
import RelayCore

// UI components depend only on these protocols plus the feeds in
// RelayCore/Feeds/FeedContracts.swift. The app (AppController) implements
// them; lab scenarios use fakes.

// MARK: - Actions

/// Everything a UI component can ask the app to do. Implementations return
/// fast (work goes to Tasks), show errors visibly, and ask for confirmation
/// before destructive actions themselves. Components never confirm.
@MainActor
public protocol RelayActions: AnyObject {
    // Selection & navigation
    func select(conversationId: String?)
    func startNewMessage()
    func cancelNewMessage()
    /// Opens the hit's conversation, loads and flashes the message.
    func open(searchHit: LocalStore.SearchHit)

    // Conversation actions (delete/block confirm first)
    func toggleUnread(_ c: Conversation)
    func togglePin(_ c: Conversation)
    func toggleMute(_ c: Conversation)
    func toggleArchive(_ c: Conversation)
    func delete(_ c: Conversation)
    func block(_ c: Conversation)
    /// Called when a thread is shown, gets new messages, or the app activates.
    func markReadIfNeeded(conversationId: String)
    /// "Add to Contacts…": the Google Contacts sheet for `number`.
    func addToContacts(number: String, suggestedName: String)

    // Message actions (delete confirms first unless the message is still pending)
    func react(to message: Message, emoji: String)
    func reply(to message: Message)
    func retry(_ message: Message)
    func deleteMessage(_ message: Message)
    func saveAttachment(_ message: Message, _ attachment: Attachment)
    func copyAttachment(_ message: Message, _ attachment: Attachment)
    /// Quick Look (downloads the full file first).
    func openAttachment(_ message: Message, _ attachment: Attachment)
    func copyText(_ text: String)

    // Composer
    /// True when the hub accepted it (the composer may clear).
    func send(text: String, conversationId: String, replyToId: String?) async -> Bool
    func sendFiles(_ urls: [URL], conversationId: String, caption: String?)
    /// New Message: finds or creates the conversation, sends, then selects it.
    func sendNew(to recipients: [Person], groupName: String, text: String, files: [URL]) async -> Bool
    /// Throttled by the implementation (≤ 1 per 5 s per conversation).
    func typingPing(conversationId: String)
    /// Files dropped on the thread: staged in that conversation's composer.
    func stageFiles(_ urls: [URL], conversationId: String)

    // Hub / session (banner buttons)
    func openSettings()
    func openPairing()
    func reclaim()
    func resync()
}

// MARK: - Media

/// What an avatar shows. Build with `.conversation(_:)` / `.participant(_:)`.
public struct AvatarKey: Sendable, Hashable {
    /// Hub participant id whose photo to fetch; "" when there's none (groups, unknown).
    public var participantId: String
    /// Up to two letters; "" shows a person glyph (or a group glyph when `isGroup`).
    public var initials: String
    /// "#rrggbb"; "" uses the neutral fallback colour.
    public var colorHex: String
    public var isGroup: Bool

    public init(participantId: String, initials: String, colorHex: String, isGroup: Bool) {
        self.participantId = participantId
        self.initials = initials
        self.colorHex = colorHex
        self.isGroup = isGroup
    }

    public static func participant(_ p: Participant) -> AvatarKey {
        AvatarKey(participantId: p.id, initials: initials(p.name), colorHex: p.avatarColor, isGroup: false)
    }

    /// 1:1 chats show the other person; groups show the group glyph.
    public static func conversation(_ c: Conversation) -> AvatarKey {
        if !c.isGroup, let p = c.otherParticipants.first {
            var key = participant(p)
            if key.colorHex.isEmpty { key.colorHex = c.avatarColor }
            return key
        }
        return AvatarKey(participantId: "", initials: "", colorHex: c.avatarColor, isGroup: true)
    }

    /// First letters of the first two words, uppercased ("" when there are no letters).
    public static func initials(_ name: String) -> String {
        let letters = name.split(separator: " ").compactMap(\.first).filter(\.isLetter)
        return String(letters.prefix(2)).uppercased()
    }
}

/// Images for cells. Decoding and drawing happen off the main thread; the
/// `cached…` lookups are O(1) memory-cache hits safe to call while configuring a cell.
@MainActor
public protocol MediaProviding: AnyObject {
    func cachedAvatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) -> CGImage?
    /// The photo when the hub has one, otherwise initials (or glyph) on the colour.
    func avatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) async -> CGImage

    func cachedThumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) -> CGImage?
    /// nil: no preview exists for this attachment (show the file tile).
    /// Throws: it couldn't be fetched or decoded (show the error on the tile).
    func thumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) async throws -> CGImage?
}

// MARK: - Drafts

/// Unsent composer text per conversation (persisted by the app on this Mac).
@MainActor
public protocol DraftsProviding: AnyObject {
    func draft(for conversationId: String) -> String?
    /// Empty/whitespace clears it. Persistence is debounced by the implementation.
    func setDraft(_ text: String, for conversationId: String)
    /// Fires with the ids whose draft changed (debounced, for the sidebar).
    func subscribe(_ onChange: @escaping @MainActor (Set<String>) -> Void) -> FeedSubscription
}

// MARK: - Presenting

/// Popovers shared by the sidebar, thread and app (implemented in Compose/).
@MainActor
public protocol RelayPresenting: AnyObject {
    /// 7 tapbacks + "＋" for any emoji. `current` is your existing reaction.
    func showReactionPicker(current: String?, relativeTo rect: NSRect, of view: NSView,
                            preferredEdge: NSRectEdge, onPick: @escaping @MainActor (String) -> Void)
    /// Who reacted with what.
    func showReactionDetails(_ reactions: [Reaction], in conversation: Conversation,
                             relativeTo rect: NSRect, of view: NSView)
    /// People, copyable numbers, pin/mute/more.
    func showConversationInfo(_ conversation: Conversation, relativeTo rect: NSRect, of view: NSView)
}
