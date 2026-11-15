import AppKit
import RelayCore

// Look and wording shared by the sidebar's views (v1 Style.swift / SidebarView.swift).

@MainActor
enum ListPalette {
    /// v1 Palette.blue: unread dots, the Read/Unread swipe action.
    static let blue = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 1)
    /// v1 Palette.fallbackAvatar.
    static let fallbackAvatar = NSColor(srgbRed: 0.55, green: 0.58, blue: 0.63, alpha: 1)

    /// "#rrggbb" / "rrggbb"; nil when unparseable.
    static func color(hex: String) -> NSColor? {
        var s = Substring(hex.trimmingCharacters(in: .whitespaces))
        if s.hasPrefix("#") { s = s.dropFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                       blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }

    static func avatarPlaceholder(_ key: AvatarKey) -> NSColor {
        color(hex: key.colorHex) ?? fallbackAvatar
    }
}

@MainActor
enum ListFonts {
    static let title = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let titleUnread = NSFont.systemFont(ofSize: 13, weight: .bold)
    static let snippet = NSFont.systemFont(ofSize: 12)
    static let time = NSFont.systemFont(ofSize: 11)
    static let hitTitle = NSFont.systemFont(ofSize: 12, weight: .semibold)
    static let hitDetail = NSFont.systemFont(ofSize: 11)
    static let snippetBold = NSFont.systemFont(ofSize: 12, weight: .bold)
    static let caption = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize - 1)
    static let captionDigits = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize - 1, weight: .regular)
    static let callout = NSFont.systemFont(ofSize: 12)
    static let section = NSFont.systemFont(ofSize: 11, weight: .semibold)
    static let pinnedName = NSFont.systemFont(ofSize: 11)
    static let pinnedNameUnread = NSFont.systemFont(ofSize: 11, weight: .semibold)

    /// Height of one line of `font` as NSTextField lays it out.
    static func lineHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    /// Width an NSTextField label needs for `s` in `font` (text + the cell's 2 pt padding each side).
    static func labelWidth(_ s: String, _ font: NSFont) -> CGFloat {
        guard !s.isEmpty else { return 0 }
        return ceil((s as NSString).size(withAttributes: [.font: font]).width) + 5
    }

    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        return img?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight))
    }
}

/// Text helpers. Pure functions, safe off the main thread.
enum ListText {
    /// The sidebar never shows more than two lines of a snippet; cutting long
    /// strings first keeps NSTextField from laying out thousands of characters.
    static let displayLimit = 300

    /// One-paragraph display text: newlines and tabs become spaces, capped at `displayLimit`.
    static func flattened(_ s: String, limit: Int = displayLimit) -> String {
        var out = ""
        out.reserveCapacity(min(s.utf8.count, limit + 8))
        var count = 0
        var lastWasSpace = false
        for ch in s {
            if count >= limit { out.append("…"); break }
            if ch.isNewline || ch == "\t" {
                if !lastWasSpace { out.append(" "); count += 1 }
                lastWasSpace = true
            } else {
                out.append(ch)
                count += 1
                lastWasSpace = ch == " "
            }
        }
        return out
    }

    /// v1 TextTools.highlighted as plain text plus the marked ranges (UTF-16 offsets, for NSAttributedString).
    static func highlightRanges(_ snippet: String) -> (text: String, ranges: [Range<Int>]) {
        var text = ""
        var ranges: [Range<Int>] = []
        var start: Int?
        var utf16 = 0
        for ch in snippet {
            let s = String(ch)
            if s == LocalStore.SearchHit.markStart {
                start = utf16
            } else if s == LocalStore.SearchHit.markEnd {
                if let st = start, utf16 > st { ranges.append(st..<utf16) }
                start = nil
            } else if ch.isNewline || ch == "\t" {
                text.append(" ")
                utf16 += 1
            } else {
                text.append(ch)
                utf16 += s.utf16.count
            }
        }
        if let st = start, utf16 > st { ranges.append(st..<utf16) }
        return (text, ranges)
    }

    /// v1 SearchHitRow.prefix: "You: " for mine, "Sender: " in groups.
    static func hitPrefix(_ hit: LocalStore.SearchHit) -> String {
        if hit.message.fromMe { return "You: " }
        if hit.conversation.isGroup {
            let name = hit.message.senderName.isEmpty
                ? (hit.conversation.participant(id: hit.message.senderId)?.displayName ?? "")
                : hit.message.senderName
            if !name.isEmpty { return "\(name): " }
        }
        return ""
    }

    /// v1 ConversationHitRow.detail.
    static func conversationDetail(_ c: Conversation) -> String {
        let others = c.otherParticipants
        if c.isGroup || others.count > 1 { return "\(others.count + 1) people" }
        if let p = others.first {
            let n = p.formattedNumber.isEmpty ? p.number : p.formattedNumber
            if n != c.displayName { return n }
        }
        return c.isArchived ? "Archived" : (c.isRCS ? "RCS" : "SMS")
    }

    /// v1 PinnedTile.shortName.
    static func pinnedName(_ c: Conversation, title: String) -> String {
        if !c.name.isEmpty || c.isGroup { return title }
        if let first = c.otherParticipants.first?.firstName, !first.isEmpty { return first }
        return title
    }

    static func grouped(_ n: Int) -> String {
        n.formatted()
    }
}

/// v1 Fmt.listTime, with formatters created per batch (off main, no shared state).
struct ListTimeFormatter {
    private let time: DateFormatter
    private let weekday: DateFormatter
    private let shortDate: DateFormatter
    private let calendar = Calendar.current
    private let now: Date

    init(now: Date = Date()) {
        self.now = now
        time = DateFormatter()
        time.timeStyle = .short
        time.dateStyle = .none
        weekday = DateFormatter()
        weekday.setLocalizedDateFormatFromTemplate("EEEE")
        shortDate = DateFormatter()
        shortDate.dateStyle = .short
        shortDate.timeStyle = .none
    }

    /// "3:41 PM", "Yesterday", "Monday", "3/2/26".
    func label(_ date: Date) -> String {
        if calendar.isDateInToday(date) { return time.string(from: date) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                              to: calendar.startOfDay(for: now)).day, days < 7 {
            return weekday.string(from: date)
        }
        return shortDate.string(from: date)
    }
}

/// Wording that depends only on state (v1 SidebarView, LinkDot, HistoryProgress).
enum ListWording {
    static func emptyText(unreadOnly: Bool, showingArchive: Bool, configError: Bool) -> String {
        if unreadOnly { return showingArchive ? "No unread archived conversations" : "You're all caught up" }
        if showingArchive { return "No archived conversations" }
        if configError { return "Set up the hub in Settings" }
        return "No conversations yet"
    }

    static func archiveToggle(showingArchive: Bool, archivedCount: Int) -> String {
        showingArchive ? "Inbox" : "Archived (\(archivedCount))"
    }

    enum LinkColor: Equatable { case green, yellow, red }

    static func link(_ s: SessionSnapshot) -> (LinkColor, String) {
        // No hub to connect to: say so rather than "Connecting" forever.
        if s.configError != nil { return (.red, "Not set up") }
        switch s.link {
        case .live:
            switch s.hub?.state {
            case "connected":
                return s.hub?.phoneResponding == false ? (.yellow, "Phone offline") : (.green, "Connected")
            case "unpaired": return (.yellow, "Not paired")
            case "pairing": return (.yellow, "Pairing")
            case "error": return (.red, "Google error")
            default: return (.yellow, "Connecting")
            }
        case .connecting: return (.yellow, "Connecting")
        case .unreachable: return (.red, "Hub offline")
        }
    }

    struct History: Equatable {
        var paused: Bool
        var text: String
        var help: String
    }

    /// nil when the footer shows no history indicator.
    static func history(_ s: SessionSnapshot) -> History? {
        guard s.link == .live, let st = s.hub, st.state == "connected", st.backfill.running else { return nil }
        let b = st.backfill
        let paused = !b.paused.isEmpty || !b.error.isEmpty
        let text = paused ? "History paused"
            : "History \(ListText.grouped(b.conversationsDone))/\(ListText.grouped(b.conversationsTotal))"
        var help = "Loading older messages from your phone, slowly to keep Google happy: \(ListText.grouped(b.conversationsDone)) of \(ListText.grouped(b.conversationsTotal)) conversations, \(ListText.grouped(b.messages)) messages so far. Search covers what's loaded."
        if !b.paused.isEmpty { help += "\nPaused: \(b.paused)" }
        if !b.error.isEmpty { help += "\n\(b.error)" }
        return History(paused: paused, text: text, help: help)
    }

    /// v1 SearchResultsView section title: "12 messages", "200+ messages", "1 message".
    static func messagesHeader(count: Int, capped: Bool) -> String {
        "\(count)\(capped ? "+" : "") \(count == 1 ? "message" : "messages")"
    }

    static func noMatches(query: String, anyConversations: Bool) -> String {
        anyConversations ? "No messages match “\(query)”" : "Nothing matches “\(query)”"
    }
}

/// Builds the search-hit snippet with matches bold, label-coloured and tinted (v1 TextTools.highlighted).
@MainActor
enum ListHighlight {
    static func attributed(prefix: String, text: String, ranges: [Range<Int>], emphasized: Bool) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byWordWrapping
        let base: [NSAttributedString.Key: Any] = [
            .font: ListFonts.snippet,
            .foregroundColor: emphasized ? NSColor.alternateSelectedControlTextColor : NSColor.secondaryLabelColor,
            .paragraphStyle: para,
        ]
        let out = NSMutableAttributedString(string: prefix + text, attributes: base)
        let shift = (prefix as NSString).length
        let total = out.length
        for r in ranges {
            let range = NSRange(location: r.lowerBound + shift, length: r.count)
            guard range.location >= 0, range.location + range.length <= total else { continue }
            out.addAttribute(.font, value: ListFonts.snippetBold, range: range)
            if !emphasized {
                out.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range)
                out.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.35), range: range)
            }
        }
        return out
    }
}
