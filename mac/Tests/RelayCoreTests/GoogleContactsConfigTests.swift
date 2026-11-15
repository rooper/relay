import XCTest
@testable import RelayCore

final class GoogleContactsConfigTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-gc-config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private let consoleJSON = #"""
    {"installed":{"client_id":"123-abc.apps.googleusercontent.com","project_id":"relay-test","auth_uri":"https://accounts.google.com/o/oauth2/auth",
    "token_uri":"https://oauth2.googleapis.com/token","auth_provider_x509_cert_url":"https://www.googleapis.com/oauth2/v1/certs",
    "client_secret":"GOCSPX-test","redirect_uris":["http://localhost"]}}
    """#

    func testParsesConsoleDownload() throws {
        let cfg = try GoogleOAuthConfig.parse(Data(consoleJSON.utf8)).get()
        XCTAssertEqual(cfg, GoogleOAuthConfig(clientId: "123-abc.apps.googleusercontent.com", clientSecret: "GOCSPX-test"))
    }

    func testMissingConfigSaysSoPlainly() {
        // A bundle without google-oauth.json (the test bundle) and no env override.
        let r = GoogleOAuthConfig.load(bundle: Bundle(for: Self.self), environment: [:])
        guard case .failure(let e) = r else { return XCTFail("expected failure") }
        XCTAssertEqual(e.kind, .notConfigured)
        XCTAssertEqual(e.message, "Google Contacts isn't set up in this build (no OAuth client).")
    }

    func testEnvironmentOverride() throws {
        let file = dir.appendingPathComponent("client.json")
        try Data(consoleJSON.utf8).write(to: file)
        let cfg = try GoogleOAuthConfig.load(bundle: Bundle(for: Self.self), environment: ["RELAY_GOOGLE_OAUTH": file.path]).get()
        XCTAssertEqual(cfg.clientSecret, "GOCSPX-test")

        let missing = GoogleOAuthConfig.load(bundle: Bundle(for: Self.self), environment: ["RELAY_GOOGLE_OAUTH": dir.appendingPathComponent("nope.json").path])
        guard case .failure(let e) = missing else { return XCTFail("expected failure") }
        XCTAssertTrue(e.message.hasPrefix("Google Contacts isn't set up in this build: RELAY_GOOGLE_OAUTH="), e.message)
        XCTAssertTrue(e.message.contains("couldn't be read"), e.message)
    }

    func testBundledResource() throws {
        let bundleDir = dir.appendingPathComponent("Fake.bundle", isDirectory: true)
        let res = bundleDir.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
        let plist = #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>test.fake</string></dict></plist>"#
        try Data(plist.utf8).write(to: bundleDir.appendingPathComponent("Contents/Info.plist"))
        try Data(consoleJSON.utf8).write(to: res.appendingPathComponent("google-oauth.json"))
        let bundle = try XCTUnwrap(Bundle(url: bundleDir))
        let cfg = try GoogleOAuthConfig.load(bundle: bundle, environment: [:]).get()
        XCTAssertEqual(cfg.clientId, "123-abc.apps.googleusercontent.com")
    }

    func testBrokenFilesExplainThemselves() {
        func message(_ s: String) -> String {
            if case .failure(let e) = GoogleOAuthConfig.parse(Data(s.utf8)) { return e.message }
            return "parsed"
        }
        XCTAssertTrue(message("not json").contains("isn't valid JSON"))
        XCTAssertTrue(message(#"{"web":{"client_id":"a","client_secret":"b"}}"#).contains("Web application client"))
        XCTAssertTrue(message(#"{"other":{}}"#).contains("no \"installed\" section"))
        XCTAssertTrue(message(#"{"installed":{"client_secret":"b"}}"#).contains("no client_id"))
        XCTAssertTrue(message(#"{"installed":{"client_id":"a"}}"#).contains("no client_secret"))
    }

    func testDevDetectionNames() {
        // Same rule as DevEnv: the test runner is a bare binary (a dev build),
        // so it must never see the real app's Keychain item.
        XCTAssertTrue(DevEnv.isDevBuild)
        XCTAssertTrue(GoogleContactsEnv.isDevBuild)
        XCTAssertEqual(GoogleContactsEnv.keychainService, "relay.dev.google-contacts")
        XCTAssertEqual(GoogleContactsEnv.keychainService(appIdentifier: "com.example.relay", isDevBuild: false),
                       "com.example.relay.google-contacts")
        XCTAssertEqual(GoogleContactsEnv.keychainService(appIdentifier: "com.example.relay", isDevBuild: true),
                       "com.example.relay.dev.google-contacts")
    }
}
