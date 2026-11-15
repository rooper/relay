import Foundation
import XCTest
@testable import RelayCore

final class PinningTests: XCTestCase {
    func testNormalize() {
        XCTAssertEqual(PinnedTrustDelegate.normalize("AB:cd 12-EF"), "abcd12ef")
        XCTAssertEqual(RelayConfig(hubURL: URL(string: "https://x")!, token: "t", certSHA256: "AA:BB").certSHA256, "aabb")
    }

    func testBundleConfigWithCert() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let res = dir.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
        try #"{"hub_url":"https://203.0.113.5","token":"tok","cert_sha256":"AB:CD"}"#
            .write(to: res.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        try #"<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>t.relay</string></dict></plist>"#
            .write(to: dir.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        let bundle = try XCTUnwrap(Bundle(url: dir))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "pin-test-\(UUID().uuidString)"))
        guard case .success(let loaded) = ConfigStore.load(defaults: defaults, bundle: bundle) else {
            return XCTFail("bundle config should load")
        }
        XCTAssertEqual(loaded.config.certSHA256, "abcd")
        XCTAssertEqual(loaded.config.hubURL.absoluteString, "https://203.0.113.5")
    }

    /// Live check against a hub serving HTTPS. Run with:
    /// RELAY_LIVE_URL=https://127.0.0.1:8443 RELAY_LIVE_TOKEN=t RELAY_LIVE_PIN=<sha256> swift test --filter PinningTests
    func testLivePinnedHub() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let u = env["RELAY_LIVE_URL"], let tok = env["RELAY_LIVE_TOKEN"], let pin = env["RELAY_LIVE_PIN"] else {
            throw XCTSkip("set RELAY_LIVE_URL, RELAY_LIVE_TOKEN, RELAY_LIVE_PIN to run")
        }
        let url = try XCTUnwrap(URL(string: u))

        let good = APIClient(config: RelayConfig(hubURL: url, token: tok, certSHA256: pin))
        let st = try await good.status()
        XCTAssertFalse(st.state.isEmpty)

        // The event stream uses its own session; it must be pinned too.
        let opened = expectation(description: "stream opened")
        let conn = SSEConnection(api: good, idleTimeout: 10)
        let task = Task {
            do {
                try await conn.run(onOpen: { opened.fulfill() }, onEvent: { _ in })
            } catch {
                print("SSE error: \(error)")
            }
        }
        await fulfillment(of: [opened], timeout: 10)
        task.cancel()

        let wrongPin = String(repeating: "0", count: 64)
        let bad = APIClient(config: RelayConfig(hubURL: url, token: tok, certSHA256: wrongPin))
        do {
            _ = try await bad.status()
            XCTFail("wrong pin must be refused")
        } catch let err as APIError {
            XCTAssertTrue(err.message.contains("doesn't match"), err.message)
        }

        let unpinned = APIClient(config: RelayConfig(hubURL: url, token: tok))
        do {
            _ = try await unpinned.status()
            XCTFail("self-signed hub without a pin must be refused by system trust")
        } catch is APIError {}
    }
}
