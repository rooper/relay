import Foundation

// Shapes from docs/API.md. Go's `omitempty` drops zero values, so strings,
// bools and arrays decode as their zero value when absent. Required identity
// fields (id, seq, conversation_id, ts) must be present or decoding fails.

public struct HubStatus: Codable, Equatable, Sendable {
    public struct Backfill: Codable, Equatable, Sendable {
        public var running: Bool
        public var conversationsTotal: Int
        public var conversationsDone: Int
        public var messages: Int
        /// Why loading is waiting right now (phone offline, battery low, …). Not an error.
        public var paused: String
        /// A real failure while loading history.
        public var error: String

        public init(running: Bool = false, conversationsTotal: Int = 0, conversationsDone: Int = 0, messages: Int = 0,
                    paused: String = "", error: String = "") {
            self.running = running
            self.conversationsTotal = conversationsTotal
            self.conversationsDone = conversationsDone
            self.messages = messages
            self.paused = paused
            self.error = error
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
            conversationsTotal = try c.decodeIfPresent(Int.self, forKey: .conversationsTotal) ?? 0
            conversationsDone = try c.decodeIfPresent(Int.self, forKey: .conversationsDone) ?? 0
            messages = try c.decodeIfPresent(Int.self, forKey: .messages) ?? 0
            paused = try c.decodeIfPresent(String.self, forKey: .paused) ?? ""
            error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        }
    }

    public var state: String
    public var error: String
    public var qrUrl: String
    /// Google-account pairing: the emoji to tap on the phone.
    public var pairEmoji: String
    public var phoneResponding: Bool
    public var browserActive: Bool
    public var browserInactiveReason: String
    public var phoneBatteryLow: Bool
    public var backfill: Backfill
    public var seq: Int64

    public init(state: String, error: String = "", qrUrl: String = "", pairEmoji: String = "", phoneResponding: Bool = true,
                browserActive: Bool = true, browserInactiveReason: String = "", phoneBatteryLow: Bool = false,
                backfill: Backfill = Backfill(), seq: Int64 = 0) {
        self.state = state
        self.error = error
        self.qrUrl = qrUrl
        self.pairEmoji = pairEmoji
        self.phoneResponding = phoneResponding
        self.browserActive = browserActive
        self.browserInactiveReason = browserInactiveReason
        self.phoneBatteryLow = phoneBatteryLow
        self.backfill = backfill
        self.seq = seq
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decode(String.self, forKey: .state)
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        qrUrl = try c.decodeIfPresent(String.self, forKey: .qrUrl) ?? ""
        pairEmoji = try c.decodeIfPresent(String.self, forKey: .pairEmoji) ?? ""
        // Absent liveness flags mean "no problem reported", matching Go zero values
        // only for the negative-sense field; the positive-sense ones default true.
        phoneResponding = try c.decodeIfPresent(Bool.self, forKey: .phoneResponding) ?? true
        browserActive = try c.decodeIfPresent(Bool.self, forKey: .browserActive) ?? true
        browserInactiveReason = try c.decodeIfPresent(String.self, forKey: .browserInactiveReason) ?? ""
        phoneBatteryLow = try c.decodeIfPresent(Bool.self, forKey: .phoneBatteryLow) ?? false
        backfill = try c.decodeIfPresent(Backfill.self, forKey: .backfill) ?? Backfill()
        seq = try c.decodeIfPresent(Int64.self, forKey: .seq) ?? 0
    }
}

public struct Participant: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var firstName: String
    public var number: String
    public var formattedNumber: String
    public var isMe: Bool
    public var avatarColor: String

    public init(id: String, name: String = "", firstName: String = "", number: String = "",
                formattedNumber: String = "", isMe: Bool = false, avatarColor: String = "") {
        self.id = id
        self.name = name
        self.firstName = firstName
        self.number = number
        self.formattedNumber = formattedNumber
        self.isMe = isMe
        self.avatarColor = avatarColor
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        firstName = try c.decodeIfPresent(String.self, forKey: .firstName) ?? ""
        number = try c.decodeIfPresent(String.self, forKey: .number) ?? ""
        formattedNumber = try c.decodeIfPresent(String.self, forKey: .formattedNumber) ?? ""
        isMe = try c.decodeIfPresent(Bool.self, forKey: .isMe) ?? false
        avatarColor = try c.decodeIfPresent(String.self, forKey: .avatarColor) ?? ""
    }

    /// Best human label: contact name, else formatted number, else raw number.
    public var displayName: String {
        if !name.isEmpty { return name }
        if !formattedNumber.isEmpty { return formattedNumber }
        if !number.isEmpty { return number }
        return "Unknown"
    }
}

public struct Conversation: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var seq: Int64
    public var name: String
    public var isGroup: Bool
    public var `protocol`: String
    public var status: String
    public var readOnly: Bool
    public var unread: Bool
    public var pinned: Bool
    public var lastTs: Int64
    public var snippet: String
    public var snippetFromMe: Bool
    public var snippetSender: String
    public var avatarColor: String
    public var participants: [Participant]
    public var deleted: Bool
    /// Marked unread in Relay (the phone can't store that); `unread` includes it.
    public var markedUnread: Bool
    /// Alerts hidden in Relay.
    public var muted: Bool
    /// Filled from the latest message when the hub's snippet is empty (photos etc.). Local only.
    public var fallbackSnippet: String = ""

    public init(id: String, seq: Int64, name: String = "", isGroup: Bool = false, protocol: String = "sms",
                status: String = "active", readOnly: Bool = false, unread: Bool = false, pinned: Bool = false,
                lastTs: Int64 = 0, snippet: String = "", snippetFromMe: Bool = false, snippetSender: String = "",
                avatarColor: String = "", participants: [Participant] = [], deleted: Bool = false,
                markedUnread: Bool = false, muted: Bool = false) {
        self.id = id
        self.seq = seq
        self.name = name
        self.isGroup = isGroup
        self.protocol = `protocol`
        self.status = status
        self.readOnly = readOnly
        self.unread = unread
        self.pinned = pinned
        self.lastTs = lastTs
        self.snippet = snippet
        self.snippetFromMe = snippetFromMe
        self.snippetSender = snippetSender
        self.avatarColor = avatarColor
        self.participants = participants
        self.deleted = deleted
        self.markedUnread = markedUnread
        self.muted = muted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        seq = try c.decode(Int64.self, forKey: .seq)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        isGroup = try c.decodeIfPresent(Bool.self, forKey: .isGroup) ?? false
        `protocol` = try c.decodeIfPresent(String.self, forKey: .protocol) ?? "sms"
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "other"
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        unread = try c.decodeIfPresent(Bool.self, forKey: .unread) ?? false
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        lastTs = try c.decodeIfPresent(Int64.self, forKey: .lastTs) ?? 0
        snippet = try c.decodeIfPresent(String.self, forKey: .snippet) ?? ""
        snippetFromMe = try c.decodeIfPresent(Bool.self, forKey: .snippetFromMe) ?? false
        snippetSender = try c.decodeIfPresent(String.self, forKey: .snippetSender) ?? ""
        avatarColor = try c.decodeIfPresent(String.self, forKey: .avatarColor) ?? ""
        participants = try c.decodeIfPresent([Participant].self, forKey: .participants) ?? []
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        markedUnread = try c.decodeIfPresent(Bool.self, forKey: .markedUnread) ?? false
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
    }

    /// What the sidebar shows under the name.
    public var preview: String { snippet.isEmpty ? fallbackSnippet : snippet }

    public var otherParticipants: [Participant] { participants.filter { !$0.isMe } }

    public var displayName: String {
        if !name.isEmpty { return name }
        let others = otherParticipants
        if others.isEmpty { return "Unknown" }
        return others.map { $0.displayName }.joined(separator: ", ")
    }

    public var isVisibleInInbox: Bool { !deleted && status == "active" }
    public var isArchived: Bool { !deleted && status == "archived" }
    public var isRCS: Bool { `protocol` == "rcs" }

    public func participant(id: String) -> Participant? {
        participants.first { $0.id == id }
    }
}

extension Attachment {
    /// Short label for previews and notifications.
    public static func label(kind: String, name: String) -> String {
        switch kind {
        case "image": return "📷 Photo"
        case "video": return "🎥 Video"
        case "audio": return "🎤 Audio message"
        default: return "📎 " + (name.isEmpty ? "Attachment" : name)
        }
    }
}

public struct Attachment: Codable, Equatable, Hashable, Sendable {
    public var index: Int
    public var kind: String
    public var mime: String
    public var name: String
    public var size: Int64
    public var width: Int
    public var height: Int
    public var hasThumbnail: Bool

    public init(index: Int, kind: String, mime: String = "", name: String = "", size: Int64 = 0,
                width: Int = 0, height: Int = 0, hasThumbnail: Bool = false) {
        self.index = index
        self.kind = kind
        self.mime = mime
        self.name = name
        self.size = size
        self.width = width
        self.height = height
        self.hasThumbnail = hasThumbnail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = try c.decode(Int.self, forKey: .index)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "file"
        mime = try c.decodeIfPresent(String.self, forKey: .mime) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        size = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 0
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 0
        hasThumbnail = try c.decodeIfPresent(Bool.self, forKey: .hasThumbnail) ?? false
    }
}

public struct Reaction: Codable, Equatable, Hashable, Sendable {
    public var emoji: String
    public var participantIds: [String]
    public var fromMe: Bool

    public init(emoji: String, participantIds: [String] = [], fromMe: Bool = false) {
        self.emoji = emoji
        self.participantIds = participantIds
        self.fromMe = fromMe
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        emoji = try c.decode(String.self, forKey: .emoji)
        participantIds = try c.decodeIfPresent([String].self, forKey: .participantIds) ?? []
        fromMe = try c.decodeIfPresent(Bool.self, forKey: .fromMe) ?? false
    }
}

public enum Reactions {
    /// What tapping `emoji` does: the action to send to the hub and the
    /// reactions to show right away. Tapping your current reaction removes
    /// it; tapping another one switches to it.
    public static func toggle(_ emoji: String, in reactions: [Reaction], me: String) -> (action: String, result: [Reaction]) {
        let mine = reactions.first { $0.fromMe }
        let action = mine?.emoji == emoji ? "remove" : (mine == nil ? "add" : "switch")
        var out: [Reaction] = reactions.compactMap { r in
            guard r.fromMe else { return r }
            var r = r
            r.fromMe = false
            r.participantIds.removeAll { $0 == me }
            return r.participantIds.isEmpty ? nil : r
        }
        if action != "remove" {
            if let i = out.firstIndex(where: { $0.emoji == emoji }) {
                out[i].fromMe = true
                out[i].participantIds.append(me)
            } else {
                out.append(Reaction(emoji: emoji, participantIds: [me], fromMe: true))
            }
        }
        return (action, out)
    }

    /// Reactions by other people that are in `new` but weren't in `old`.
    /// `me` is your participant id (on your own messages, the sender id).
    public static func added(old: [Reaction], new: [Reaction], me: String) -> [(emoji: String, participantId: String)] {
        var before = Set<String>()
        for r in old { for p in r.participantIds { before.insert(r.emoji + "|" + p) } }
        var out: [(String, String)] = []
        for r in new {
            for p in r.participantIds where p != me && !before.contains(r.emoji + "|" + p) {
                out.append((r.emoji, p))
            }
        }
        return out
    }
}

public struct Message: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var seq: Int64
    public var conversationId: String
    public var senderId: String
    public var senderName: String
    public var fromMe: Bool
    public var ts: Int64
    public var status: String
    public var statusText: String
    public var `protocol`: String
    public var text: String
    public var subject: String
    public var attachments: [Attachment]
    public var reactions: [Reaction]
    public var replyToId: String
    public var tmpId: String
    public var deleted: Bool

    public init(id: String, seq: Int64, conversationId: String, senderId: String = "", senderName: String = "",
                fromMe: Bool = false, ts: Int64, status: String = "received", statusText: String = "",
                protocol: String = "sms", text: String = "", subject: String = "", attachments: [Attachment] = [],
                reactions: [Reaction] = [], replyToId: String = "", tmpId: String = "", deleted: Bool = false) {
        self.id = id
        self.seq = seq
        self.conversationId = conversationId
        self.senderId = senderId
        self.senderName = senderName
        self.fromMe = fromMe
        self.ts = ts
        self.status = status
        self.statusText = statusText
        self.protocol = `protocol`
        self.text = text
        self.subject = subject
        self.attachments = attachments
        self.reactions = reactions
        self.replyToId = replyToId
        self.tmpId = tmpId
        self.deleted = deleted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        seq = try c.decode(Int64.self, forKey: .seq)
        conversationId = try c.decode(String.self, forKey: .conversationId)
        senderId = try c.decodeIfPresent(String.self, forKey: .senderId) ?? ""
        senderName = try c.decodeIfPresent(String.self, forKey: .senderName) ?? ""
        fromMe = try c.decodeIfPresent(Bool.self, forKey: .fromMe) ?? false
        ts = try c.decode(Int64.self, forKey: .ts)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "received"
        statusText = try c.decodeIfPresent(String.self, forKey: .statusText) ?? ""
        `protocol` = try c.decodeIfPresent(String.self, forKey: .protocol) ?? "sms"
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        subject = try c.decodeIfPresent(String.self, forKey: .subject) ?? ""
        attachments = try c.decodeIfPresent([Attachment].self, forKey: .attachments) ?? []
        reactions = try c.decodeIfPresent([Reaction].self, forKey: .reactions) ?? []
        replyToId = try c.decodeIfPresent(String.self, forKey: .replyToId) ?? ""
        tmpId = try c.decodeIfPresent(String.self, forKey: .tmpId) ?? ""
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
    }

    public var date: Date { Date(timeIntervalSince1970: TimeInterval(ts) / 1_000_000) }
    public var isInfo: Bool { status == "info" }
    public var isFailed: Bool { status == "failed" }
    public var isPending: Bool { id.hasPrefix("tmp:") }
    public var isRCS: Bool { `protocol` == "rcs" }
}

public struct SyncPage: Codable, Sendable {
    public var conversations: [Conversation]
    public var messages: [Message]
    public var next: Int64
    public var more: Bool

    public init(conversations: [Conversation], messages: [Message], next: Int64, more: Bool) {
        self.conversations = conversations
        self.messages = messages
        self.next = next
        self.more = more
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversations = try c.decodeIfPresent([Conversation].self, forKey: .conversations) ?? []
        messages = try c.decodeIfPresent([Message].self, forKey: .messages) ?? []
        next = try c.decode(Int64.self, forKey: .next)
        more = try c.decodeIfPresent(Bool.self, forKey: .more) ?? false
    }
}

public struct SendResponse: Codable, Sendable {
    public var tmpId: String
    public var messageId: String
}

public struct TypingEvent: Codable, Sendable {
    public var conversationId: String
    public var participantId: String
    public var typing: Bool
}

public struct HelloEvent: Codable, Sendable {
    public var seq: Int64
    public var status: HubStatus?
}

public struct SeqEvent: Codable, Sendable {
    public var seq: Int64
}

public enum JSONCoding {
    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }
}
