import AppKit
import RelayCore
import RelayLab
@testable import RelayUI
import XCTest

/// v1 parity for attachment tiles: a single click opens Quick Look (not on a
/// pending file chip), an uploading photo shows a spinner, a video shows its
/// play badge.
final class ThreadAttachmentTileTests: XCTestCase {
    private func layout(kind: String, sending: Bool = false, openable: Bool = true, chip: Bool = false) -> ThreadAttachmentLayout {
        let a = Attachment(index: 0, kind: kind, mime: kind == "image" ? "image/jpeg" : "video/mp4", name: "x", size: 10)
        let empty = ThreadTextMeasurer().measure(ThreadTextSpec(text: "x", role: .caption, maxLines: 1), maxWidth: 100)
        let style: ThreadAttachmentStyle = chip
            ? .chip(symbol: "doc", title: empty, subtitle: empty, iconRel: .zero, titleOrigin: .zero, subtitleOrigin: .zero)
            : .visual(video: kind == "video")
        return ThreadAttachmentLayout(attachment: a, frame: CGRect(x: 0, y: 0, width: 200, height: 150), style: style,
                                      tooltip: "", fileTitle: "x", fileSubtitle: "10 bytes", sending: sending, openable: openable)
    }

    @MainActor
    private func click(_ tile: ThreadAttachmentTile, in w: NSWindow, count: Int = 1) {
        let p = tile.convert(NSPoint(x: 20, y: 20), to: nil)
        let e = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0,
                                   windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
        tile.mouseDown(with: e)
    }

    @MainActor
    func testSingleClickOpensAndPendingChipDoesNot() {
        let w = OffscreenWindow(size: NSSize(width: 300, height: 200))
        w.showOffscreen()
        defer { w.orderOut(nil) }
        let tile = ThreadAttachmentTile(frame: NSRect(x: 0, y: 0, width: 200, height: 150))
        w.contentView?.addSubview(tile)
        var opens = 0
        tile.onOpen = { opens += 1 }
        tile.set(layout(kind: "image"))
        click(tile, in: w)
        XCTAssertEqual(opens, 1, "a single click should open the photo")
        click(tile, in: w, count: 2)
        XCTAssertEqual(opens, 1, "the second click of a double-click must not open it again")
        tile.set(layout(kind: "image", openable: false, chip: true))
        click(tile, in: w)
        XCTAssertEqual(opens, 1, "a pending file chip has nothing to open yet")
    }

    @MainActor
    func testSendingSpinnerAndVideoBadge() {
        let w = OffscreenWindow(size: NSSize(width: 300, height: 200))
        w.showOffscreen()
        defer { w.orderOut(nil) }
        let tile = ThreadAttachmentTile(frame: NSRect(x: 0, y: 0, width: 200, height: 150))
        w.contentView?.addSubview(tile)
        tile.set(layout(kind: "image", sending: true))
        XCTAssertTrue(tile.showsSendingSpinner)
        tile.set(layout(kind: "image", sending: false))
        XCTAssertFalse(tile.showsSendingSpinner)
        tile.set(layout(kind: "image", sending: true))
        tile.removeFromSuperview()
        XCTAssertFalse(tile.showsSendingSpinner, "no spinner animating in a detached cell")
        w.contentView?.addSubview(tile)
        XCTAssertTrue(tile.showsSendingSpinner)
        tile.set(layout(kind: "video"))
        let play = tile.subviews.compactMap { $0 as? ThreadSymbolView }.filter { !$0.isHidden }
        XCTAssertFalse(play.isEmpty, "a loading video shows its play badge")
    }
}
