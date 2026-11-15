import XCTest
@testable import RelayCore
import RelayLab

/// GoogleContactsService with the fake transport, memory token store, a temp
/// cache and a fake browser (nothing leaves the machine).
@MainActor
final class GoogleContactsServiceTests: XCTestCase {
    private var dir: URL!
    private let config = GoogleOAuthConfig(clientId: "id", clientSecret: "secret")

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-gc-svc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private var cacheURL: URL { dir.appendingPathComponent("google-contacts.json") }

    private func makeService(_ fake: GoogleContactsFakeTransport, store: GoogleMemoryTokenStore,
                             opener: @escaping GoogleURLOpener = { _ in XCTFail("browser opened"); return false },
                             timeout: TimeInterval = 10, now: @escaping @Sendable () -> Date = { Date() }) -> GoogleContactsService {
        GoogleContactsService(config: .success(config), transport: fake, tokenStore: store, cacheURL: cacheURL,
                              opener: opener, signInTimeout: timeout, now: now)
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { return XCTFail("timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testNotConfigured() {
        let svc = GoogleContactsService(config: .failure(GoogleContactsError(kind: .notConfigured, message: GoogleOAuthConfig.notConfiguredMessage)),
                                        transport: GoogleContactsFakeTransport(), tokenStore: GoogleMemoryTokenStore(),
                                        cacheURL: cacheURL, opener: { _ in XCTFail("browser opened"); return false })
        XCTAssertEqual(svc.current.state, .notConfigured("Google Contacts isn't set up in this build (no OAuth client)."))
        svc.start()
        svc.signIn()
        XCTAssertEqual(svc.current.state, .notConfigured("Google Contacts isn't set up in this build (no OAuth client)."))
    }

    func testStartWithSavedSignInSyncsAndIndexes() async throws {
        let fake = GoogleContactsFakeTransport(email: "me@example.com")
        fake.seed(count: 1_200)
        let ann = fake.addContact(given: "Quorra", family: "Unique", number: "(555) 010-0001")
        let store = GoogleMemoryTokenStore(fake.signedInTokens())
        let svc = makeService(fake, store: store)
        svc.start()
        await waitFor("sync") { svc.current.count == 1_201 && !svc.current.syncing }
        XCTAssertEqual(svc.current.state, .connected(email: "me@example.com"))
        XCTAssertNotNil(svc.current.lastSyncedAt)
        XCTAssertNil(svc.current.error)
        XCTAssertEqual(svc.contact(forNumber: "+1 555-010-0001")?.resourceName, ann.resourceName)
        XCTAssertEqual(svc.nameByNumberKey["5550100001"], "Quorra Unique")
        XCTAssertTrue(svc.relayContacts.contains { $0.name == "Quorra Unique" && PhoneNumber.key($0.number) == "5550100001" })
        let people = PeopleIndex.build(contacts: svc.relayContacts, conversations: [])
        XCTAssertEqual(people.first { $0.id == "5550100001" }?.name, "Quorra Unique")
        let found = await svc.search("quorra u")
        XCTAssertEqual(found.first?.resourceName, ann.resourceName)
    }

    func testCreateLandsImmediatelyAndPersists() async throws {
        let fake = GoogleContactsFakeTransport()
        let store = GoogleMemoryTokenStore(fake.signedInTokens())
        let svc = makeService(fake, store: store)
        svc.start()
        await waitFor("first sync") { svc.current.lastSyncedAt != nil }
        let c = try await svc.createContact(givenName: "Cara", familyName: "Sample", number: "(555) 010-0042")
        XCTAssertEqual(svc.contact(forNumber: "5550100042")?.resourceName, c.resourceName, "no sync needed")
        XCTAssertEqual(svc.nameByNumberKey["5550100042"], "Cara Sample")
        let attrs = try FileManager.default.attributesOfItem(atPath: cacheURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // A new service (next launch) has it from the cache and doesn't sync within 30 minutes.
        let listsBefore = fake.requests(pathContaining: "/connections").count
        let svc2 = makeService(fake, store: store)
        svc2.start()
        await waitFor("cache load") { svc2.contact(forNumber: "5550100042") != nil }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(fake.requests(pathContaining: "/connections").count, listsBefore, "cache is fresh: no background sync")
        XCTAssertFalse(svc2.current.syncing)
    }

    func testCreateValidationAndSignedOut() async {
        let fake = GoogleContactsFakeTransport()
        let svc = makeService(fake, store: GoogleMemoryTokenStore())
        do {
            _ = try await svc.createContact(givenName: "A", familyName: "", number: "5550100001")
            XCTFail("expected notSignedIn")
        } catch let e as GoogleContactsError {
            XCTAssertEqual(e.kind, .notSignedIn)
        } catch { XCTFail("\(error)") }
    }

    func testFailedSaveStaysWithTheCaller() async throws {
        let fake = GoogleContactsFakeTransport()
        let svc = makeService(fake, store: GoogleMemoryTokenStore(fake.signedInTokens()))
        svc.start()
        await waitFor("sync") { svc.current.lastSyncedAt != nil && !svc.current.syncing }
        fake.failCreates(status: 429, googleStatus: "RESOURCE_EXHAUSTED", message: "Quota exceeded.")
        do {
            _ = try await svc.createContact(givenName: "A", familyName: "B", number: "5550100001")
            XCTFail("expected an error")
        } catch let e as GoogleContactsError {
            XCTAssertEqual(e.errorDescription, "Couldn't save the contact to Google: Quota exceeded. (HTTP 429)")
        }
        XCTAssertNil(svc.current.error, "shown inline by the sheet, not as a lasting service error")
        XCTAssertTrue(svc.current.isConnected)
    }

    func testAddNumberWithConflictUpdatesIndex() async throws {
        let fake = GoogleContactsFakeTransport()
        let ann = fake.addContact(given: "Ann", family: "Fake", number: "(555) 010-0001")
        let svc = makeService(fake, store: GoogleMemoryTokenStore(fake.signedInTokens()))
        svc.start()
        await waitFor("sync") { svc.current.count == 1 }
        fake.conflictNextUpdates(1)
        let target = try XCTUnwrap(svc.current.contacts.first)
        try await svc.addNumber("(555) 010-0077", label: .work, to: target)
        XCTAssertEqual(svc.contact(forNumber: "5550100077")?.resourceName, ann.resourceName)
    }

    func testSignInWithFakeBrowserThenSignOut() async throws {
        let fake = GoogleContactsFakeTransport(email: "new@example.com")
        fake.seed(count: 5)
        let store = GoogleMemoryTokenStore()
        final class Box: @unchecked Sendable { var urls: [URL] = [] }
        let box = Box()
        let svc = makeService(fake, store: store, opener: GoogleContactsFakeBrowser.opener(.approve(code: "fake-code"), opened: { box.urls.append($0) }))
        svc.start()
        await waitFor("start") { svc.current.state == .signedOut }
        final class States: @unchecked Sendable { var list: [GoogleContactsState] = [] }
        let states = States()
        let sub = svc.subscribe { states.list.append($0.state) }
        svc.signIn()
        XCTAssertEqual(svc.current.state, .signingIn)
        XCTAssertTrue(states.list.isEmpty, "handlers never run synchronously")
        await waitFor("connected + synced") { svc.current.state == .connected(email: "new@example.com") && svc.current.count == 5 }
        XCTAssertEqual(box.urls.count, 1)
        XCTAssertEqual(box.urls.first?.host, "accounts.google.com")
        XCTAssertEqual(store.stored?.email, "new@example.com", "saved to the token store")
        XCTAssertTrue(states.list.contains(.signingIn))
        XCTAssertEqual(states.list.last, .connected(email: "new@example.com"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        svc.signOut()
        XCTAssertEqual(svc.current.state, .signedOut)
        XCTAssertEqual(svc.current.count, 0)
        await waitFor("revoke") { fake.revokedTokens == ["fake-refresh-1"] }
        await waitFor("cleanup") { store.stored == nil && !FileManager.default.fileExists(atPath: self.cacheURL.path) }
        XCTAssertNil(svc.current.error)
        sub.cancel()
    }

    func testSignInDeniedShowsGoogleError() async {
        let fake = GoogleContactsFakeTransport()
        let svc = makeService(fake, store: GoogleMemoryTokenStore(), opener: GoogleContactsFakeBrowser.opener(.deny))
        svc.start()
        await waitFor("start") { svc.current.state == .signedOut }
        svc.signIn()
        await waitFor("error") { svc.current.error != nil }
        XCTAssertEqual(svc.current.state, .signedOut, "a failed sign-in goes back to signed out")
        XCTAssertEqual(svc.current.error, "Google sign-in failed: access_denied")
    }

    func testSignInIgnoresWrongStateCallbackUntilTimeout() async throws {
        // A callback with the wrong state is refused; the sign-in keeps waiting
        // for the real one (so a stray request can't abort it) until the timeout.
        let svc = makeService(GoogleContactsFakeTransport(), store: GoogleMemoryTokenStore(),
                              opener: GoogleContactsFakeBrowser.opener(.wrongState), timeout: 0.6)
        svc.signIn()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(svc.current.state, .signingIn, "a wrong-state callback must not end the sign-in")
        await waitFor("timeout") { svc.current.error != nil }
        XCTAssertEqual(svc.current.state, .signedOut)
    }

    func testCancelSignIn() async throws {
        let svc = makeService(GoogleContactsFakeTransport(), store: GoogleMemoryTokenStore(), opener: GoogleContactsFakeBrowser.opener(.ignore))
        svc.signIn()
        try await Task.sleep(nanoseconds: 100_000_000)
        svc.cancelSignIn()
        XCTAssertEqual(svc.current.state, .signedOut)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(svc.current.state, .signedOut, "late cancellation doesn't flip the state")
    }

    func testSignInTimeout() async {
        let svc = makeService(GoogleContactsFakeTransport(), store: GoogleMemoryTokenStore(),
                              opener: GoogleContactsFakeBrowser.opener(.ignore), timeout: 0.3)
        svc.signIn()
        await waitFor("timeout") { svc.current.error != nil }
        XCTAssertTrue(svc.current.error?.contains("timed out") == true, svc.current.error ?? "")
    }

    func testRevokedAccessPutsServiceInErrorState() async {
        let fake = GoogleContactsFakeTransport()
        fake.refreshRevoked = true
        let svc = makeService(fake, store: GoogleMemoryTokenStore(fake.signedInTokens(expiresIn: 0)))
        svc.start()
        await waitFor("error") { if case .error = svc.current.state { return true }; return false }
        if case .error(let m) = svc.current.state {
            XCTAssertTrue(m.contains("Token has been expired or revoked."), m)
            XCTAssertTrue(m.contains("Connect Google Contacts again"), m)
        }
        XCTAssertFalse(svc.current.syncing)
    }

    func testKeychainReadFailureIsVisible() async {
        let store = GoogleMemoryTokenStore()
        store.fail(with: GoogleContactsError(kind: .keychain, message: "Couldn't read the Google sign-in from the Keychain: locked (-25308)"))
        let svc = makeService(GoogleContactsFakeTransport(), store: store)
        svc.start()
        await waitFor("error") { if case .error = svc.current.state { return true }; return false }
        XCTAssertEqual(svc.current.state, .error("Couldn't read the Google sign-in from the Keychain: locked (-25308)"))
    }

    func testBackgroundSyncAtMostEvery30Minutes() async throws {
        final class Clock: @unchecked Sendable { var t = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let fake = GoogleContactsFakeTransport()
        fake.seed(count: 2)
        let svc = makeService(fake, store: GoogleMemoryTokenStore(fake.signedInTokens(now: clock.t)), now: { clock.t })
        svc.start()
        await waitFor("first sync") { svc.current.lastSyncedAt != nil && !svc.current.syncing }
        let n = fake.requests(pathContaining: "/connections").count
        clock.t += 29 * 60
        svc.syncIfStale()
        XCTAssertFalse(svc.current.syncing)
        XCTAssertEqual(fake.requests(pathContaining: "/connections").count, n)
        clock.t += 2 * 60
        svc.syncIfStale()
        XCTAssertTrue(svc.current.syncing)
        await waitFor("second sync") { !svc.current.syncing }
        XCTAssertEqual(fake.requests(pathContaining: "/connections").count, n + 1)
        // Explicit refresh ignores the interval.
        svc.refresh()
        await waitFor("refresh") { !svc.current.syncing }
        XCTAssertEqual(fake.requests(pathContaining: "/connections").count, n + 2)
    }

    func testSyncErrorKeepsContactsAndShowsGoogleText() async throws {
        let fake = GoogleContactsFakeTransport()
        fake.seed(count: 3)
        let svc = makeService(fake, store: GoogleMemoryTokenStore(fake.signedInTokens()))
        svc.start()
        await waitFor("sync") { svc.current.count == 3 && !svc.current.syncing }
        fake.failRequests(pathContaining: "/connections", status: 403, googleStatus: "PERMISSION_DENIED",
                          message: "Request had insufficient authentication scopes.")
        svc.refresh()
        await waitFor("failed sync") { !svc.current.syncing }
        XCTAssertEqual(svc.current.error, "Couldn't load your Google contacts: Request had insufficient authentication scopes. (HTTP 403)")
        XCTAssertEqual(svc.current.count, 3, "cached contacts stay")
        XCTAssertTrue(svc.current.isConnected)
        fake.failRequests(pathContaining: "/connections", status: 0, googleStatus: "", message: "", times: 0)
        svc.refresh()
        await waitFor("recovered") { !svc.current.syncing }
        XCTAssertNil(svc.current.error, "cleared by the next good sync")
    }
}
