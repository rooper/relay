import Foundation
import RelayCore

/// Deterministic fake data for lab scenarios and fakes. Never real messages.
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

public enum Synthetic {
    static let first = ["Ann", "Ben", "Cara", "Dev", "Eli", "Fay", "Gus", "Hana", "Ivo", "Jun", "Kai", "Lena", "Moe", "Nia", "Oz", "Pia"]
    static let last = ["Fake", "Sample", "Tester", "Demo", "Mock", "Lab"]
    static let colors = ["#e57373", "#64b5f6", "#81c784", "#ffb74d", "#ba68c8", "#4db6ac", ""]
    static let words = "the a to and lunch later tomorrow ok sounds good see you there running late call me back park dinner photo meeting traffic weekend thanks yes no maybe tonight game".split(separator: " ").map(String.init)

    /// Hard cases every surface must survive.
    public static let pathologicalTexts: [String] = [
        String(repeating: "Long message with many words that wraps across a great many lines. ", count: 75),   // ~5,000 chars
        "https://example.com/" + String(repeating: "x", count: 2_000),                                           // no-space URL
        "😂", "❤️👍🎉", "👨‍👩‍👧‍👦",                                                                                // jumbo / ZWJ
        "مرحبا كيف حالك؟ هذا نص عربي طويل لاختبار الاتجاه من اليمين إلى اليسار",                                     // RTL
        "これは日本語のテキストです。折り返しのテストをしています。漢字とかなが混在しています。",                         // CJK
        "Z̷̢̛͔̈a̸̡̛͖l̵̨̛͓g̶̢̛͔ơ̷̢͔ text with combining marks",
        "line one\n\n\nline four after blank lines\n",
        "",
        String(repeating: "a", count: 1),
        "Tabs\tand\tcontrol\u{0007}chars and a zero width\u{200B}space",
    ]

    public static func participant(_ i: Int, rng: inout SplitMix64) -> Participant {
        let name = "\(first[i % first.count]) \(last[(i / first.count) % last.count])\(i >= first.count * last.count ? " \(i)" : "")"
        let num = String(format: "+1555%07d", i)
        return Participant(id: "p\(i)", name: Int.random(in: 0..<10, using: &rng) == 0 ? "" : name,
                           number: num, formattedNumber: "(555) \(String(format: "%03d-%04d", i / 10000 % 1000, i % 10000))",
                           avatarColor: colors[Int.random(in: 0..<colors.count, using: &rng)])
    }

    public static let me = Participant(id: "me", name: "Me", number: "+15550000000", isMe: true)

    /// `count` conversations, newest first; every 9th a group (sizes up to 50), a few pinned/muted/unread.
    public static func conversations(count: Int, seed: UInt64 = 1, now: Date = Date()) -> [Conversation] {
        var rng = SplitMix64(seed: seed)
        var out: [Conversation] = []
        out.reserveCapacity(count)
        let nowUs = Int64(now.timeIntervalSince1970 * 1_000_000)
        for i in 0..<count {
            let isGroup = i % 9 == 4
            let size = isGroup ? (i % 27 == 4 ? 50 : Int.random(in: 2...8, using: &rng)) : 1
            var parts = [me]
            for k in 0..<size { parts.append(participant(i * 7 + k, rng: &rng)) }
            let ago = Int64(i) * 3_600_000_000 + Int64.random(in: 0..<3_600_000_000, using: &rng)
            let snippet = i % 13 == 0 ? pathologicalTexts[i / 13 % pathologicalTexts.count] : sentence(&rng)
            out.append(Conversation(
                id: "c\(i)", seq: Int64(count - i), name: isGroup ? "Group \(i)" : "", isGroup: isGroup,
                protocol: i % 3 == 0 ? "sms" : "rcs", status: "active", readOnly: i % 97 == 50,
                unread: i % 5 == 0, pinned: i < 4, lastTs: nowUs - ago, snippet: snippet,
                snippetFromMe: i % 4 == 1, snippetSender: isGroup ? (parts.last?.displayName ?? "") : "",
                avatarColor: colors[i % colors.count], participants: parts, muted: i % 11 == 3))
        }
        return out
    }

    /// `count` messages for `c`, oldest first, ending at `c.lastTs`. Mixes runs,
    /// gaps (timestamp rows), info rows, replies, reactions, attachments,
    /// failed/pending/download states and the pathological texts.
    public static func messages(for c: Conversation, count: Int, seed: UInt64 = 2) -> [Message] {
        // FNV-1a of the id: String.hashValue is randomized per process.
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in c.id.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        var rng = SplitMix64(seed: seed ^ h)
        let others = c.otherParticipants
        var out: [Message] = []
        out.reserveCapacity(count)
        var ts = c.lastTs - Int64(count) * 90_000_000
        for j in 0..<count {
            ts += Int64.random(in: 0..<10, using: &rng) == 0 ? 3_600_000_000 : Int64.random(in: 5_000_000...120_000_000, using: &rng)
            let fromMe = Int.random(in: 0..<3, using: &rng) == 0
            let sender = fromMe ? me : (others.isEmpty ? me : others[Int.random(in: 0..<others.count, using: &rng)])
            var m = Message(id: "\(c.id)-m\(j)", seq: Int64(j + 1), conversationId: c.id, senderId: sender.id,
                            senderName: fromMe ? "" : sender.name, fromMe: fromMe, ts: ts,
                            status: fromMe ? "delivered" : "received", protocol: c.protocol, text: sentence(&rng))
            switch j % 41 {
            case 7: m.text = pathologicalTexts[(j / 41) % pathologicalTexts.count]
            case 11: m.status = "info"; m.text = "\(sender.displayName) changed the group name"
            case 13 where j > 3: m.replyToId = "\(c.id)-m\(j - 3)"
            case 17: m.reactions = [Reaction(emoji: "❤️", participantIds: others.prefix(3).map(\.id)),
                                    Reaction(emoji: "😂", participantIds: ["me"], fromMe: true)]
            case 19: m.attachments = [Attachment(index: 0, kind: "image", mime: "image/jpeg", name: "IMG_\(j).jpg",
                                                 size: 2_400_000, width: 3024, height: 4032, hasThumbnail: true)]
            case 23: m.attachments = [Attachment(index: 0, kind: "file", mime: "application/pdf", name: "Document \(j).pdf", size: 120_000)]
            case 29 where fromMe: m.status = "failed"; m.statusText = "Carrier rejected the message"
            case 31 where !fromMe: m.status = "pending_download"; m.text = ""
            case 37: m.subject = "Subject line \(j)"
            default: break
            }
            out.append(m)
        }
        if let i = out.lastIndex(where: { $0.fromMe && !$0.isInfo }) { out[i].status = "read" }
        // Shift so the newest message is exactly at c.lastTs (never in the future).
        if let last = out.last {
            let shift = c.lastTs - last.ts
            for i in out.indices { out[i].ts += shift }
        }
        return out
    }

    public static func sentence(_ rng: inout SplitMix64) -> String {
        let n = Int.random(in: 1...(Int.random(in: 0..<6, using: &rng) == 0 ? 60 : 14), using: &rng)
        return (0..<n).map { _ in words[Int.random(in: 0..<words.count, using: &rng)] }.joined(separator: " ")
    }
}

// MARK: - Pathological conversations

/// One conversation with its messages (oldest first).
public struct SyntheticSample: Sendable {
    public var conversation: Conversation
    public var messages: [Message]

    public init(conversation: Conversation, messages: [Message]) {
        self.conversation = conversation
        self.messages = messages
    }
}

public extension Synthetic {
    /// Ids of the pathological conversations (`relay-hub seed --fuzz` has the same shapes).
    enum FuzzID {
        /// 15-person SMS group, 13 messages, 4 with reactions, one 885 characters (the 2026-11-13 layout loop).
        public static let c8 = "x-c8"
        /// 50 other people, so a very long generated title and many senders.
        public static let group50 = "x-group50"
        /// One message with 200 different reactions, one reacted to by 200 people.
        public static let reactions200 = "x-reactions200"
        /// Images 30000×30000, 20000×200, 200×20000, unknown size; a 500-character file name.
        public static let hugeImages = "x-huge-images"
        /// 300 replies: chains, replies to messages outside any window, replies to replies.
        public static let replies = "x-replies"
        /// Every `pathologicalTexts` entry, plus emoji-only and jumbo emoji.
        public static let texts = "x-texts"
        /// 10,000 messages (thread paging, ensureLoaded at depth).
        public static let big = "x-big10k"

        public static let all = [c8, group50, reactions200, hugeImages, replies, texts, big]
    }

    /// All pathological conversations, newest first, ending `now`.
    static func fuzz(now: Date = Date(), bigThread bigCount: Int = 10_000) -> [SyntheticSample] {
        [c8Shape(now: now.addingTimeInterval(-600)),
         group50(now: now.addingTimeInterval(-1_800)),
         reactions200(now: now.addingTimeInterval(-3_600)),
         hugeImages(now: now.addingTimeInterval(-7_200)),
         manyReplies(now: now.addingTimeInterval(-10_800)),
         texts(now: now.addingTimeInterval(-14_400)),
         bigThread(count: bigCount, now: now.addingTimeInterval(-18_000))]
    }

    private static func micros(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1_000_000) }

    private static func finish(_ c: inout Conversation, _ msgs: [Message]) {
        guard let last = msgs.last else { return }
        c.lastTs = last.ts
        c.snippet = last.text
        c.snippetFromMe = last.fromMe
        c.snippetSender = last.fromMe ? "" : last.senderName
    }

    /// The shape of the chat that sent v1's thread view into a layout loop.
    static func c8Shape(now: Date = Date()) -> SyntheticSample {
        let cid = FuzzID.c8
        var parts = [me]
        for i in 0..<14 {
            let n = String(format: "+1555%07d", 3_000_000 + i)
            parts.append(Participant(id: "x8\(i)", name: "Group Member \(i)", firstName: "Member", number: n,
                                     formattedNumber: n, avatarColor: "#5e35b1"))
        }
        let long = String(String(repeating: "This is a long announcement to the whole group with details about the plan. ", count: 12).prefix(885))
        var msgs: [Message] = []
        for j in 0..<13 {
            let sender = parts[1 + (j * 5) % 14]
            var m = Message(id: "\(cid)-m\(j)", seq: Int64(j + 1), conversationId: cid, senderId: sender.id,
                            senderName: sender.name, ts: micros(now) - Int64(13 - j) * 9 * 60_000_000,
                            status: "received", protocol: "mms", text: j == 4 ? long : "group message \(j)")
            if j % 4 == 1 { m.senderId = "me"; m.senderName = ""; m.fromMe = true; m.status = "delivered" }
            if [2, 4, 7, 11].contains(j) {
                m.reactions = [Reaction(emoji: "👍", participantIds: ["x81", "me"], fromMe: j == 4),
                               Reaction(emoji: "😂", participantIds: ["x85"])]
            }
            msgs.append(m)
        }
        var c = Conversation(id: cid, seq: 1, name: "Group Member 0, Group Member 1", isGroup: true, protocol: "sms",
                             avatarColor: "#5e35b1", participants: parts)
        finish(&c, msgs)
        return SyntheticSample(conversation: c, messages: msgs)
    }

    static func group50(now: Date = Date()) -> SyntheticSample {
        let cid = FuzzID.group50
        var rng = SplitMix64(seed: 50)
        var parts = [me]
        for i in 0..<50 { parts.append(participant(5_000 + i, rng: &rng)) }
        let others = Array(parts.dropFirst())
        var msgs: [Message] = []
        let start = micros(now) - 120 * 70_000_000
        for j in 0..<120 {
            let fromMe = j % 7 == 3
            let s = fromMe ? me : others[(j * 13) % others.count]
            msgs.append(Message(id: "\(cid)-m\(j)", seq: Int64(j + 1), conversationId: cid, senderId: s.id,
                                senderName: fromMe ? "" : s.name, fromMe: fromMe, ts: start + Int64(j) * 70_000_000,
                                status: fromMe ? "read" : "received", protocol: "rcs", text: sentence(&rng)))
        }
        var c = Conversation(id: cid, seq: 1, isGroup: true, protocol: "rcs", avatarColor: "#00897b", participants: parts)
        finish(&c, msgs)
        return SyntheticSample(conversation: c, messages: msgs)
    }

    static func reactions200(now: Date = Date()) -> SyntheticSample {
        let cid = FuzzID.reactions200
        var rng = SplitMix64(seed: 200)
        var parts = [me]
        for i in 0..<60 { parts.append(participant(6_000 + i, rng: &rng)) }
        let ids = parts.dropFirst().map(\.id)
        // 200 different emoji (U+1F400…U+1F4C7 are all emoji), one person each.
        var distinct: [Reaction] = []
        for i in 0..<200 {
            let emoji = Unicode.Scalar(0x1F400 + i).map { String(Character($0)) } ?? "❤️"
            distinct.append(Reaction(emoji: emoji, participantIds: [ids[i % ids.count]], fromMe: i == 7))
        }
        // One emoji from 200 people (most aren't in the participant list: "Someone").
        let crowd = [Reaction(emoji: "❤️", participantIds: (0..<200).map { $0 < ids.count ? ids[$0] : "gone\($0)" })]
        let base = micros(now) - 20 * 60_000_000
        var msgs: [Message] = []
        for j in 0..<20 {
            let s = parts[1 + j % ids.count]
            var m = Message(id: "\(cid)-m\(j)", seq: Int64(j + 1), conversationId: cid, senderId: s.id, senderName: s.name,
                            ts: base + Int64(j) * 60_000_000, protocol: "rcs", text: "reaction test \(j)")
            if j == 5 { m.reactions = distinct }
            if j == 12 { m.reactions = crowd }
            if j == 19 { m.reactions = distinct + crowd }
            msgs.append(m)
        }
        var c = Conversation(id: cid, seq: 1, name: "Reactions 200", isGroup: true, protocol: "rcs",
                             avatarColor: "#c62828", participants: parts)
        finish(&c, msgs)
        return SyntheticSample(conversation: c, messages: msgs)
    }

    static func hugeImages(now: Date = Date()) -> SyntheticSample {
        let cid = FuzzID.hugeImages
        let other = Participant(id: "x-img", name: "Huge Images", number: "+15550199001", avatarColor: "#ef6c00")
        let shapes: [Attachment] = [
            Attachment(index: 0, kind: "image", mime: "image/png", name: "square.png", size: 900_000_000, width: 30_000, height: 30_000, hasThumbnail: true),
            Attachment(index: 0, kind: "image", mime: "image/jpeg", name: "panorama.jpg", size: 40_000_000, width: 20_000, height: 200, hasThumbnail: true),
            Attachment(index: 0, kind: "image", mime: "image/jpeg", name: "tall.jpg", size: 40_000_000, width: 200, height: 20_000, hasThumbnail: true),
            Attachment(index: 0, kind: "image", mime: "image/jpeg", name: "", size: 0, width: 0, height: 0, hasThumbnail: false),
            Attachment(index: 0, kind: "image", mime: "image/gif", name: "pixel.gif", size: 43, width: 1, height: 1, hasThumbnail: true),
            Attachment(index: 0, kind: "video", mime: "video/mp4", name: "wide.mp4", size: 2_000_000_000, width: 16_000, height: 9_000, hasThumbnail: true),
            Attachment(index: 0, kind: "file", mime: "application/pdf", name: String(repeating: "very long file name ", count: 25) + ".pdf", size: 1),
        ]
        let base = micros(now) - Int64(shapes.count + 1) * 60_000_000
        var msgs: [Message] = []
        for (j, a) in shapes.enumerated() {
            msgs.append(Message(id: "\(cid)-m\(j)", seq: Int64(j + 1), conversationId: cid, senderId: other.id,
                                senderName: other.name, ts: base + Int64(j) * 60_000_000, protocol: "rcs", attachments: [a]))
        }
        // Several attachments in one message.
        msgs.append(Message(id: "\(cid)-m\(shapes.count)", seq: Int64(shapes.count + 1), conversationId: cid, senderId: "me",
                            fromMe: true, ts: base + Int64(shapes.count) * 60_000_000, status: "delivered", protocol: "rcs",
                            text: "all of them", attachments: shapes.enumerated().map { i, a in var b = a; b.index = i; return b }))
        var c = Conversation(id: cid, seq: 1, protocol: "rcs", avatarColor: "#ef6c00", participants: [me, other])
        finish(&c, msgs)
        c.snippet = ""   // photo previews come from the attachments (fallbackSnippet)
        return SyntheticSample(conversation: c, messages: msgs)
    }

    static func manyReplies(now: Date = Date(), count: Int = 300) -> SyntheticSample {
        let cid = FuzzID.replies
        var rng = SplitMix64(seed: 300)
        let other = Participant(id: "x-rep", name: "Reply Chain", number: "+15550199002", avatarColor: "#1e88e5")
        let base = micros(now) - Int64(count) * 30_000_000
        var msgs: [Message] = []
        for j in 0..<count {
            let fromMe = j % 2 == 1
            var m = Message(id: "\(cid)-m\(j)", seq: Int64(j + 1), conversationId: cid, senderId: fromMe ? "me" : other.id,
                            senderName: fromMe ? "" : other.name, fromMe: fromMe, ts: base + Int64(j) * 30_000_000,
                            status: fromMe ? "delivered" : "received", protocol: "rcs", text: sentence(&rng))
            switch j % 5 {
            case 0 where j > 0: m.replyToId = "\(cid)-m\(j - 1)"                     // chain
            case 1: m.replyToId = "\(cid)-missing-\(j)"                                // not in the store
            case 2 where j > 250: m.replyToId = "\(cid)-m\(j - 250)"                   // far above the window
            case 3 where j > 3: m.replyToId = "\(cid)-m\(j - 3)"; m.text = String(repeating: "quoted reply ", count: 40)
            default: break
            }
            msgs.append(m)
        }
        var c = Conversation(id: cid, seq: 1, protocol: "rcs", avatarColor: "#1e88e5", participants: [me, other])
        finish(&c, msgs)
        return SyntheticSample(conversation: c, messages: msgs)
    }

    static func texts(now: Date = Date()) -> SyntheticSample {
        let cid = FuzzID.texts
        let other = Participant(id: "x-txt", name: "مرحبا 日本語 Ünïcødé", number: "+15550199003", avatarColor: "#8e24aa")
        let bodies = pathologicalTexts + ["😀", "👍🏽👍🏿", "🇺🇸🇯🇵🇧🇷", "🏳️‍🌈", String(repeating: "😂", count: 400),
                                          String(repeating: "W", count: 3_000)]
        let base = micros(now) - Int64(bodies.count) * 60_000_000
        var msgs: [Message] = []
        for (j, t) in bodies.enumerated() {
            let fromMe = j % 3 == 2
            msgs.append(Message(id: "\(cid)-m\(j)", seq: Int64(j + 1), conversationId: cid, senderId: fromMe ? "me" : other.id,
                                senderName: fromMe ? "" : other.name, fromMe: fromMe, ts: base + Int64(j) * 60_000_000,
                                status: fromMe ? "read" : "received", protocol: "rcs", text: t))
        }
        var c = Conversation(id: cid, seq: 1, protocol: "rcs", avatarColor: "#8e24aa", participants: [me, other])
        finish(&c, msgs)
        return SyntheticSample(conversation: c, messages: msgs)
    }

    static func bigThread(count: Int = 10_000, now: Date = Date()) -> SyntheticSample {
        let other = Participant(id: "x-big", name: "Big Thread", number: "+15550199004", avatarColor: "#43a047")
        var c = Conversation(id: FuzzID.big, seq: 1, protocol: "rcs", lastTs: micros(now), avatarColor: "#43a047",
                             participants: [me, other])
        let msgs = messages(for: c, count: count, seed: 10_000)
        finish(&c, msgs)
        return SyntheticSample(conversation: c, messages: msgs)
    }
}
