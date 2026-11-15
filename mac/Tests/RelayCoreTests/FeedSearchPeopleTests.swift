import XCTest
@testable import RelayCore

final class FeedSearchTests: XCTestCase {
    typealias F = FeedFixtures

    private func rows(_ store: LocalStore) throws -> [ConversationRow] {
        let format = FeedFormat()
        return try store.writer.read { db in
            try LocalStore.fetchConversations(db) + LocalStore.fetchConversations(db, archived: true)
        }.map { InboxBuilder.row($0, now: Date(), format: format) }
    }

    func testMessagesAndConversationsOffMain() async throws {
        let avery = F.person(11, name: "Avery Test")
        var msgs = F.messages("c1", count: 20)
        msgs[3].text = "pizza on tuesday?"
        msgs[9].text = "more pizza"
        let store = try F.store([F.conversation("c1", people: [avery]),
                                 F.conversation("c2", name: "Pizza Club", group: true, status: "archived")], msgs)
        let all = try rows(store)
        let calledOnMain = FeedWork.Flag()
        let provider = SearchProvider(store: store) {
            if Thread.isMainThread { calledOnMain.raise() }
            return all
        }
        let r = try await provider.search("pizza")
        XCTAssertEqual(r.query, "pizza")
        XCTAssertEqual(r.messages.map(\.message.id), ["c1-m9", "c1-m3"], "newest first")
        XCTAssertTrue(r.messages[0].snippet.contains(LocalStore.SearchHit.markStart))
        XCTAssertEqual(r.conversations.map(\.id), ["c2"], "archived conversations match by name")
        XCTAssertFalse(r.capped)
        XCTAssertFalse(calledOnMain.isSet)

        let people = try await provider.search("avery")
        XCTAssertEqual(people.conversations.map(\.id), ["c1"])
        XCTAssertEqual(people.conversations.first?.title, "Avery Test")
    }

    func testEmptyQueryAndCap() async throws {
        let msgs = (0..<250).map { j in
            Message(id: "z\(j)", seq: Int64(j + 1), conversationId: "c1", ts: F.base + Int64(j), text: "zebra number \(j)")
        }
        let store = try F.store([F.conversation("c1")], msgs)
        let provider = SearchProvider(store: store) { [] }
        let empty = try await provider.search("   ")
        XCTAssertEqual(empty, SearchResults(query: "   ", conversations: [], messages: [], capped: false))
        let r = try await provider.search("zebra")
        XCTAssertEqual(r.messages.count, SearchProvider.limit)
        XCTAssertTrue(r.capped)
        let exact = try await provider.search("number 249")
        XCTAssertFalse(exact.capped)
    }

    func testCancellationThrows() async throws {
        let store = try F.store([F.conversation("c1")], F.messages("c1", count: 50))
        let provider = SearchProvider(store: store) {
            Thread.sleep(forTimeInterval: 0.2)   // slow people match
            return []
        }
        let task = Task { try await provider.search("message") }
        try await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }
}

final class FeedFakeContacts: ContactsFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var result: Result<ContactList, Error>

    init(_ result: Result<ContactList, Error>) { self.result = result }

    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }

    func contacts() async throws -> ContactList {
        try next().get()
    }

    private func next() -> Result<ContactList, Error> {
        lock.lock()
        defer { lock.unlock() }
        _calls += 1
        return result
    }
}

@MainActor
final class FeedPeopleTests: XCTestCase {
    typealias F = FeedFixtures
    let avery = F.person(1, name: "Avery Test")
    let blake = F.person(2, name: "")

    private func conversations() -> [Conversation] {
        [F.conversation("c1", people: [avery], lastTs: F.base), F.conversation("c2", people: [blake], lastTs: F.base - 10)]
    }

    func testMergesAndReusesForFifteenMinutes() async {
        let fake = FeedFakeContacts(.success(ContactList(contacts: [Contact(name: "Blake Contact", number: blake.number),
                                                                  Contact(name: "Finley Fixture", number: "+15550100022")])))
        var now = Date()
        let convs = conversations()
        let provider = PeopleProvider(contacts: fake, conversations: { convs }, now: { now })
        await waitUntil(2, "people from conversations") { provider.current.people.count == 2 }
        XCTAssertFalse(provider.current.loading)

        provider.refresh()
        XCTAssertTrue(provider.current.loading)
        await waitUntil(2, "contacts merged") { provider.current.people.count == 3 }
        XCTAssertFalse(provider.current.loading)
        XCTAssertNil(provider.current.error)
        XCTAssertEqual(provider.current.people.first { $0.id == PhoneNumber.key(blake.number) }?.name, "Blake Contact")
        XCTAssertEqual(fake.calls, 1)

        provider.refresh()
        await settle(0.1)
        XCTAssertEqual(fake.calls, 1, "reused within 15 minutes")
        now = now.addingTimeInterval(16 * 60)
        provider.refresh()
        await waitUntil(2, "reloaded") { fake.calls == 2 }

        let found = await provider.search("fin", excluding: [])
        XCTAssertEqual(found.map(\.name), ["Finley Fixture"])
        let none = await provider.search("fin", excluding: [PhoneNumber.key("+15550100022")])
        XCTAssertEqual(none, [])
        let existing = await provider.conversation(with: provider.current.people.filter { $0.name == "Avery Test" })
        XCTAssertEqual(existing?.id, "c1")
    }

    func testErrorsAreVisibleAndRetried() async {
        let fake = FeedFakeContacts(.failure(APIError(statusCode: 502, message: "phone not responding")))
        let convs = conversations()
        let provider = PeopleProvider(contacts: fake, conversations: { convs }, now: { Date() })
        provider.refresh()
        await waitUntil(2, "error") { provider.current.error != nil }
        XCTAssertEqual(provider.current.error, "Couldn't load your phone's contacts: phone not responding (HTTP 502)")
        XCTAssertEqual(provider.current.people.count, 2, "people from conversations still listed")
        fake.result = .success(ContactList(contacts: [], fetchedAt: 1, error: "Contacts refresh failed: timeout"))
        provider.refresh()   // a failed load isn't reused
        await waitUntil(2, "hub-reported error") { provider.current.error == "Contacts refresh failed: timeout" }
        XCTAssertEqual(fake.calls, 2)

        provider.setContactsSource(nil)
        await waitUntil(2, "reset") { provider.current.error == nil }
        provider.refresh()   // no hub: nothing to ask
        XCTAssertFalse(provider.current.loading)
    }

    func testFollowsTheInbox() async throws {
        let store = try F.store(conversations())
        let inbox = InboxFeed(store: store)
        let provider = PeopleProvider(contacts: nil, inbox: inbox)
        await waitUntil(5, "people") { provider.current.people.count == 2 }
        try store.apply(SyncPage(conversations: [F.conversation("c3", people: [F.person(3, name: "Cara New")])], messages: [],
                                 next: 2, more: false))
        await waitUntil(5, "new person") { provider.current.people.contains { $0.name == "Cara New" } }
    }
}

final class FeedFormatTests: XCTestCase {
    func testListTimeAndSeparator() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let f = FeedFormat(calendar: cal, locale: Locale(identifier: "en_US"))
        func at(_ d: Int, _ h: Int, _ m: Int = 0) -> Date { cal.date(from: DateComponents(year: 2026, month: 11, day: d, hour: h, minute: m)) ?? Date() }
        let now = at(13, 15)   // Friday
        XCTAssertEqual(f.listTime(at(13, 9, 41), now: now), "9:41\u{202F}AM")
        XCTAssertEqual(f.listTime(at(12, 23), now: now), "Yesterday")
        XCTAssertEqual(f.listTime(at(9, 8), now: now), "Monday")
        XCTAssertEqual(f.listTime(at(2, 8), now: now), "11/2/26")
        XCTAssertEqual(f.separator(at(13, 9, 41), now: now), "Today 9:41\u{202F}AM")
        XCTAssertEqual(f.separator(at(12, 23), now: now), "Yesterday 11:00\u{202F}PM")
        XCTAssertEqual(f.separator(at(2, 8), now: now), "Nov 2, 2026 at 8:00\u{202F}AM")
        XCTAssertEqual(f.byteCount(2_400_000), "2.4 MB")
    }
}

final class DevEnvTests: XCTestCase {
    func testIsDevBuild() {
        XCTAssertTrue(DevEnv.isDevBuild(bundleIdentifier: "com.example.relay.dev", bundlePath: "/x/Relay Dev.app"))
        XCTAssertFalse(DevEnv.isDevBuild(bundleIdentifier: "com.example.relay", bundlePath: "/Applications/Relay.app"))
        XCTAssertTrue(DevEnv.isDevBuild(bundleIdentifier: nil, bundlePath: "/Users/x/relay/mac/.build/debug"), "swift run")
        XCTAssertTrue(DevEnv.isDevBuild(bundleIdentifier: "com.example.relay", bundlePath: "/tmp/build"))
        XCTAssertTrue(DevEnv.isDevBuild, "the test runner isn't a .app")
        XCTAssertEqual(DevEnv.devSuffix, ".dev")
    }

    func testAppIdentifier() {
        // Relay.app and Relay Dev.app share one base; bare binaries use the fallback.
        XCTAssertEqual(DevEnv.appIdentifier(bundleIdentifier: "com.example.relay", bundlePath: "/Applications/Relay.app"), "com.example.relay")
        XCTAssertEqual(DevEnv.appIdentifier(bundleIdentifier: "com.example.relay.dev", bundlePath: "/x/Relay Dev.app"), "com.example.relay")
        XCTAssertEqual(DevEnv.appIdentifier(bundleIdentifier: nil, bundlePath: "/x/Relay.app"), "relay")
        XCTAssertEqual(DevEnv.appIdentifier(bundleIdentifier: "com.apple.dt.xctest.tool", bundlePath: "/usr/bin"), "relay")
        XCTAssertEqual(DevEnv.appIdentifier, "relay", "the test runner isn't a .app")
    }

    func testSafetyProblem() throws {
        let remote = try XCTUnwrap(URL(string: "https://203.0.113.7:8443"))
        let named = try XCTUnwrap(URL(string: "http://hub.example.com:8787"))
        let dev = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        let devDir = URL(fileURLWithPath: "/tmp/relay-dev")
        // Dev build without RELAY_DEV_DIR: always refused.
        XCTAssertNotNil(DevEnv.safetyProblem(hubURL: dev, isDevBuild: true, devDir: nil))
        XCTAssertNotNil(DevEnv.safetyProblem(hubURL: nil, isDevBuild: true, devDir: nil))
        // Dev build with a dev dir: loopback hubs only.
        XCTAssertNil(DevEnv.safetyProblem(hubURL: dev, isDevBuild: true, devDir: devDir))
        XCTAssertNil(DevEnv.safetyProblem(hubURL: nil, isDevBuild: true, devDir: devDir))
        let refused = DevEnv.safetyProblem(hubURL: remote, isDevBuild: true, devDir: devDir)
        XCTAssertTrue(refused?.contains("203.0.113.7") ?? false)
        XCTAssertTrue(refused?.contains("/tmp/relay-dev/config.json") ?? false)
        XCTAssertTrue(refused?.contains("RELAY_DEV_ALLOW_HUB=203.0.113.7") ?? false)
        XCTAssertNotNil(DevEnv.safetyProblem(hubURL: named, isDevBuild: true, devDir: devDir))
        XCTAssertNotNil(DevEnv.safetyProblem(hubURL: URL(string: "https://203.0.113.7./x"), isDevBuild: true, devDir: devDir))
        // RELAY_DEV_ALLOW_HUB allows exactly that host.
        XCTAssertNil(DevEnv.safetyProblem(hubURL: remote, isDevBuild: true, devDir: devDir, allowedHost: "203.0.113.7"))
        XCTAssertNil(DevEnv.safetyProblem(hubURL: named, isDevBuild: true, devDir: devDir, allowedHost: "HUB.example.com."))
        XCTAssertNotNil(DevEnv.safetyProblem(hubURL: named, isDevBuild: true, devDir: devDir, allowedHost: "203.0.113.7"))
        XCTAssertNotNil(DevEnv.safetyProblem(hubURL: remote, isDevBuild: true, devDir: devDir, allowedHost: ""))
        // A RELAY_DEV_DIR run of the release bundle is a development run too.
        XCTAssertNotNil(DevEnv.safetyProblem(hubURL: remote, isDevBuild: false, devDir: devDir))
        XCTAssertNil(DevEnv.safetyProblem(hubURL: dev, isDevBuild: false, devDir: devDir))
        // The installed app talks to any hub.
        XCTAssertNil(DevEnv.safetyProblem(hubURL: remote, isDevBuild: false, devDir: nil))
        XCTAssertNil(DevEnv.safetyProblem(hubURL: dev, isDevBuild: false, devDir: nil))
    }

    func testLoopback() {
        for host in ["localhost", "LOCALHOST.", "127.0.0.1", "127.1.2.3", "::1", "[::1]", "0:0:0:0:0:0:0:1", "::ffff:127.0.0.1"] {
            XCTAssertTrue(DevEnv.isLoopback(host), host)
        }
        for host in ["", "203.0.113.7", "128.0.0.1", "127.0.0.1.example.com", "localhost.example.com", "0.0.0.0",
                     "::2", "::ffff:203.0.113.7", "1270.0.0.1", "127.0.0"] {
            XCTAssertFalse(DevEnv.isLoopback(host), host)
        }
    }
}
