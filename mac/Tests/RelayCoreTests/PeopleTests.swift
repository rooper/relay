import XCTest
@testable import RelayCore

final class PeopleTests: XCTestCase {
    private func conv(_ id: String, _ people: [Participant], ts: Int64, group: Bool = false) -> Conversation {
        Conversation(id: id, seq: 1, isGroup: group, lastTs: ts,
                     participants: [Participant(id: "me", name: "Me", number: "+15550000000", isMe: true)] + people)
    }
    private let avery = Participant(id: "11", name: "Avery Test", number: "+15550100001", formattedNumber: "(555) 010-0001")
    private let blake = Participant(id: "12", name: "Blake Sample", number: "+15550100002")
    private let unknown = Participant(id: "15", name: "", number: "+15550100005", formattedNumber: "(555) 010-0005")

    func testPhoneKey() {
        XCTAssertEqual(PhoneNumber.key("+1 (555) 010-0001"), "5550100001")
        XCTAssertEqual(PhoneNumber.key("5550100001"), "5550100001")
        XCTAssertEqual(PhoneNumber.key("72975"), "72975")
        XCTAssertEqual(PhoneNumber.key("someone@example.com"), "")
        XCTAssertTrue(PhoneNumber.looksLikeNumber("(555) 010-0777"))
        XCTAssertFalse(PhoneNumber.looksLikeNumber("Avery"))
        XCTAssertFalse(PhoneNumber.looksLikeNumber("55"))
        XCTAssertEqual(PhoneNumber.cleaned(" +1 (555) 010-0777 "), "+15550100777")
    }

    func testBuildMergesContactsAndConversations() {
        let convs = [conv("c1", [avery], ts: 100), conv("c5", [unknown], ts: 50)]
        let contacts = [Contact(name: "Avery T. (contact)", number: "5550100001"),
                        Contact(name: "Finley Fixture", number: "+15550100022"),
                        Contact(name: "Unknown No More", number: "+1 555 010 0005")]
        let people = PeopleIndex.build(contacts: contacts, conversations: convs)
        XCTAssertEqual(people.count, 3, "one entry per number")
        let a = people.first { $0.id == "5550100001" }
        XCTAssertEqual(a?.name, "Avery T. (contact)", "contact name wins")
        XCTAssertEqual(a?.lastTs, 100, "conversation recency kept")
        XCTAssertEqual(people.first { $0.id == "5550100005" }?.name, "Unknown No More")
    }

    func testSearchRanksNamePrefixThenRecency() {
        let people = [
            Person(name: "Avery Second", number: "+15550100023", lastTs: 0),
            Person(name: "Avery Test", number: "+15550100001", lastTs: 100),
            Person(name: "Blake Avery", number: "+15550100002", lastTs: 900),
            Person(name: "Casey Demo", number: "+15550100003", lastTs: 50),
        ]
        let r = PeopleIndex.search("av", in: people).map(\.name)
        XCTAssertEqual(r, ["Avery Test", "Avery Second", "Blake Avery"])
        XCTAssertEqual(PeopleIndex.search("0100003", in: people).map(\.name), ["Casey Demo"])
        XCTAssertEqual(PeopleIndex.search("av", in: people, excluding: ["5550100001"]).first?.name, "Avery Second")
        XCTAssertTrue(PeopleIndex.search("  ", in: people).isEmpty)
    }

    func testConversationMatchIsExactSet() {
        let convs = [conv("dm-old", [avery], ts: 10), conv("dm", [avery], ts: 20),
                     conv("grp", [avery, blake], ts: 30, group: true)]
        let a = Person(name: "Avery", number: "+15550100001")
        let b = Person(name: "Blake", number: "5550100002")
        XCTAssertEqual(PeopleIndex.conversation(with: [a], in: convs)?.id, "dm", "most recent 1:1, not the group")
        XCTAssertEqual(PeopleIndex.conversation(with: [a, b], in: convs)?.id, "grp")
        XCTAssertNil(PeopleIndex.conversation(with: [b], in: convs))
        XCTAssertNil(PeopleIndex.conversation(with: [], in: convs))
    }

    func testConversationSearch() {
        let convs = [conv("c1", [avery], ts: 100), conv("c2", [blake], ts: 200), conv("c5", [unknown], ts: 50)]
        XCTAssertEqual(PeopleIndex.conversations(matching: "aver", in: convs).map(\.id), ["c1"])
        XCTAssertEqual(PeopleIndex.conversations(matching: "010-0005", in: convs).map(\.id), ["c5"])
        XCTAssertTrue(PeopleIndex.conversations(matching: "a", in: convs).isEmpty, "single letters don't match everything")
    }

    func testContactListDecodesHubJSON() throws {
        let json = #"{"contacts":[{"id":"5","contact_id":"k5","name":"Avery","number":"+15550100001","formatted_number":"(555) 010-0001"}],"fetched_at":1731200000000}"#
        let cl = try JSONCoding.decoder().decode(ContactList.self, from: Data(json.utf8))
        XCTAssertEqual(cl.contacts.first?.formattedNumber, "(555) 010-0001")
        XCTAssertEqual(cl.fetchedAt, 1731200000000)
        XCTAssertEqual(cl.error, "")
    }
}

final class MediaCacheVersionTests: XCTestCase {
    /// A file that was missing can arrive later: a remembered 404 spares the
    /// hub while scrolling, but opening the file asks again.
    func testOpeningAsksAgainAfter404() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Nothing listens here, so asking the hub throws.
        let cache = MediaCache(api: APIClient(config: RelayConfig(hubURL: URL(string: "https://127.0.0.1:1")!, token: "t")),
                               directory: dir)
        try Data().write(to: dir.appendingPathComponent(cache.key("/v1/media/1/0", []) + ".404"))
        let remembered = try await cache.data(path: "/v1/media/1/0")
        XCTAssertNil(remembered)
        do {
            _ = try await cache.fileURL(path: "/v1/media/1/0", fileName: "a.pdf", mime: "application/pdf")
            XCTFail("answered from the remembered 404")
        } catch {}
    }

    func testOutdatedCacheIsPurgedOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stale = dir.appendingPathComponent("stale")
        try Data("old".utf8).write(to: stale)
        MediaCache.purgeIfOutdated(dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "old entries dropped")
        let fresh = dir.appendingPathComponent("fresh")
        try Data("new".utf8).write(to: fresh)
        MediaCache.purgeIfOutdated(dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), "current-version entries kept")
    }
}

final class LocalStateStoreTests: XCTestCase {
    func testRelayOnlyStateAndPhotoPreview() throws {
        let store = try LocalStore(path: nil)
        let json = #"{"id":"c1","seq":1,"name":"Avery","status":"active","unread":true,"marked_unread":true,"muted":true,"pinned":false,"snippet":"","participants":[]}"#
        let c = try JSONCoding.decoder().decode(Conversation.self, from: Data(json.utf8))
        XCTAssertTrue(c.markedUnread)
        XCTAssertTrue(c.muted)
        let photo = Message(id: "m1", seq: 2, conversationId: "c1", ts: 10,
                            attachments: [Attachment(index: 0, kind: "image", mime: "image/png", name: "a.png")])
        try store.apply(SyncPage(conversations: [c], messages: [photo], next: 2, more: false))
        let list = try store.writer.read { db in try LocalStore.fetchConversations(db) }
        XCTAssertEqual(list.first?.preview, "📷 Photo", "empty snippet falls back to the latest attachment")
        XCTAssertTrue(list.first?.markedUnread == true && list.first?.muted == true)
        let badge = try store.writer.read { db in try LocalStore.unreadCount(db) }
        XCTAssertEqual(badge, 0, "hidden-alert chats don't count toward the badge")
        // Optimistic local change and undo.
        let old = try store.updateConversationLocally(id: "c1") { $0.status = "archived" }
        XCTAssertEqual(try store.writer.read { db in try LocalStore.fetchConversations(db) }.count, 0)
        try store.restoreConversation(try XCTUnwrap(old))
        XCTAssertEqual(try store.writer.read { db in try LocalStore.fetchConversations(db) }.count, 1)
    }
}

final class ReactionTests: XCTestCase {
    func testToggleAddSwitchRemove() {
        var r: [Reaction] = [Reaction(emoji: "👍", participantIds: ["5"])]
        var t = Reactions.toggle("❤️", in: r, me: "me")
        XCTAssertEqual(t.action, "add")
        XCTAssertEqual(t.result.map(\.emoji), ["👍", "❤️"])
        r = t.result
        t = Reactions.toggle("👍", in: r, me: "me")
        XCTAssertEqual(t.action, "switch")
        XCTAssertEqual(t.result.count, 1, "my ❤️ goes away, I join the 👍")
        XCTAssertEqual(t.result[0].participantIds, ["5", "me"])
        XCTAssertTrue(t.result[0].fromMe)
        t = Reactions.toggle("👍", in: t.result, me: "me")
        XCTAssertEqual(t.action, "remove")
        XCTAssertEqual(t.result, [Reaction(emoji: "👍", participantIds: ["5"], fromMe: false)])
    }

    func testAddedIgnoresMeAndExisting() {
        let old = [Reaction(emoji: "👍", participantIds: ["5"])]
        let new = [Reaction(emoji: "👍", participantIds: ["5", "7"]), Reaction(emoji: "❤️", participantIds: ["me"], fromMe: true)]
        let added = Reactions.added(old: old, new: new, me: "me")
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(added.first?.emoji, "👍")
        XCTAssertEqual(added.first?.participantId, "7")
    }

    func testApplyReportsReactionsToMyMessages() throws {
        let store = try LocalStore(path: nil)
        var mine = Message(id: "m1", seq: 1, conversationId: "c1", senderId: "me", fromMe: true, ts: 1, text: "hi")
        try store.apply(SyncPage(conversations: [], messages: [mine], next: 1, more: false))
        mine.seq = 2
        mine.reactions = [Reaction(emoji: "😂", participantIds: ["9"])]
        let r = try store.apply(SyncPage(conversations: [], messages: [mine], next: 2, more: false))
        XCTAssertEqual(r.reactionsToMine.count, 1)
        XCTAssertEqual(r.reactionsToMine.first?.participantId, "9")
        let old = try store.setReactionsLocally(messageId: "m1", [])
        XCTAssertEqual(old?.first?.emoji, "😂")
    }
}
