import AppKit
import RelayCore

// Small pieces shared across the UI components.

/// Google Messages reaction set, in tapback order.
public enum Tapbacks {
    public static let all = ["❤️", "👍", "👎", "😂", "😮", "😢", "🤔"]
}

/// The conversation actions shared by the sidebar's right-click menu, the
/// details popover's "More" menu and the app's Conversation menu (v1
/// ConversationMenuItems, same titles and order).
@MainActor
public enum ConversationMenu {
    /// The other person's number in a 1:1 chat.
    public static func number(of c: Conversation) -> String? {
        guard !c.isGroup, c.otherParticipants.count == 1, let p = c.otherParticipants.first else { return nil }
        let n = p.formattedNumber.isEmpty ? p.number : p.formattedNumber
        return n.isEmpty ? nil : n
    }

    public static func canBlock(_ c: Conversation) -> Bool { !c.isGroup && c.otherParticipants.count == 1 }

    /// "Add to Contacts…" applies: a 1:1 chat whose other person has no name.
    /// Conversations from the feeds already carry Google Contacts names
    /// (FeedNames), so a number saved there no longer qualifies.
    public static func canAddContact(_ c: Conversation) -> Bool {
        guard number(of: c) != nil, let p = c.otherParticipants.first else { return false }
        return p.name.isEmpty
    }

    /// Fresh items for `c` (call from `menuNeedsUpdate` / when the menu opens).
    public static func items(for c: Conversation, actions: RelayActions) -> [NSMenuItem] {
        var items: [NSMenuItem] = [
            ActionMenuItem(c.unread ? "Mark as Read" : "Mark as Unread") { [weak actions] in actions?.toggleUnread(c) },
            ActionMenuItem(c.pinned ? "Unpin" : "Pin") { [weak actions] in actions?.togglePin(c) },
            ActionMenuItem(c.muted ? "Show Alerts" : "Hide Alerts") { [weak actions] in actions?.toggleMute(c) },
            .separator(),
            ActionMenuItem(c.isArchived ? "Move to Inbox" : "Archive") { [weak actions] in actions?.toggleArchive(c) },
            ActionMenuItem("Delete Conversation…") { [weak actions] in actions?.delete(c) },
        ]
        if canBlock(c) {
            items.append(ActionMenuItem("Block…") { [weak actions] in actions?.block(c) })
        }
        if let number = number(of: c) {
            items.append(.separator())
            if canAddContact(c) {
                items.append(ActionMenuItem("Add to Contacts…") { [weak actions] in
                    actions?.addToContacts(number: number, suggestedName: "")
                })
            }
            items.append(ActionMenuItem("Copy \(number)") { [weak actions] in actions?.copyText(number) })
        }
        return items
    }

    public static func menu(for c: Conversation, actions: RelayActions) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        for item in items(for: c, actions: actions) { m.addItem(item) }
        return m
    }
}

/// An NSMenuItem that runs a closure (no selector plumbing).
@MainActor
public final class ActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    public init(_ title: String, keyEquivalent: String = "", handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { handler() }
}

/// Wording for messages the phone hasn't (or couldn't) download (v1 DownloadNote).
public enum DownloadNote {
    /// After this long the phone isn't going to finish (carriers expire MMS).
    public static let givenUpAfter: TimeInterval = 3 * 24 * 3600

    public static func pending(_ m: Message, now: Date = Date()) -> String {
        if now.timeIntervalSince(m.date) > givenUpAfter { return "This message was never downloaded to your phone" }
        if m.statusText.isEmpty || m.statusText.hasPrefix("Waiting for your phone") { return "Your phone is downloading this message" }
        return m.statusText
    }

    public static func failed(_ m: Message) -> String {
        let t = m.statusText
        if t.isEmpty { return "Your phone couldn't download this message" }
        if t.first?.isUppercase == true { return t }
        return "Your phone couldn't download this message: \(t)"
    }
}
