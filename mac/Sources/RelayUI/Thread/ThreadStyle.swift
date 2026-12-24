import AppKit
import RelayCore

// Look and wording of the thread, ported from v1 (Views/Style.swift,
// Views/Reactions.swift, Views/ThreadView.swift). Everything here is safe to
// use off the main thread: colours are Sendable, fonts are built on demand.

/// v1 Palette.
enum ThreadPalette {
    /// RCS outgoing.
    static let blue = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 1)
    /// SMS/MMS outgoing.
    static let green = NSColor(srgbRed: 0.20, green: 0.78, blue: 0.35, alpha: 1)
    static let incoming = NSColor(name: "RelayThreadIncoming") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.23, green: 0.23, blue: 0.24, alpha: 1)
            : NSColor(srgbRed: 0.91, green: 0.91, blue: 0.92, alpha: 1)
    }
    static let fallbackAvatar = NSColor(srgbRed: 0.55, green: 0.58, blue: 0.63, alpha: 1)
    /// Transcript background (Messages uses the text background, not the window grey).
    static let background = NSColor.textBackgroundColor

    static func bubble(fromMe: Bool, rcs: Bool) -> NSColor {
        guard fromMe else { return incoming }
        return rcs ? blue : green
    }

    static func color(hex: String) -> NSColor? {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                       blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
}

/// Fonts by role (SwiftUI text styles on macOS: caption = 10 pt, callout = 12 pt, body = 13 pt).
enum ThreadFonts {
    static func body() -> NSFont { .systemFont(ofSize: 14) }
    static func bodyBold() -> NSFont { .boldSystemFont(ofSize: 14) }
    static func jumbo() -> NSFont { .systemFont(ofSize: 44) }
    static func caption() -> NSFont { .systemFont(ofSize: 10) }
    static func captionBold() -> NSFont { .boldSystemFont(ofSize: 10) }
    static func caption2Medium() -> NSFont { .systemFont(ofSize: 10, weight: .medium) }
    static func callout() -> NSFont { .systemFont(ofSize: 12) }
    static func regular13() -> NSFont { .systemFont(ofSize: 13) }
    static func badgeEmoji() -> NSFont { .systemFont(ofSize: 13) }
    static func badgeCount() -> NSFont { .systemFont(ofSize: 10, weight: .semibold) }
    static func title3Bold() -> NSFont { .boldSystemFont(ofSize: 15) }
}

/// Spacing from v1 BubbleRow / ThreadView.
enum ThreadMetrics {
    /// Thread padding left and right.
    static let hPad: CGFloat = 14
    /// Space above the first row (v1 vertical padding 10).
    static let topPad: CGFloat = 10
    /// Space below the last row (v1 padding 10 + the 4 pt bottom marker).
    static let bottomPad: CGFloat = 14
    /// Spacer(minLength: 80) on the far side of every bubble.
    static let farSide: CGFloat = 80
    static let hSpacing: CGFloat = 6
    static let avatar: CGFloat = 28
    static let reactButton: CGFloat = 26
    static let tail: CGFloat = 6
    static let columnSpacing: CGFloat = 3
    static let maxMedia: CGFloat = 260
    static let maxNote: CGFloat = 320
    /// Smallest side of an image tile (extreme aspect ratios stay visible and clickable).
    static let minMediaSide: CGFloat = 44
    /// Widest reaction badge before it collapses into "+N".
    static let maxBadge: CGFloat = 240
    /// Layout widths are rounded down to this step (height cache bucket).
    static let widthStep: CGFloat = 4
    static let typingRowHeight: CGFloat = 6 + 29
    static let flashSeconds: Double = 2

    static func bucket(_ width: CGFloat) -> Int { max(1, Int(max(0, width) / widthStep)) }
    static func width(ofBucket b: Int) -> CGFloat { CGFloat(b) * widthStep }
}

/// Formatting from v1 Fmt. One instance per thread (DateFormatter isn't Sendable).
final class ThreadFormatters {
    private let time: DateFormatter
    private let weekday: DateFormatter
    private let medDate: DateFormatter
    private let full: DateFormatter
    private let bytes: ByteCountFormatter

    init() {
        time = DateFormatter()
        time.timeStyle = .short
        time.dateStyle = .none
        weekday = DateFormatter()
        weekday.setLocalizedDateFormatFromTemplate("EEEE")
        medDate = DateFormatter()
        medDate.dateStyle = .medium
        medDate.timeStyle = .none
        full = DateFormatter()
        full.dateStyle = .full
        full.timeStyle = .short
        bytes = ByteCountFormatter()
        bytes.countStyle = .file
    }

    /// "Today 3:41 PM", "Yesterday 9:02 AM", "Monday 4:00 PM", "Mar 3, 2026 at 4:00 PM".
    func separator(_ date: Date, now: Date) -> String {
        let cal = Calendar.current
        let t = time.string(from: date)
        if cal.isDate(date, inSameDayAs: now) { return "Today \(t)" }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(date, inSameDayAs: y) { return "Yesterday \(t)" }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day,
           days >= 0, days < 7 {
            return "\(weekday.string(from: date)) \(t)"
        }
        return "\(medDate.string(from: date)) at \(t)"
    }

    /// Tooltip: "Tuesday, November 10, 2026 at 6:35 PM".
    func full(_ date: Date) -> String { full.string(from: date) }

    func bytes(_ n: Int64) -> String { bytes.string(fromByteCount: n) }
}

/// v1 TextTools and ReactionNames.
enum ThreadTextTools {
    /// 1–3 emoji and nothing else: shown large without a bubble.
    static func isJumboEmoji(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 3 else { return false }
        return t.allSatisfy { ch in
            ch.unicodeScalars.contains { $0.properties.isEmojiPresentation } ||
                (ch.unicodeScalars.first?.properties.isEmoji == true && ch.unicodeScalars.count > 1)
        }
    }

    /// Others (smb, file, shortcuts, …) would let a message open apps or connect to servers.
    static let linkSchemes: Set<String> = ["http", "https", "mailto", "tel"]

    /// Links in `text` (UTF-16 ranges), offset by `offset`.
    static func links(in text: String, detector: NSDataDetector?, offset: Int = 0) -> [ThreadLink] {
        guard let detector, !text.isEmpty else { return [] }
        let ns = text as NSString
        return detector.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard let url = m.url, linkSchemes.contains(url.scheme?.lowercased() ?? "") else { return nil }
            return ThreadLink(location: m.range.location + offset, length: m.range.length, url: url)
        }
    }

    static func reactionNames(_ r: Reaction, in c: Conversation?) -> String {
        let me = c?.participants.first(where: \.isMe)?.id
        var names: [String] = r.participantIds.filter { $0 != me }.map { id in
            c?.participant(id: id)?.displayName ?? "Someone"
        }
        if r.fromMe { names.insert("You", at: 0) }
        if names.isEmpty { names = ["\(r.participantIds.count)"] }
        return names.joined(separator: ", ")
    }

    /// Badge tooltip (v1 ReactionNames.summary).
    static func reactionSummary(_ reactions: [Reaction], in c: Conversation?) -> String {
        reactions.map { "\($0.emoji) \(reactionNames($0, in: c))" }.joined(separator: "   ")
    }

    /// Window subtitle: "N people" / other number, then RCS/SMS (v1 ThreadView.subtitle).
    static func subtitle(_ c: Conversation?) -> String {
        guard let c else { return "" }
        var parts: [String] = []
        if c.isGroup {
            parts.append("\(c.otherParticipants.count + 1) people")
        } else if let p = c.otherParticipants.first, !p.formattedNumber.isEmpty, p.formattedNumber != c.displayName {
            parts.append(p.formattedNumber)
        }
        parts.append(c.isRCS ? "RCS" : "SMS")
        return parts.joined(separator: " · ")
    }

    /// Who sent `m` as shown above a group bubble (v1 BubbleRow.senderName).
    static func senderName(_ m: Message, in c: Conversation?) -> String {
        if !m.senderName.isEmpty { return m.senderName }
        return c?.participant(id: m.senderId)?.displayName ?? ""
    }

    /// Whether a bubble offers reactions (v1 BubbleRow.canReact).
    static func canReact(_ m: Message, readOnly: Bool) -> Bool {
        !m.isPending && !m.isInfo && !m.deleted && !readOnly
    }
}
