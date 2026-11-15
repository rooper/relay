import Foundation
import XCTest
@testable import RelayCore

final class GoogleCookiesTests: XCTestCase {
    private func cookie(_ name: String, _ domain: String, _ value: String = "v") -> HTTPCookie {
        HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: "/"])!
    }

    func testPicksMessagesOSIDAndGoogleCookies() throws {
        var jar = ["SID", "HSID", "SSID", "APISID", "SAPISID", "__Secure-1PSIDTS"].map { cookie($0, ".google.com") }
        jar.append(cookie("OSID", "accounts.google.com", "wrong"))
        jar.append(cookie("OSID", "messages.google.com", "right"))
        jar.append(cookie("NID", ".youtube.com"))
        let picked = try XCTUnwrap(GoogleCookies.pick(jar))
        XCTAssertEqual(picked["OSID"], "right")
        XCTAssertEqual(picked["__Secure-1PSIDTS"], "v")
        XCTAssertNil(picked["NID"])
    }

    func testIncompleteIsNil() {
        let jar = ["SID", "HSID", "SSID", "APISID"].map { cookie($0, ".google.com") } + [cookie("OSID", "messages.google.com")]
        XCTAssertNil(GoogleCookies.pick(jar), "SAPISID missing")
        let noOSID = ["SID", "HSID", "SSID", "APISID", "SAPISID"].map { cookie($0, ".google.com") }
        XCTAssertNil(GoogleCookies.pick(noOSID), "OSID missing")
    }
}
