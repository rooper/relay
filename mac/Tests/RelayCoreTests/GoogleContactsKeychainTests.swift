import Security
import XCTest
@testable import RelayCore

/// Uses a throwaway Keychain service name and deletes it afterwards; never
/// the app's item.
final class GoogleContactsKeychainTests: XCTestCase {
    private var service = ""

    override func setUp() {
        service = "relay.tests.google-contacts.\(UUID().uuidString)"
    }

    override func tearDown() {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(q as CFDictionary)
    }

    func testSaveLoadUpdateDelete() throws {
        XCTAssertNotEqual(service, GoogleContactsEnv.keychainService)
        let store = GoogleKeychainTokenStore(service: service, account: "test")
        XCTAssertNil(try store.load())
        let t1 = GoogleTokens(accessToken: "a1", refreshToken: "r1", expiresAt: Date(timeIntervalSince1970: 1_800_000_000),
                              email: "kc@example.com", scope: "s")
        try store.save(t1)
        XCTAssertEqual(try store.load(), t1)
        var t2 = t1
        t2.accessToken = "a2"
        try store.save(t2)
        XCTAssertEqual(try store.load(), t2)
        try store.delete()
        XCTAssertNil(try store.load())
        try store.delete()   // nothing left: still fine
    }

    func testMemoryStoreFailureIsVisible() {
        let store = GoogleMemoryTokenStore()
        store.fail(with: GoogleContactsError(kind: .keychain, message: "locked"))
        XCTAssertThrowsError(try store.load())
    }
}
