import AppKit
import RelayCore
@testable import RelayUI
import XCTest

/// Independent review (review-b): parity checks against v1 SidebarView.
@MainActor
final class ListReviewBTests: XCTestCase {
    /// With no hub configured there's no engine, so the link state stays
    /// `.connecting`; the footer must say so plainly instead of a yellow
    /// "Connecting" that never ends (v1 hid the dot; v2 says "Not set up").
    func testFooterDoesNotSayConnectingWhenHubNotConfigured() {
        let footer = ListFooterView(frame: NSRect(x: 0, y: 0, width: 320, height: ListFooterView.height))
        let s = SessionSnapshot(link: .connecting, hub: nil, syncError: nil, lastSyncedAt: nil,
                                configError: "No hub configured")
        footer.update(showingArchive: false, archivedCount: 0, session: s)
        XCTAssertEqual(footer.linkText, "Not set up")
    }
}
