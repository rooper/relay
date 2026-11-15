import Foundation

/// One row in the rendered thread.
public enum ThreadItem: Identifiable {
    case timestamp(id: String, date: Date)
    case info(Message)
    case bubble(Message, BubbleFlags)

    public var id: String {
        switch self {
        case .timestamp(let id, _): return id
        case .info(let m): return m.id
        case .bubble(let m, _): return m.id
        }
    }
}

public struct BubbleFlags: Hashable, Sendable {
    public init() {}
    public var showSenderName = false
    public var showAvatar = false     // group chats: avatar beside the last bubble of a run
    public var tail = true            // last bubble of a run
    public var startsRun = true
    public var statusLine: String?    // "Delivered" / "Read" under the last outgoing message
}

public enum ThreadLayout {
    public static let gap: Int64 = 15 * 60 * 1_000_000
    public static let runGap: Int64 = 2 * 60 * 1_000_000

    public static func items(for messages: [Message], isGroup: Bool) -> [ThreadItem] {
        var out: [ThreadItem] = []
        out.reserveCapacity(messages.count + 16)
        let lastOutgoing = messages.lastIndex { $0.fromMe && !$0.isInfo }
        for (i, m) in messages.enumerated() {
            let prev = i > 0 ? messages[i - 1] : nil
            let next = i + 1 < messages.count ? messages[i + 1] : nil
            let needsStamp = prev == nil || m.ts - prev!.ts > gap
            if needsStamp {
                out.append(.timestamp(id: "ts-\(m.id)", date: m.date))
            }
            if m.isInfo {
                out.append(.info(m))
                continue
            }
            func sameRun(_ a: Message?, _ b: Message) -> Bool {
                guard let a, !a.isInfo else { return false }
                return a.fromMe == b.fromMe && a.senderId == b.senderId && abs(b.ts - a.ts) <= runGap
            }
            let startsRun = needsStamp || !sameRun(prev, m)
            let nextStamp = next.map { $0.ts - m.ts > gap } ?? false
            let endsRun = next == nil || nextStamp || !sameRun(m, next!) || next!.isInfo
            var flags = BubbleFlags()
            flags.startsRun = startsRun
            flags.tail = endsRun
            flags.showSenderName = isGroup && !m.fromMe && startsRun
            flags.showAvatar = isGroup && !m.fromMe && endsRun
            if i == lastOutgoing {
                switch m.status {
                case "read": flags.statusLine = "Read"
                case "delivered": flags.statusLine = "Delivered"
                case "sent": flags.statusLine = "Sent"
                case "sending": flags.statusLine = "Sending…"
                default: flags.statusLine = nil
                }
            }
            out.append(.bubble(m, flags))
        }
        return out
    }
}
