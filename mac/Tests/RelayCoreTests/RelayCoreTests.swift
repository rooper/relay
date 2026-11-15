import XCTest
@testable import RelayCore

final class DecodingTests: XCTestCase {
    func testFullSyncPageDecodes() throws {
        let json = """
        {"conversations":[{"id":"123","seq":10,"name":"Mom","is_group":false,"protocol":"rcs","status":"active",
          "read_only":false,"unread":true,"pinned":true,"last_ts":1730000000000000,"snippet":"See you soon",
          "snippet_from_me":false,"snippet_sender":"Mom","avatar_color":"#ff7043",
          "participants":[{"id":"5","name":"Mom","first_name":"Mom","number":"+15551234567",
            "formatted_number":"(555) 123-4567","is_me":false,"avatar_color":"#ff7043"},
            {"id":"1","is_me":true}],"deleted":false}],
         "messages":[{"id":"abc","seq":11,"conversation_id":"123","sender_id":"5","sender_name":"Mom","from_me":false,
          "ts":1730000000000001,"status":"received","status_text":"","protocol":"rcs","text":"hi","subject":"",
          "attachments":[{"index":0,"kind":"image","mime":"image/jpeg","name":"IMG.jpg","size":123,"width":10,"height":20,"has_thumbnail":true}],
          "reactions":[{"emoji":"❤️","participant_ids":["5"],"from_me":false}],"reply_to_id":"","tmp_id":"","deleted":false}],
         "next":11,"more":false}
        """
        let page = try JSONCoding.decoder().decode(SyncPage.self, from: Data(json.utf8))
        XCTAssertEqual(page.next, 11)
        XCTAssertFalse(page.more)
        let c = try XCTUnwrap(page.conversations.first)
        XCTAssertEqual(c.displayName, "Mom")
        XCTAssertTrue(c.isRCS)
        XCTAssertTrue(c.pinned)
        XCTAssertEqual(c.participants.count, 2)
        XCTAssertEqual(c.otherParticipants.map(\.id), ["5"])
        XCTAssertEqual(c.participants[0].formattedNumber, "(555) 123-4567")
        let m = try XCTUnwrap(page.messages.first)
        XCTAssertEqual(m.conversationId, "123")
        XCTAssertEqual(m.attachments.first?.hasThumbnail, true)
        XCTAssertEqual(m.reactions.first?.participantIds, ["5"])
    }

    func testOmittedZeroValuesDecode() throws {
        // Go omitempty drops empty strings, false and empty arrays.
        let json = """
        {"conversations":[{"id":"9","seq":3}],
         "messages":[{"id":"tmp:x","seq":4,"conversation_id":"9","ts":5,"from_me":true,"status":"sending"}],
         "next":4}
        """
        let page = try JSONCoding.decoder().decode(SyncPage.self, from: Data(json.utf8))
        XCTAssertEqual(page.conversations[0].participants, [])
        XCTAssertFalse(page.more)
        XCTAssertTrue(page.messages[0].isPending)
        XCTAssertEqual(page.messages[0].attachments, [])
    }

    func testMissingIdentityFieldFails() {
        let json = #"{"messages":[{"id":"a","seq":1,"ts":5}],"next":1}"#  // no conversation_id
        XCTAssertThrowsError(try JSONCoding.decoder().decode(SyncPage.self, from: Data(json.utf8)))
    }

    func testStatusDecodes() throws {
        let json = """
        {"state":"connected","error":"","qr_url":"","phone_responding":false,"browser_active":false,
         "browser_inactive_reason":"Google Messages opened in another browser","phone_battery_low":true,
         "backfill":{"running":true,"conversations_total":340,"conversations_done":120,"messages":5000,"error":"paused"},"seq":99}
        """
        let s = try JSONCoding.decoder().decode(HubStatus.self, from: Data(json.utf8))
        XCTAssertEqual(s.state, "connected")
        XCTAssertFalse(s.phoneResponding)
        XCTAssertFalse(s.browserActive)
        XCTAssertEqual(s.backfill.conversationsDone, 120)
        XCTAssertEqual(s.backfill.error, "paused")
        XCTAssertEqual(s.seq, 99)

        let minimal = try JSONCoding.decoder().decode(HubStatus.self, from: Data(#"{"state":"unpaired"}"#.utf8))
        XCTAssertTrue(minimal.phoneResponding)
        XCTAssertTrue(minimal.browserActive)
        XCTAssertEqual(minimal.backfill, HubStatus.Backfill())
    }

    func testHelloEvent() throws {
        let h = try JSONCoding.decoder().decode(HelloEvent.self, from: Data(#"{"seq":123,"status":{"state":"pairing","qr_url":"https://x"}}"#.utf8))
        XCTAssertEqual(h.seq, 123)
        XCTAssertEqual(h.status?.qrUrl, "https://x")
    }
}

final class StoreTests: XCTestCase {
    func conv(_ id: String, seq: Int64, unread: Bool = false, status: String = "active", lastTs: Int64 = 0) -> Conversation {
        Conversation(id: id, seq: seq, name: "Conv \(id)", status: status, unread: unread, lastTs: lastTs,
                     participants: [Participant(id: "p\(id)", name: "Person \(id)")])
    }

    func msg(_ id: String, seq: Int64, conv: String = "c1", ts: Int64, text: String, deleted: Bool = false, fromMe: Bool = false) -> Message {
        Message(id: id, seq: seq, conversationId: conv, senderId: "p", fromMe: fromMe, ts: ts, text: text, deleted: deleted)
    }

    func testApplyUpsertsAndAdvancesCursor() throws {
        let store = try LocalStore(path: nil)
        XCTAssertEqual(try store.syncSeq(), 0)
        let r1 = try store.apply(SyncPage(conversations: [conv("c1", seq: 1, unread: true)],
                                          messages: [msg("m1", seq: 2, ts: 100, text: "hello world")], next: 2, more: false))
        XCTAssertEqual(r1.inserted.map(\.id), ["m1"])
        XCTAssertEqual(try store.syncSeq(), 2)

        // Update existing message (status change) — not reported as inserted.
        var m1b = msg("m1", seq: 3, ts: 100, text: "hello world")
        m1b.status = "delivered"
        let r2 = try store.apply(SyncPage(conversations: [], messages: [m1b], next: 3, more: false))
        XCTAssertTrue(r2.inserted.isEmpty)
        let thread = try store.writer.read { db in try LocalStore.fetchThread(db, conversationId: "c1", limit: 10) }
        XCTAssertEqual(thread.messages.first?.status, "delivered")

        // A stale row (lower seq) must not overwrite newer data.
        let stale = msg("m1", seq: 2, ts: 100, text: "stale")
        try store.apply(SyncPage(conversations: [conv("c1", seq: 0, unread: false)], messages: [stale], next: 3, more: false))
        let after = try store.writer.read { db in try LocalStore.fetchThread(db, conversationId: "c1", limit: 10) }
        XCTAssertEqual(after.messages.first?.text, "hello world")
        let c = try store.writer.read { db in try LocalStore.fetchConversation(db, id: "c1") }
        XCTAssertEqual(c?.unread, true)

        // Cursor never moves backwards.
        try store.apply(SyncPage(conversations: [], messages: [], next: 1, more: false))
        XCTAssertEqual(try store.syncSeq(), 3)
    }

    func testPendingEchoReplacesTmpRow() throws {
        let store = try LocalStore(path: nil)
        try store.apply(SyncPage(conversations: [conv("c1", seq: 1)], messages: [
            Message(id: "tmp:u1", seq: 2, conversationId: "c1", fromMe: true, ts: 200, status: "sending", text: "on my way", tmpId: "u1"),
        ], next: 2, more: false))
        var t = try store.writer.read { db in try LocalStore.fetchThread(db, conversationId: "c1", limit: 10) }
        XCTAssertEqual(t.messages.map(\.id), ["tmp:u1"])
        try store.apply(SyncPage(conversations: [], messages: [
            Message(id: "tmp:u1", seq: 3, conversationId: "c1", fromMe: true, ts: 200, status: "sending", text: "on my way", tmpId: "u1", deleted: true),
            Message(id: "real1", seq: 4, conversationId: "c1", fromMe: true, ts: 201, status: "sent", text: "on my way", tmpId: "u1"),
        ], next: 4, more: false))
        t = try store.writer.read { db in try LocalStore.fetchThread(db, conversationId: "c1", limit: 10) }
        XCTAssertEqual(t.messages.map(\.id), ["real1"])
        // Search shows only the real one.
        XCTAssertEqual(try store.search("way").map(\.message.id), ["real1"])
    }

    func testConversationListFiltersAndOrders() throws {
        let store = try LocalStore(path: nil)
        var pinned = conv("c3", seq: 3, lastTs: 10)
        pinned.pinned = true
        try store.apply(SyncPage(conversations: [
            conv("c1", seq: 1, lastTs: 100),
            conv("c2", seq: 2, status: "archived", lastTs: 200),
            pinned,
            Conversation(id: "c4", seq: 4, status: "active", lastTs: 300, deleted: true),
            conv("c5", seq: 5, unread: true, lastTs: 50),
        ], messages: [], next: 5, more: false))
        let inbox = try store.writer.read { db in try LocalStore.fetchConversations(db) }
        XCTAssertEqual(inbox.map(\.id), ["c3", "c1", "c5"])
        let archive = try store.writer.read { db in try LocalStore.fetchConversations(db, archived: true) }
        XCTAssertEqual(archive.map(\.id), ["c2"])
        XCTAssertEqual(try store.writer.read { db in try LocalStore.unreadCount(db) }, 1)
    }

    func testSearchPrefixDeletedAndEdits() throws {
        let store = try LocalStore(path: nil)
        try store.apply(SyncPage(conversations: [conv("c1", seq: 1), conv("c2", seq: 2, status: "deleted")], messages: [
            msg("a", seq: 3, ts: 1, text: "Dinner at Café Rouge tonight?"),
            msg("b", seq: 4, ts: 2, text: "dinnertime is 7"),
            msg("c", seq: 5, ts: 3, text: "nothing here"),
            msg("d", seq: 6, ts: 4, text: "dinner deleted", deleted: true),
            msg("e", seq: 7, conv: "c2", ts: 5, text: "dinner in a deleted conversation"),
        ], next: 7, more: false))
        // Prefix match, newest first, diacritics folded.
        XCTAssertEqual(try store.search("dinn").map(\.message.id), ["b", "a"])
        XCTAssertEqual(try store.search("cafe").map(\.message.id), ["a"])
        XCTAssertEqual(try store.search("DINNER rouge").map(\.message.id), ["a"])
        // Snippet carries match markers.
        let hit = try XCTUnwrap(store.search("rouge").first)
        XCTAssertTrue(hit.snippet.contains(LocalStore.SearchHit.markStart + "Rouge" + LocalStore.SearchHit.markEnd))
        XCTAssertEqual(hit.conversation.id, "c1")
        // FTS follows text edits.
        try store.apply(SyncPage(conversations: [], messages: [msg("c", seq: 8, ts: 3, text: "pizza instead")], next: 8, more: false))
        XCTAssertEqual(try store.search("pizza").map(\.message.id), ["c"])
        XCTAssertTrue(try store.search("nothing").isEmpty)
        // Hostile input doesn't break the FTS query.
        XCTAssertNoThrow(try store.search("\"unbalanced AND OR NEAR( *"))
        XCTAssertTrue(try store.search("   ").isEmpty)
    }

    func testThreadWindowAndReplies() throws {
        let store = try LocalStore(path: nil)
        var msgs: [Message] = []
        for i in 1...10 { msgs.append(msg("m\(i)", seq: Int64(i + 1), ts: Int64(i), text: "n\(i)")) }
        var reply = msg("r", seq: 20, ts: 11, text: "replying")
        reply.replyToId = "m1"
        msgs.append(reply)
        try store.apply(SyncPage(conversations: [conv("c1", seq: 1)], messages: msgs, next: 20, more: false))
        let t = try store.writer.read { db in try LocalStore.fetchThread(db, conversationId: "c1", limit: 5) }
        XCTAssertEqual(t.messages.map(\.id), ["m7", "m8", "m9", "m10", "r"])
        XCTAssertTrue(t.hasEarlier)
        XCTAssertEqual(t.repliedTo["m1"]?.text, "n1")
        XCTAssertEqual(try store.messagesSince(messageId: "m3", conversationId: "c1"), 9)
    }

    func testOnDiskStorePersists() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("db.sqlite").path
        do {
            let store = try LocalStore(path: path)
            try store.apply(SyncPage(conversations: [conv("c1", seq: 1)], messages: [msg("m1", seq: 2, ts: 1, text: "persist me")], next: 2, more: false))
        }
        let reopened = try LocalStore(path: path)
        XCTAssertEqual(try reopened.syncSeq(), 2)
        XCTAssertEqual(try reopened.search("persist").count, 1)
    }
}

final class SSEParserTests: XCTestCase {
    func testParsesEventsCommentsAndCRLF() {
        var p = SSEParser()
        XCTAssertEqual(p.feed(line: "event: hello"), .none)
        XCTAssertEqual(p.feed(line: "data: {\"seq\": 1}"), .none)
        XCTAssertEqual(p.feed(line: ""), .event(SSEEvent(event: "hello", data: "{\"seq\": 1}")))
        XCTAssertEqual(p.feed(line: ": ping"), .comment)
        XCTAssertEqual(p.feed(line: ""), .none)
        XCTAssertEqual(p.feed(line: "event: seq\r"), .none)
        XCTAssertEqual(p.feed(line: "data:{\"seq\":2}\r"), .none)
        XCTAssertEqual(p.feed(line: "\r"), .event(SSEEvent(event: "seq", data: "{\"seq\":2}")))
        XCTAssertEqual(p.feed(line: "data: a"), .none)
        XCTAssertEqual(p.feed(line: "data: b"), .none)
        XCTAssertEqual(p.feed(line: ""), .event(SSEEvent(event: "message", data: "a\nb")))
    }
}

final class ThreadLayoutTests: XCTestCase {
    func m(_ id: String, ts: Int64, fromMe: Bool = false, sender: String = "a", status: String = "received") -> Message {
        Message(id: id, seq: 1, conversationId: "c", senderId: sender, fromMe: fromMe, ts: ts, status: status, text: id)
    }

    func testRunsTimestampsAndStatusLine() {
        let min: Int64 = 60_000_000
        let msgs = [
            m("1", ts: 0),
            m("2", ts: 1 * min),
            m("3", ts: 2 * min, sender: "b"),
            m("4", ts: 40 * min, fromMe: true, status: "delivered"),
            m("5", ts: 41 * min, fromMe: true, status: "read"),
            Message(id: "i", seq: 1, conversationId: "c", ts: 42 * min, status: "info", text: "Bob left"),
            m("6", ts: 43 * min),
        ]
        let items = ThreadLayout.items(for: msgs, isGroup: true)
        let ids = items.map(\.id)
        XCTAssertEqual(ids, ["ts-1", "1", "2", "3", "ts-4", "4", "5", "i", "6"])
        func flags(_ id: String) -> BubbleFlags? {
            for item in items { if case .bubble(let msg, let f) = item, msg.id == id { return f } }
            return nil
        }
        XCTAssertEqual(flags("1")?.tail, false)
        XCTAssertEqual(flags("1")?.showSenderName, true)
        XCTAssertEqual(flags("2")?.tail, true)
        XCTAssertEqual(flags("2")?.showSenderName, false)
        XCTAssertEqual(flags("2")?.showAvatar, true)
        XCTAssertEqual(flags("3")?.showSenderName, true)
        XCTAssertEqual(flags("4")?.statusLine, nil)
        XCTAssertEqual(flags("5")?.statusLine, "Read")
        XCTAssertEqual(flags("5")?.tail, true)
        XCTAssertEqual(flags("6")?.startsRun, true)
    }
}
