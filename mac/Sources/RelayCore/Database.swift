import Foundation
import GRDB

/// Local replica of the hub's rows. The UI reads only from here, so the app
/// opens instantly and search works with the hub unreachable.
public final class LocalStore: @unchecked Sendable {
    public let writer: any DatabaseWriter

    /// Opens (creating if needed) the store at `path`. Pass nil for an in-memory store (tests).
    public init(path: String?) throws {
        if let path {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                withIntermediateDirectories: true)
            var cfg = Configuration()
            cfg.foreignKeysEnabled = false
            writer = try DatabasePool(path: path, configuration: cfg)
        } else {
            writer = try DatabaseQueue()
        }
        try Self.migrator.migrate(writer)
    }

    public static func defaultPath() -> String {
        if let dev = DevEnv.dir { return dev.appendingPathComponent("relay.sqlite").path }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Relay", isDirectory: true).appendingPathComponent("relay.sqlite").path
    }

    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE meta (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);

                CREATE TABLE conversation (
                    id TEXT PRIMARY KEY NOT NULL,
                    seq INTEGER NOT NULL,
                    name TEXT NOT NULL,
                    isGroup INTEGER NOT NULL,
                    protocol TEXT NOT NULL,
                    status TEXT NOT NULL,
                    readOnly INTEGER NOT NULL,
                    unread INTEGER NOT NULL,
                    pinned INTEGER NOT NULL,
                    lastTs INTEGER NOT NULL,
                    snippet TEXT NOT NULL,
                    snippetFromMe INTEGER NOT NULL,
                    snippetSender TEXT NOT NULL,
                    avatarColor TEXT NOT NULL,
                    participantsJSON TEXT NOT NULL,
                    deleted INTEGER NOT NULL
                );
                CREATE INDEX conversation_lastTs ON conversation(lastTs);

                CREATE TABLE message (
                    rowid INTEGER PRIMARY KEY AUTOINCREMENT,
                    id TEXT NOT NULL UNIQUE,
                    seq INTEGER NOT NULL,
                    conversationId TEXT NOT NULL,
                    senderId TEXT NOT NULL,
                    senderName TEXT NOT NULL,
                    fromMe INTEGER NOT NULL,
                    ts INTEGER NOT NULL,
                    status TEXT NOT NULL,
                    statusText TEXT NOT NULL,
                    protocol TEXT NOT NULL,
                    text TEXT NOT NULL,
                    subject TEXT NOT NULL,
                    attachmentsJSON TEXT NOT NULL,
                    reactionsJSON TEXT NOT NULL,
                    replyToId TEXT NOT NULL,
                    tmpId TEXT NOT NULL,
                    deleted INTEGER NOT NULL
                );
                CREATE INDEX message_conv_ts ON message(conversationId, ts);

                CREATE VIRTUAL TABLE message_fts USING fts5(
                    text, subject,
                    content='message', content_rowid='rowid',
                    tokenize='unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER message_ai AFTER INSERT ON message BEGIN
                    INSERT INTO message_fts(rowid, text, subject) VALUES (new.rowid, new.text, new.subject);
                END;
                CREATE TRIGGER message_ad AFTER DELETE ON message BEGIN
                    INSERT INTO message_fts(message_fts, rowid, text, subject) VALUES ('delete', old.rowid, old.text, old.subject);
                END;
                CREATE TRIGGER message_au AFTER UPDATE OF text, subject ON message BEGIN
                    INSERT INTO message_fts(message_fts, rowid, text, subject) VALUES ('delete', old.rowid, old.text, old.subject);
                    INSERT INTO message_fts(rowid, text, subject) VALUES (new.rowid, new.text, new.subject);
                END;
                """)
        }
        m.registerMigration("v2-local-state") { db in
            try db.execute(sql: """
                ALTER TABLE conversation ADD COLUMN markedUnread INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE conversation ADD COLUMN muted INTEGER NOT NULL DEFAULT 0;
                """)
        }
        return m
    }

    // MARK: Sync cursor

    public func syncSeq() throws -> Int64 {
        try writer.read { db in try Self.syncSeq(db) }
    }

    static func syncSeq(_ db: Database) throws -> Int64 {
        let v = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'sync_seq'")
        return v.flatMap(Int64.init) ?? 0
    }

    public func meta(_ key: String) throws -> String? {
        try writer.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key])
        }
    }

    public func setMeta(_ key: String, _ value: String) throws {
        try writer.write { db in
            try db.execute(sql: "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                           arguments: [key, value])
        }
    }

    /// Clears everything (used when the hub URL changes to a different hub).
    public func resetAll() throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM message; DELETE FROM conversation; DELETE FROM meta;")
        }
    }

    // MARK: Applying sync pages

    public struct ApplyResult: Sendable {
        /// Messages that were not in the store before this page.
        public var inserted: [Message]
        public var next: Int64
        /// Someone else reacted to one of your messages (for notifications).
        public var reactionsToMine: [ReactionEvent] = []
    }

    public struct ReactionEvent: Sendable {
        public var message: Message
        public var emoji: String
        public var participantId: String

        public init(message: Message, emoji: String, participantId: String) {
            self.message = message
            self.emoji = emoji
            self.participantId = participantId
        }
    }

    /// Upserts one sync page and advances the cursor in a single transaction.
    /// Rows older than what we already hold (lower seq) are ignored.
    @discardableResult
    public func apply(_ page: SyncPage) throws -> ApplyResult {
        try writer.write { db in
            var inserted: [Message] = []
            var reactionsToMine: [ReactionEvent] = []
            for c in page.conversations {
                try Self.upsert(c, db)
            }
            for m in page.messages {
                let existing = try Row.fetchOne(db, sql: "SELECT seq, reactionsJSON FROM message WHERE id = ?", arguments: [m.id])
                let existingSeq: Int64? = existing?["seq"]
                if let existingSeq, existingSeq >= m.seq { continue }
                if m.fromMe, !m.reactions.isEmpty, let existing {
                    let json: String = existing["reactionsJSON"]
                    let old = (try? JSONCoding.decoder().decode([Reaction].self, from: Data(json.utf8))) ?? []
                    for (emoji, p) in Reactions.added(old: old, new: m.reactions, me: m.senderId) {
                        reactionsToMine.append(ReactionEvent(message: m, emoji: emoji, participantId: p))
                    }
                }
                try Self.upsert(m, db)
                if existingSeq == nil { inserted.append(m) }
            }
            let current = try Self.syncSeq(db)
            let next = max(current, page.next)
            try db.execute(sql: "INSERT INTO meta(key, value) VALUES('sync_seq', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                           arguments: [String(next)])
            return ApplyResult(inserted: inserted, next: next, reactionsToMine: reactionsToMine)
        }
    }

    static func upsert(_ c: Conversation, _ db: Database) throws {
        let participants = String(data: try JSONCoding.encoder().encode(c.participants), encoding: .utf8) ?? "[]"
        try db.execute(sql: """
            INSERT INTO conversation (id, seq, name, isGroup, protocol, status, readOnly, unread, pinned, lastTs,
                snippet, snippetFromMe, snippetSender, avatarColor, participantsJSON, deleted, markedUnread, muted)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                seq = excluded.seq, name = excluded.name, isGroup = excluded.isGroup, protocol = excluded.protocol,
                status = excluded.status, readOnly = excluded.readOnly, unread = excluded.unread,
                pinned = excluded.pinned, lastTs = excluded.lastTs, snippet = excluded.snippet,
                snippetFromMe = excluded.snippetFromMe, snippetSender = excluded.snippetSender,
                avatarColor = excluded.avatarColor, participantsJSON = excluded.participantsJSON,
                deleted = excluded.deleted, markedUnread = excluded.markedUnread, muted = excluded.muted
            WHERE excluded.seq >= conversation.seq
            """, arguments: [c.id, c.seq, c.name, c.isGroup, c.protocol, c.status, c.readOnly, c.unread, c.pinned,
                             c.lastTs, c.snippet, c.snippetFromMe, c.snippetSender, c.avatarColor, participants, c.deleted,
                             c.markedUnread, c.muted])
    }

    static func upsert(_ m: Message, _ db: Database) throws {
        // Most messages have neither; skip the encoder for them (same "[]" output).
        let atts = m.attachments.isEmpty ? "[]" : String(data: try JSONCoding.encoder().encode(m.attachments), encoding: .utf8) ?? "[]"
        let reacts = m.reactions.isEmpty ? "[]" : String(data: try JSONCoding.encoder().encode(m.reactions), encoding: .utf8) ?? "[]"
        try db.execute(sql: """
            INSERT INTO message (id, seq, conversationId, senderId, senderName, fromMe, ts, status, statusText,
                protocol, text, subject, attachmentsJSON, reactionsJSON, replyToId, tmpId, deleted)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                seq = excluded.seq, conversationId = excluded.conversationId, senderId = excluded.senderId,
                senderName = excluded.senderName, fromMe = excluded.fromMe, ts = excluded.ts,
                status = excluded.status, statusText = excluded.statusText, protocol = excluded.protocol,
                text = excluded.text, subject = excluded.subject, attachmentsJSON = excluded.attachmentsJSON,
                reactionsJSON = excluded.reactionsJSON, replyToId = excluded.replyToId, tmpId = excluded.tmpId,
                deleted = excluded.deleted
            """, arguments: [m.id, m.seq, m.conversationId, m.senderId, m.senderName, m.fromMe, m.ts, m.status,
                             m.statusText, m.protocol, m.text, m.subject, atts, reacts, m.replyToId, m.tmpId, m.deleted])
    }

    // MARK: Row mapping

    static func conversation(_ row: Row) -> Conversation {
        let pjson: String = row["participantsJSON"]
        let participants = ParticipantsCache.shared.decode(pjson)
        return Conversation(
            id: row["id"], seq: row["seq"], name: row["name"], isGroup: row["isGroup"], protocol: row["protocol"],
            status: row["status"], readOnly: row["readOnly"], unread: row["unread"], pinned: row["pinned"],
            lastTs: row["lastTs"], snippet: row["snippet"], snippetFromMe: row["snippetFromMe"],
            snippetSender: row["snippetSender"], avatarColor: row["avatarColor"], participants: participants,
            deleted: row["deleted"], markedUnread: row["markedUnread"], muted: row["muted"])
    }

    static func message(_ row: Row) -> Message {
        let ajson: String = row["attachmentsJSON"]
        let rjson: String = row["reactionsJSON"]
        // "[]" for most rows: no decoder needed.
        return Message(
            id: row["id"], seq: row["seq"], conversationId: row["conversationId"], senderId: row["senderId"],
            senderName: row["senderName"], fromMe: row["fromMe"], ts: row["ts"], status: row["status"],
            statusText: row["statusText"], protocol: row["protocol"], text: row["text"], subject: row["subject"],
            attachments: ajson == "[]" ? [] : (try? JSONCoding.decoder().decode([Attachment].self, from: Data(ajson.utf8))) ?? [],
            reactions: rjson == "[]" ? [] : (try? JSONCoding.decoder().decode([Reaction].self, from: Data(rjson.utf8))) ?? [],
            replyToId: row["replyToId"], tmpId: row["tmpId"], deleted: row["deleted"])
    }

    /// `message(_:)` for many rows of one query: column positions are looked
    /// up once instead of by name on every row (a 10k-message window is ~3× faster).
    static func messages(_ rows: [Row]) -> [Message] {
        guard let first = rows.first else { return [] }
        let names = Array(first.columnNames)
        let cols = ["id", "seq", "conversationId", "senderId", "senderName", "fromMe", "ts", "status", "statusText",
                    "protocol", "text", "subject", "attachmentsJSON", "reactionsJSON", "replyToId", "tmpId", "deleted"]
        let idx = cols.compactMap { c in names.firstIndex(of: c) }
        guard idx.count == cols.count else { return rows.map(message) }
        let (iId, iSeq, iConv, iSender, iSenderName, iFromMe, iTs, iStatus, iStatusText) =
            (idx[0], idx[1], idx[2], idx[3], idx[4], idx[5], idx[6], idx[7], idx[8])
        let (iProto, iText, iSubject, iAtts, iReacts, iReply, iTmp, iDeleted) =
            (idx[9], idx[10], idx[11], idx[12], idx[13], idx[14], idx[15], idx[16])
        return rows.map { row in
            let ajson: String = row[iAtts]
            let rjson: String = row[iReacts]
            return Message(
                id: row[iId], seq: row[iSeq], conversationId: row[iConv], senderId: row[iSender],
                senderName: row[iSenderName], fromMe: row[iFromMe], ts: row[iTs], status: row[iStatus],
                statusText: row[iStatusText], protocol: row[iProto], text: row[iText], subject: row[iSubject],
                attachments: ajson == "[]" ? [] : (try? JSONCoding.decoder().decode([Attachment].self, from: Data(ajson.utf8))) ?? [],
                reactions: rjson == "[]" ? [] : (try? JSONCoding.decoder().decode([Reaction].self, from: Data(rjson.utf8))) ?? [],
                replyToId: row[iReply], tmpId: row[iTmp], deleted: row[iDeleted])
        }
    }

    /// Decoded participant lists by their JSON. The inbox re-reads every
    /// conversation on each change, and the lists rarely change.
    final class ParticipantsCache: @unchecked Sendable {
        static let shared = ParticipantsCache()
        private let lock = NSLock()
        private var decoded: [String: [Participant]] = [:]
        static let limit = 20_000

        func decode(_ json: String) -> [Participant] {
            lock.lock()
            if let hit = decoded[json] {
                lock.unlock()
                return hit
            }
            lock.unlock()
            let value = (try? JSONCoding.decoder().decode([Participant].self, from: Data(json.utf8))) ?? []
            lock.lock()
            if decoded.count >= Self.limit { decoded.removeAll(keepingCapacity: true) }
            decoded[json] = value
            lock.unlock()
            return value
        }
    }

    // MARK: Queries (usable inside ValueObservation)

    /// Inbox (active, not deleted) or archive, pinned first then newest.
    public static func fetchConversations(_ db: Database, archived: Bool = false) throws -> [Conversation] {
        let status = archived ? "archived" : "active"
        // latestAttachments fills the preview for chats whose last message is a
        // photo/file (Google sends no snippet for those).
        return try Row.fetchAll(db, sql: """
            SELECT c.*, CASE WHEN c.snippet = '' THEN
                (SELECT m.attachmentsJSON FROM message m WHERE m.conversationId = c.id AND m.deleted = 0
                 ORDER BY m.ts DESC, m.rowid DESC LIMIT 1) END AS latestAttachments
            FROM conversation c WHERE c.deleted = 0 AND c.status = ?
            ORDER BY c.pinned DESC, c.lastTs DESC
            """, arguments: [status]).map { row in
                var c = conversation(row)
                if let json: String = row["latestAttachments"], let data = json.data(using: .utf8),
                   let atts = try? JSONCoding.decoder().decode([Attachment].self, from: data), let a = atts.first {
                    c.fallbackSnippet = Attachment.label(kind: a.kind, name: a.name)
                }
                return c
            }
    }

    public static func fetchConversation(_ db: Database, id: String) throws -> Conversation? {
        try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id = ?", arguments: [id]).map(conversation)
    }

    public static func unreadCount(_ db: Database) throws -> Int {
        // Hidden-alert chats don't count toward the dock badge (like Messages).
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM conversation WHERE deleted = 0 AND status = 'active' AND unread = 1 AND muted = 0") ?? 0
    }

    public struct Thread: Sendable, Equatable {
        public var messages: [Message]          // oldest first
        public var hasEarlier: Bool
        public var repliedTo: [String: Message] // reply target id -> message

        public init(messages: [Message], hasEarlier: Bool, repliedTo: [String: Message]) {
            self.messages = messages
            self.hasEarlier = hasEarlier
            self.repliedTo = repliedTo
        }
    }

    /// The newest `limit` visible messages of a conversation, oldest first.
    public static func fetchThread(_ db: Database, conversationId: String, limit: Int) throws -> Thread {
        let rows = try Row.fetchAll(db, sql: """
            SELECT * FROM message WHERE conversationId = ? AND deleted = 0
            ORDER BY ts DESC, rowid DESC LIMIT ?
            """, arguments: [conversationId, limit + 1])
        var msgs = messages(rows)
        let hasEarlier = msgs.count > limit
        if hasEarlier { msgs.removeLast() }
        msgs.reverse()
        // Quoted messages: from the window when they're in it, else one extra query.
        let targets = Set(msgs.lazy.map(\.replyToId).filter { !$0.isEmpty })
        var replied: [String: Message] = [:]
        if !targets.isEmpty {
            for m in msgs where targets.contains(m.id) { replied[m.id] = m }
        }
        let wanted = targets.filter { replied[$0] == nil }
        if !wanted.isEmpty {
            let placeholders = Array(repeating: "?", count: wanted.count).joined(separator: ",")
            let extraRows = try Row.fetchAll(db, sql: "SELECT * FROM message WHERE id IN (\(placeholders))",
                                             arguments: StatementArguments(Array(wanted)))
            let extra = messages(extraRows)
            for m in extra { replied[m.id] = m }
        }
        return Thread(messages: msgs, hasEarlier: hasEarlier, repliedTo: replied)
    }

    /// How many visible messages in the conversation are at or after `messageId`
    /// (used to size the thread window so a search hit is loaded).
    public func messagesSince(messageId: String, conversationId: String) throws -> Int {
        try writer.read { db in
            guard let ts = try Int64.fetchOne(db, sql: "SELECT ts FROM message WHERE id = ?", arguments: [messageId]) else { return 0 }
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE conversationId = ? AND deleted = 0 AND ts >= ?",
                                    arguments: [conversationId, ts]) ?? 0
        }
    }

    // MARK: Search

    public struct SearchHit: Sendable, Identifiable, Equatable {
        public var id: String { message.id }
        public var message: Message
        public var conversation: Conversation
        /// Snippet with matches wrapped in `SearchHit.markStart` / `markEnd`.
        public var snippet: String

        public init(message: Message, conversation: Conversation, snippet: String) {
            self.message = message
            self.conversation = conversation
            self.snippet = snippet
        }

        public static let markStart = "\u{1}"
        public static let markEnd = "\u{2}"
    }

    /// Turns free text into an FTS5 query: every word must match, as a prefix.
    public static func ftsQuery(_ input: String) -> String? {
        let words = input
            .components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "'")))
            .map { $0.replacingOccurrences(of: "\"", with: "") }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return nil }
        return words.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    public func search(_ text: String, limit: Int = 200) throws -> [SearchHit] {
        guard let q = Self.ftsQuery(text) else { return [] }
        return try writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.*, snippet(message_fts, 0, ?, ?, '…', 14) AS snip,
                       c.id AS c_id
                FROM message_fts
                JOIN message m ON m.rowid = message_fts.rowid
                JOIN conversation c ON c.id = m.conversationId
                WHERE message_fts MATCH ? AND m.deleted = 0 AND c.deleted = 0 AND c.status != 'deleted'
                ORDER BY m.ts DESC
                LIMIT ?
                """, arguments: [SearchHit.markStart, SearchHit.markEnd, q, limit])
            var convCache: [String: Conversation] = [:]
            var hits: [SearchHit] = []
            for row in rows {
                let msg = Self.message(row)
                let cid: String = row["c_id"]
                let conv: Conversation
                if let cached = convCache[cid] {
                    conv = cached
                } else if let fetched = try Self.fetchConversation(db, id: cid) {
                    convCache[cid] = fetched
                    conv = fetched
                } else { continue }
                var snip: String = row["snip"] ?? msg.text
                if snip.isEmpty { snip = msg.subject }
                hits.append(SearchHit(message: msg, conversation: conv, snippet: snip))
            }
            return hits
        }
    }

    /// Local optimistic unread clear; the hub's next conversation row overrides it.
    public func markReadLocally(conversationId: String) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE conversation SET unread = 0, markedUnread = 0 WHERE id = ?", arguments: [conversationId])
        }
    }

    /// Applies a change to the local copy right away (the hub's version
    /// replaces it when it arrives). Returns the previous value for undo.
    @discardableResult
    public func updateConversationLocally(id: String, _ change: (inout Conversation) -> Void) throws -> Conversation? {
        try writer.write { db in
            guard var c = try Self.fetchConversation(db, id: id) else { return nil }
            let old = c
            change(&c)
            try Self.upsert(c, db)
            return old
        }
    }

    /// Shows a reaction change right away; returns the previous reactions for undo.
    @discardableResult
    public func setReactionsLocally(messageId: String, _ reactions: [Reaction]) throws -> [Reaction]? {
        try writer.write { db in
            guard let json = try String.fetchOne(db, sql: "SELECT reactionsJSON FROM message WHERE id = ?", arguments: [messageId]) else { return nil }
            let old = (try? JSONCoding.decoder().decode([Reaction].self, from: Data(json.utf8))) ?? []
            let new = String(data: try JSONCoding.encoder().encode(reactions), encoding: .utf8) ?? "[]"
            try db.execute(sql: "UPDATE message SET reactionsJSON = ? WHERE id = ?", arguments: [new, messageId])
            return old
        }
    }

    /// Puts back a value saved by `updateConversationLocally` (unless the hub has sent a newer one).
    public func restoreConversation(_ c: Conversation) throws {
        try writer.write { db in try Self.upsert(c, db) }
    }

    /// The newest message of any kind (for marking a chat read that has only your own messages).
    public func latestMessageId(conversationId: String) throws -> String? {
        try writer.read { db in
            try String.fetchOne(db, sql: """
                SELECT id FROM message WHERE conversationId = ? AND deleted = 0 AND id NOT LIKE 'tmp:%'
                ORDER BY ts DESC, rowid DESC LIMIT 1
                """, arguments: [conversationId])
        }
    }

    public func latestIncomingMessageId(conversationId: String) throws -> String? {
        try writer.read { db in
            try String.fetchOne(db, sql: """
                SELECT id FROM message WHERE conversationId = ? AND deleted = 0 AND id NOT LIKE 'tmp:%'
                ORDER BY ts DESC, rowid DESC LIMIT 1
                """, arguments: [conversationId])
        }
    }
}
