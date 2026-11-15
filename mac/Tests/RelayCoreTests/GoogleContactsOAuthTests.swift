import XCTest
@testable import RelayCore
import RelayLab

/// A transport that answers with a closure and records requests (no network).
final class GoogleContactsStubTransport: GoogleHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private let handler: @Sendable (URLRequest) -> (Int, String)

    init(_ handler: @escaping @Sendable (URLRequest) -> (Int, String)) { self.handler = handler }

    var requests: [URLRequest] { lock.withLock { _requests } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _requests.append(request) }
        let (status, body) = handler(request)
        let url = request.url ?? URL(fileURLWithPath: "/")
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)
        return (Data(body.utf8), try XCTUnwrap(resp))
    }
}

final class GoogleContactsOAuthTests: XCTestCase {
    private let config = GoogleOAuthConfig(clientId: "test-client.apps.googleusercontent.com", clientSecret: "test-secret")
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    func testPKCEMatchesRFC7636Vector() {
        // RFC 7636 Appendix B.
        XCTAssertEqual(GooglePKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let octets: [UInt8] = [116, 24, 223, 180, 151, 153, 224, 37, 79, 250, 96, 125, 216, 173, 187, 186,
                               22, 212, 37, 77, 105, 214, 191, 240, 91, 88, 5, 88, 83, 132, 141, 121]
        XCTAssertEqual(GooglePKCE.base64URL(Data(octets)), "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    }

    func testVerifierAndStateAreRandomUnreservedStrings() {
        let v1 = GooglePKCE.makeVerifier()
        let v2 = GooglePKCE.makeVerifier()
        XCTAssertNotEqual(v1, v2)
        XCTAssertEqual(v1.count, 43, "RFC 7636 wants 43–128 characters")
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        XCTAssertTrue(v1.unicodeScalars.allSatisfy { unreserved.contains($0) })
        XCTAssertNotEqual(GooglePKCE.makeState(), GooglePKCE.makeState())
    }

    func testAuthorizationURL() throws {
        let client = GoogleOAuthClient(config: config, transport: GoogleContactsStubTransport { _ in (500, "") })
        let url = try client.authorizationURL(redirectURI: "http://127.0.0.1:53682", state: "st", codeChallenge: "ch")
        XCTAssertEqual(url.host, "accounts.google.com")
        XCTAssertEqual(url.path, "/o/oauth2/v2/auth")
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q["client_id"], config.clientId)
        XCTAssertEqual(q["redirect_uri"], "http://127.0.0.1:53682")
        XCTAssertEqual(q["response_type"], "code")
        XCTAssertEqual(q["scope"], "https://www.googleapis.com/auth/contacts openid email")
        XCTAssertEqual(q["state"], "st")
        XCTAssertEqual(q["code_challenge"], "ch")
        XCTAssertEqual(q["code_challenge_method"], "S256")
        XCTAssertEqual(q["access_type"], "offline")
        XCTAssertEqual(q["prompt"], "consent")
        XCTAssertFalse(url.absoluteString.contains(" "), "scope spaces are escaped")
    }

    func testExchangeSendsPKCEAndParsesTokensAndEmail() async throws {
        let idToken = GoogleContactsFakeTransport.idToken(email: "ann@example.com")
        let stub = GoogleContactsStubTransport { _ in
            (200, #"{"access_token":"at-1","expires_in":3599,"refresh_token":"rt-1","scope":"openid https://www.googleapis.com/auth/contacts https://www.googleapis.com/auth/userinfo.email","token_type":"Bearer","id_token":"\#(idToken)"}"#)
        }
        let now = fixedNow
        let client = GoogleOAuthClient(config: config, transport: stub, now: { now })
        let t = try await client.exchange(code: "4/abc def", verifier: "ver", redirectURI: "http://127.0.0.1:9004")
        XCTAssertEqual(t.accessToken, "at-1")
        XCTAssertEqual(t.refreshToken, "rt-1")
        XCTAssertEqual(t.email, "ann@example.com")
        XCTAssertEqual(t.expiresAt, fixedNow.addingTimeInterval(3599))
        let req = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(req.url?.absoluteString, "https://oauth2.googleapis.com/token")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        let form = GoogleHTTP.parseForm(req.httpBody)
        XCTAssertEqual(form["code"], "4/abc def")
        XCTAssertEqual(form["code_verifier"], "ver")
        XCTAssertEqual(form["grant_type"], "authorization_code")
        XCTAssertEqual(form["redirect_uri"], "http://127.0.0.1:9004")
        XCTAssertEqual(form["client_id"], config.clientId)
        XCTAssertEqual(form["client_secret"], "test-secret")
        let raw = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(raw.contains("code=4%2Fabc%20def"), raw)
    }

    func testExchangeErrorCarriesGoogleText() async {
        let stub = GoogleContactsStubTransport { _ in (400, #"{"error":"invalid_grant","error_description":"Malformed auth code."}"#) }
        let client = GoogleOAuthClient(config: config, transport: stub)
        do {
            _ = try await client.exchange(code: "x", verifier: "v", redirectURI: "http://127.0.0.1:1")
            XCTFail("expected an error")
        } catch let e as GoogleContactsError {
            XCTAssertEqual(e.kind, .oauth)
            XCTAssertEqual(e.reason, "invalid_grant")
            XCTAssertEqual(e.errorDescription, "Google sign-in failed: Malformed auth code. (invalid_grant) (HTTP 400)")
        } catch { XCTFail("\(error)") }
    }

    func testExchangeWithoutContactsScopeFails() async {
        let stub = GoogleContactsStubTransport { _ in (200, #"{"access_token":"a","refresh_token":"r","expires_in":3600,"scope":"openid email"}"#) }
        let client = GoogleOAuthClient(config: config, transport: stub)
        do {
            _ = try await client.exchange(code: "x", verifier: "v", redirectURI: "http://127.0.0.1:1")
            XCTFail("expected an error")
        } catch let e as GoogleContactsError {
            XCTAssertTrue(e.message.contains("didn't grant access to your contacts"), e.message)
        } catch { XCTFail("\(error)") }
    }

    func testRefreshKeepsRefreshTokenAndEmail() async throws {
        let stub = GoogleContactsStubTransport { _ in (200, #"{"access_token":"at-2","expires_in":3599,"scope":"https://www.googleapis.com/auth/contacts","token_type":"Bearer"}"#) }
        let now = fixedNow
        let client = GoogleOAuthClient(config: config, transport: stub, now: { now })
        let old = GoogleTokens(accessToken: "at-1", refreshToken: "rt-1", expiresAt: fixedNow, email: "ann@example.com", scope: "s")
        let t = try await client.refresh(old)
        XCTAssertEqual(t.accessToken, "at-2")
        XCTAssertEqual(t.refreshToken, "rt-1")
        XCTAssertEqual(t.email, "ann@example.com")
        XCTAssertEqual(t.expiresAt, fixedNow.addingTimeInterval(3599))
        let form = GoogleHTTP.parseForm(stub.requests.first?.httpBody)
        XCTAssertEqual(form["grant_type"], "refresh_token")
        XCTAssertEqual(form["refresh_token"], "rt-1")
    }

    func testRefreshRevokedIsInvalidGrant() async {
        let stub = GoogleContactsStubTransport { _ in (400, #"{"error":"invalid_grant","error_description":"Token has been expired or revoked."}"#) }
        let client = GoogleOAuthClient(config: config, transport: stub)
        let old = GoogleTokens(accessToken: "a", refreshToken: "r", expiresAt: fixedNow, email: "", scope: "")
        do {
            _ = try await client.refresh(old)
            XCTFail("expected an error")
        } catch let e as GoogleContactsError {
            XCTAssertTrue(e.isRevokedSignIn)
            XCTAssertTrue(e.message.contains("Token has been expired or revoked."), e.message)
        } catch { XCTFail("\(error)") }
    }

    func testRevoke() async throws {
        let ok = GoogleContactsStubTransport { _ in (200, "{}") }
        try await GoogleOAuthClient(config: config, transport: ok).revoke(token: "rt-1")
        let req = try XCTUnwrap(ok.requests.first)
        XCTAssertEqual(req.url?.absoluteString, "https://oauth2.googleapis.com/revoke")
        XCTAssertEqual(GoogleHTTP.parseForm(req.httpBody)["token"], "rt-1")
        XCTAssertFalse(req.url?.absoluteString.contains("rt-1") ?? true, "token stays out of the URL")

        // Already invalid = revoked.
        let gone = GoogleContactsStubTransport { _ in (400, #"{"error":"invalid_token","error_description":"Token expired or revoked"}"#) }
        try await GoogleOAuthClient(config: config, transport: gone).revoke(token: "rt-1")

        let broken = GoogleContactsStubTransport { _ in (503, "Service Unavailable") }
        do {
            try await GoogleOAuthClient(config: config, transport: broken).revoke(token: "rt-1")
            XCTFail("expected an error")
        } catch let e as GoogleContactsError {
            XCTAssertEqual(e.statusCode, 503)
            XCTAssertTrue(e.message.contains("Service Unavailable"))
        }
    }

    func testIDTokenEmail() {
        XCTAssertEqual(GoogleOAuthClient.email(fromIDToken: GoogleContactsFakeTransport.idToken(email: "a.b+c@example.com")), "a.b+c@example.com")
        // Payload whose base64url needs padding and uses - and _.
        let payload = GooglePKCE.base64URL(Data(#"{"email":"x@example.com","n":"~~~???"}"#.utf8))
        XCTAssertEqual(GoogleOAuthClient.email(fromIDToken: "e30.\(payload).sig"), "x@example.com")
        XCTAssertNil(GoogleOAuthClient.email(fromIDToken: "e30.\(GooglePKCE.base64URL(Data(#"{"sub":"1"}"#.utf8))).sig"))
        XCTAssertNil(GoogleOAuthClient.email(fromIDToken: "not-a-jwt"))
        XCTAssertNil(GoogleOAuthClient.email(fromIDToken: "a.!!!.c"))
    }
}
