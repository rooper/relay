import XCTest
@testable import RelayCore
import RelayLab

/// The loopback listener is hit with URLSession on 127.0.0.1 (nothing leaves the machine).
final class GoogleContactsListenerTests: XCTestCase {
    private func get(_ port: UInt16, _ pathAndQuery: String) async throws -> (Int, String) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(pathAndQuery)"))
        let (data, resp) = try await session.data(from: url)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    func testReceivesCodeAndAnswersBrowser() async throws {
        let listener = GoogleLoopbackListener(expectedState: "s1")
        let port = try await listener.start()
        XCTAssertGreaterThan(port, 0)
        async let code = listener.waitForCode()
        let (status, page) = try await get(port, "/?state=s1&code=4%2F0Abc&scope=email")
        XCTAssertEqual(status, 200)
        XCTAssertTrue(page.contains("Relay is connected."), page)
        XCTAssertTrue(page.contains("You can close this tab."), page)
        let got = try await code
        XCTAssertEqual(got, "4/0Abc")
    }

    func testIgnoresFaviconThenTakesRedirect() async throws {
        let listener = GoogleLoopbackListener(expectedState: "s1")
        let port = try await listener.start()
        let (fav, _) = try await get(port, "/favicon.ico")
        XCTAssertEqual(fav, 404)
        let (status, _) = try await get(port, "/?state=s1&code=c")
        XCTAssertEqual(status, 200)
        let got = try await listener.waitForCode()
        XCTAssertEqual(got, "c", "code that arrived before waitForCode is kept")
    }

    func testStateMismatchIsRefusedAndListenerKeepsWaiting() async throws {
        let listener = GoogleLoopbackListener(expectedState: "right")
        let port = try await listener.start()
        let (status, page) = try await get(port, "/?state=forged&code=stolen")
        XCTAssertEqual(status, 400)
        XCTAssertTrue(page.contains("doesn&#39;t match") || page.contains("doesn't match"), page)
        // A forged callback must neither be accepted nor end the sign-in.
        let (ok, _) = try await get(port, "/?state=right&code=real")
        XCTAssertEqual(ok, 200)
        let got = try await listener.waitForCode()
        XCTAssertEqual(got, "real")
    }

    func testGoogleErrorIsPassedThrough() async throws {
        let listener = GoogleLoopbackListener(expectedState: "s")
        let port = try await listener.start()
        let (_, page) = try await get(port, "/?state=s&error=access_denied")
        XCTAssertTrue(page.contains("access_denied"), page)
        do {
            _ = try await listener.waitForCode()
            XCTFail("expected access_denied")
        } catch let e as GoogleContactsError {
            XCTAssertEqual(e.kind, .oauth)
            XCTAssertEqual(e.message, "Google sign-in failed: access_denied")
        }
    }

    func testCancelUnblocksWaiter() async throws {
        let listener = GoogleLoopbackListener(expectedState: "s")
        _ = try await listener.start()
        let waiter = Task { try await listener.waitForCode() }
        try await Task.sleep(nanoseconds: 50_000_000)
        waiter.cancel()
        do {
            _ = try await waiter.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        } catch { XCTFail("\(error)") }
    }

    func testFlowEndToEndWithFakeBrowser() async throws {
        let fake = GoogleContactsFakeTransport(email: "flow@example.com")
        let client = GoogleOAuthClient(config: GoogleOAuthConfig(clientId: "id", clientSecret: "secret"), transport: fake)
        let flow = GoogleSignInFlow(client: client, opener: GoogleContactsFakeBrowser.opener(.approve(code: "fake-code")), timeout: 10)
        let tokens = try await flow.run()
        XCTAssertEqual(tokens.email, "flow@example.com")
        XCTAssertEqual(tokens.refreshToken, "fake-refresh-1")
        let form = GoogleHTTP.parseForm(fake.requests(pathContaining: "/token").first?.body)
        XCTAssertEqual(form["code"], "fake-code")
        XCTAssertTrue(form["redirect_uri"]?.hasPrefix("http://127.0.0.1:") == true)
        XCTAssertEqual(form["code_verifier"]?.count, 43)
    }

    func testFlowTimesOut() async {
        let fake = GoogleContactsFakeTransport()
        let client = GoogleOAuthClient(config: GoogleOAuthConfig(clientId: "id", clientSecret: "secret"), transport: fake)
        let flow = GoogleSignInFlow(client: client, opener: GoogleContactsFakeBrowser.opener(.ignore), timeout: 0.3)
        do {
            _ = try await flow.run()
            XCTFail("expected timeout")
        } catch let e as GoogleContactsError {
            XCTAssertEqual(e.kind, .timedOut)
        } catch { XCTFail("\(error)") }
        XCTAssertTrue(fake.requests.isEmpty, "no token request without a code")
    }

    func testFlowFailsWhenBrowserWontOpen() async {
        let client = GoogleOAuthClient(config: GoogleOAuthConfig(clientId: "id", clientSecret: "secret"), transport: GoogleContactsFakeTransport())
        let flow = GoogleSignInFlow(client: client, opener: { _ in false }, timeout: 5)
        do {
            _ = try await flow.run()
            XCTFail("expected an error")
        } catch let e as GoogleContactsError {
            XCTAssertEqual(e.kind, .browser)
        } catch { XCTFail("\(error)") }
    }
}
