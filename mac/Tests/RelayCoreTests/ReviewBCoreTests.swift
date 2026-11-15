import XCTest
@testable import RelayCore
import RelayLab

/// Independent review (review-b): reproductions of suspected defects.
@MainActor
final class ReviewBCoreTests: XCTestCase {
    private var dir: URL!
    private let config = GoogleOAuthConfig(clientId: "id", clientSecret: "secret")

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-reviewb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private var cacheURL: URL { dir.appendingPathComponent("google-contacts.json") }

    private func waitFor(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }

    /// A sync in flight when the session changes (Connect clicked from the
    /// error state) never clears `syncTask`, so the reconnected account never syncs.
    func testReconnectWhileOldSyncInFlightStillSyncs() async throws {
        let fake = GoogleContactsFakeTransport(email: "me@example.com")
        fake.seed(count: 3)
        let store = GoogleMemoryTokenStore(fake.signedInTokens())
        let svc = GoogleContactsService(config: .success(config), transport: fake, tokenStore: store, cacheURL: cacheURL,
                                        opener: GoogleContactsFakeBrowser.opener(.approve(code: "c2")), signInTimeout: 10)
        svc.start()
        let synced = await waitFor("first sync") { svc.current.count == 3 && !svc.current.syncing }
        XCTAssertTrue(synced)

        // Google revokes the grant. A save fails with invalid_grant while a sync is queued behind it.
        fake.latency = 0.15
        fake.invalidateAccessTokens()
        fake.refreshRevoked = true
        let save = Task { try? await svc.createContact(givenName: "A", familyName: "B", number: "5550100099") }
        try await Task.sleep(nanoseconds: 20_000_000)
        svc.refresh()                       // sync queued behind the save
        XCTAssertTrue(svc.current.syncing)
        let errored = await waitFor("error state") { if case .error = svc.current.state { return true }; return false }
        XCTAssertTrue(errored, "\(svc.current.state)")

        // The user clicks Connect right away; the new grant works.
        fake.refreshRevoked = false
        svc.signIn()
        let connected = await waitFor("reconnected") { svc.current.isConnected }
        XCTAssertTrue(connected, "\(svc.current.state)")
        _ = await save.value

        // The fresh sign-in should download the contacts (connect(fresh: true) → startSync).
        let resynced = await waitFor("sync after reconnect", timeout: 4) { svc.current.lastSyncedAt != nil && svc.current.count == 3 }
        XCTAssertTrue(resynced, "no sync after reconnect: count=\(svc.current.count) lastSyncedAt=\(String(describing: svc.current.lastSyncedAt)) syncing=\(svc.current.syncing)")

        // And Refresh does nothing either.
        if !resynced {
            svc.refresh()
            XCTAssertFalse(svc.current.syncing, "Refresh is a no-op: syncTask is stuck")
        }
    }

    /// Sign Out, then Connect again in the same run: the new engine's version
    /// counter restarts at 1 but `appliedVersion` keeps the old engine's value,
    /// so the new account's sync (and saves) are dropped by `apply`.
    func testSignOutThenConnectAgainShowsContacts() async throws {
        let fake = GoogleContactsFakeTransport(email: "me@example.com")
        fake.seed(count: 4)
        let store = GoogleMemoryTokenStore(fake.signedInTokens())
        let svc = GoogleContactsService(config: .success(config), transport: fake, tokenStore: store, cacheURL: cacheURL,
                                        opener: GoogleContactsFakeBrowser.opener(.approve(code: "c2")), signInTimeout: 10)
        svc.start()
        let synced = await waitFor("first sync") { svc.current.count == 4 && !svc.current.syncing }
        XCTAssertTrue(synced)
        _ = try await svc.createContact(givenName: "Old", familyName: "Save", number: "5550100071")
        XCTAssertEqual(svc.current.count, 5)

        svc.signOut()
        let cleaned = await waitFor("cleanup") { store.stored == nil }
        XCTAssertTrue(cleaned)
        svc.signIn()
        let connected = await waitFor("reconnected") { svc.current.isConnected }
        XCTAssertTrue(connected)
        let resynced = await waitFor("sync after reconnect", timeout: 3) { svc.current.count == 5 && svc.current.lastSyncedAt != nil }
        XCTAssertTrue(resynced, "after Sign Out + Connect: count=\(svc.current.count) lastSyncedAt=\(String(describing: svc.current.lastSyncedAt)) syncing=\(svc.current.syncing)")

        // A save in the new session doesn't show up either ("the name shows in Relay right away").
        let c = try await svc.createContact(givenName: "New", familyName: "Save", number: "5550100072")
        XCTAssertEqual(svc.contact(forNumber: "5550100072")?.resourceName, c.resourceName, "saved contact missing from the index")
        XCTAssertEqual(svc.nameByNumberKey["5550100072"], "New Save")
    }

    /// The loopback listener must listen on 127.0.0.1 only (not *:port).
    func testListenerBindsLoopbackOnly() async throws {
        let l = GoogleLoopbackListener(expectedState: "s")
        let port = try await l.start()
        defer { l.cancel() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-a", "-p", String(ProcessInfo.processInfo.processIdentifier), "-iTCP:\(port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        print("REVIEWB lsof:\n\(out)")
        XCTAssertTrue(out.contains("127.0.0.1:\(port)"), out)
        XCTAssertFalse(out.contains("*:\(port)"), out)
    }

    /// Any local process (or web page) that sends one request with a wrong
    /// `state` to the loopback port aborts the user's real sign-in.
    func testForgedCallbackAbortsRealSignIn() async throws {
        let fake = GoogleContactsFakeTransport()
        let client = GoogleOAuthClient(config: config, transport: fake)
        let opener: GoogleURLOpener = { url in
            var q: [String: String] = [:]
            for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { q[item.name] = item.value ?? "" }
            guard let redirect = q["redirect_uri"], let state = q["state"],
                  let forged = URL(string: "\(redirect)/?state=forged&code=x"),
                  let real = URL(string: "\(redirect)/?state=\(GoogleHTTP.escape(state))&code=real") else { return true }
            Task.detached {
                let s = URLSession(configuration: .ephemeral)
                _ = try? await s.data(from: forged)                 // another local process
                try? await Task.sleep(nanoseconds: 100_000_000)
                _ = try? await s.data(from: real)                   // the user's browser
                s.invalidateAndCancel()
            }
            return true
        }
        let flow = GoogleSignInFlow(client: client, opener: opener, timeout: 5)
        do {
            let tokens = try await flow.run()
            XCTAssertFalse(tokens.accessToken.isEmpty)
        } catch {
            XCTFail("the real redirect was refused because a forged one arrived first: \(error)")
        }
    }
}
