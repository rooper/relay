import AppKit
import RelayCore
import RelayLab
@testable import RelayUI
import XCTest

/// Media that never has anything (cells must still lay out and render text).
private final class ThreadTestMedia: MediaProviding {
    private let blank: CGImage

    init?() {
        let ctx = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let img = ctx?.makeImage() else { return nil }
        blank = img
    }

    func cachedAvatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) -> CGImage? { nil }
    func avatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) async -> CGImage { blank }
    func cachedThumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) -> CGImage? { nil }
    func thumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) async throws -> CGImage? { nil }
}

@MainActor
private final class ThreadTestHost: ThreadCellHost {
    let media: ThreadTestMedia
    init(media: ThreadTestMedia) { self.media = media }
    var cellMedia: MediaProviding { media }
    func cellMenu(for message: Message) -> NSMenu? { nil }
    func cellReact(_ message: Message, from view: NSView) {}
    func cellShowReactions(_ message: Message, from view: NSView) {}
    func cellOpen(_ message: Message, _ attachment: Attachment) {}
    func cellRetry(_ message: Message) {}
    func cellDelete(_ message: Message) {}
    func cellLoadEarlier() {}
}

/// Measured height must equal rendered height: text is measured off the main
/// thread (ThreadLayoutEngine) and rendered on main by the real cells; the two
/// must agree exactly and nothing may clip, at every width.
final class ThreadMeasureTests: XCTestCase {
    /// Every pathological text, incoming and outgoing, in a group (sender names),
    /// plus decorated copies: subject, reactions, reply quote, failed, file attachment.
    private static func messages(_ c: Conversation) -> [Message] {
        var out = ThreadTestData.pathological(c)
        var ts = (out.last?.ts ?? 1_800_000_000_000_000) + 60_000_000
        let others = c.otherParticipants
        for (k, t) in Synthetic.pathologicalTexts.enumerated() {
            for fromMe in [false, true] {
                ts += 30_000_000
                let p = fromMe ? Synthetic.me : others[k % others.count]
                var m = Message(id: "d\(k)-\(fromMe ? "out" : "in")", seq: Int64(out.count + 1), conversationId: c.id,
                                senderId: p.id, senderName: p.name, fromMe: fromMe, ts: ts,
                                status: fromMe ? (k % 3 == 0 ? "failed" : "delivered") : "received",
                                statusText: fromMe && k % 3 == 0 ? "Not delivered: the carrier rejected it (synthetic)" : "",
                                protocol: "rcs", text: t)
                if k % 2 == 0 { m.subject = "Subject line that is fairly long so it wraps at narrow widths" }
                if k % 3 != 2 {
                    m.reactions = [Reaction(emoji: "❤️", participantIds: [others[0].id, "me"], fromMe: true),
                                   Reaction(emoji: "😂", participantIds: others.map(\.id))]
                }
                m.replyToId = k % 4 == 1 ? (out.first?.id ?? "") : (k % 4 == 3 ? "missing-\(k)" : "")
                if k % 5 == 4 {
                    m.attachments = [Attachment(index: 0, kind: "file", mime: "application/pdf",
                                                name: "a-very-long-file-name-that-keeps-going-and-going-\(k).pdf", size: 1_234_567)]
                }
                out.append(m)
            }
        }
        return out
    }

    @MainActor
    func testMeasuredHeightEqualsRenderedHeightForPathologicalTexts() async {
        let c = ThreadTestData.conversation(people: 3)
        let s = ThreadTestData.snapshot(Self.messages(c), conversation: c)
        guard let media = ThreadTestMedia() else { return XCTFail("couldn't create test media") }
        let host = ThreadTestHost(media: media)
        let widths: [CGFloat] = [300, 381, 460, 622, 760, 1013, 1400]
        var checkedTexts = 0
        for width in widths {
            // Off main, exactly like the controller.
            let result = await Task.detached { ThreadTestData.layout(s, width: width) }.value
            let cellWidth = width   // the table column fills the clip view; the bucket rounds down
            for item in result.items {
                let cell: ThreadCell
                switch item.body {
                case .bubble: cell = ThreadBubbleCell()
                case .caption: cell = ThreadCaptionCell()
                case .earlier: cell = ThreadEarlierCell()
                }
                cell.frame = CGRect(x: 0, y: 0, width: cellWidth, height: item.height)
                if let b = cell as? ThreadBubbleCell { b.configure(item, host: host) } else { cell.configure(item, host: host) }
                cell.layoutSubtreeIfNeeded()
                let tag = "\(item.id) @\(Int(width))"

                for t in cell.auditTexts {
                    XCTAssertLessThanOrEqual(t.used.height, t.frame.height + 0.01, "\(tag): \(t.name) clipped vertically")
                    XCTAssertLessThanOrEqual(t.used.width, t.frame.width + 0.01, "\(tag): \(t.name) clipped horizontally")
                    checkedTexts += 1
                }
                guard let b = cell as? ThreadBubbleCell, let layout = b.bubbleLayout else { continue }
                if let measured = layout.text {
                    // The rendered NSTextView's TextKit used height is the measured one, to the point fraction.
                    let rendered = b.text.renderedUsedSize
                    XCTAssertEqual(rendered.height, measured.exactHeight, accuracy: 0.01, "\(tag): rendered ≠ measured height")
                    XCTAssertLessThanOrEqual(rendered.width, measured.width + 0.01, "\(tag): rendered wider than measured")
                    XCTAssertGreaterThanOrEqual(b.text.frame.height, rendered.height - 0.01, "\(tag): text frame shorter than text")
                    let inCell = b.text.frame.offsetBy(dx: b.textBlockFrame.minX, dy: b.textBlockFrame.minY)
                    XCTAssertTrue(b.textBlockFrame.insetBy(dx: -0.5, dy: -0.5).contains(inCell), "\(tag): text outside its bubble")
                }
                let bounds = cell.bounds.insetBy(dx: -0.5, dy: -0.5)
                for blk in b.auditBlocks {
                    XCTAssertTrue(bounds.contains(blk.frame), "\(tag): \(blk.name) \(blk.frame) outside the row \(cell.bounds.size)")
                }
            }
        }
        XCTAssertGreaterThan(checkedTexts, widths.count * Synthetic.pathologicalTexts.count * 4)
    }

    /// The main-thread worker (live resize) measures exactly like the background one.
    @MainActor
    func testMainThreadMeasuringMatchesBackgroundForPathologicalTexts() async {
        let c = ThreadTestData.conversation(people: 3)
        let s = ThreadTestData.snapshot(Self.messages(c), conversation: c)
        let engine = ThreadLayoutEngine()
        let base = await Task.detached { ThreadTestData.layout(s, width: 900, engine: engine) }.value
        let worker = engine.makeWorker()
        for width in [333, 517, 704] as [CGFloat] {
            let background = await Task.detached { ThreadTestData.layout(s, width: width) }.value
            let bucket = ThreadMetrics.bucket(width)
            for (a, b) in zip(base.items, background.items) {
                let main = engine.relayout(a, bucket: bucket, worker: worker)
                XCTAssertEqual(main.height, b.height, "\(a.id) @\(Int(width)): main-thread height ≠ background")
                XCTAssertEqual(main, b, "\(a.id) @\(Int(width)): main-thread layout ≠ background")
            }
        }
    }
}
