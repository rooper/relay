import AppKit
import RelayCore
import RelayLab
@testable import RelayUI
import XCTest

/// Snapshot helpers shared by the thread tests.
enum ThreadTestData {
    static func conversation(people: Int = 3) -> Conversation {
        var parts = [Synthetic.me]
        var rng = SplitMix64(seed: 5)
        for k in 0..<people { parts.append(Synthetic.participant(k + 1, rng: &rng)) }
        return Conversation(id: "t", seq: 1, name: people > 1 ? "Test Group" : "", isGroup: people > 1, protocol: "rcs",
                            lastTs: 1_800_000_000_000_000, participants: parts)
    }

    static func rows(_ messages: [Message], conversation c: Conversation) -> [ThreadRow] {
        var byId: [String: Message] = [:]
        for m in messages { byId[m.id] = m }
        return ThreadLayout.items(for: messages, isGroup: c.isGroup).map { item in
            switch item {
            case .timestamp(let id, let date): return ThreadRow(id: id, kind: .timestamp(date))
            case .info(let m): return ThreadRow(id: m.id, kind: .info(m))
            case .bubble(let m, let f): return ThreadRow(id: m.id, kind: .bubble(m, f, repliedTo: byId[m.replyToId]))
            }
        }
    }

    static func snapshot(_ messages: [Message], conversation c: Conversation, generation: UInt64 = 1,
                         hasEarlier: Bool = false) -> ThreadSnapshot {
        ThreadSnapshot(conversationId: c.id, generation: generation, conversation: c, rows: rows(messages, conversation: c),
                       hasEarlier: hasEarlier, reason: .initial, error: nil)
    }

    /// One message per pathological text, incoming and outgoing.
    static func pathological(_ c: Conversation) -> [Message] {
        var out: [Message] = []
        var ts: Int64 = 1_800_000_000_000_000
        for (k, t) in Synthetic.pathologicalTexts.enumerated() {
            for fromMe in [false, true] {
                ts += 30_000_000
                let p = fromMe ? Synthetic.me : c.otherParticipants[k % c.otherParticipants.count]
                out.append(Message(id: "p\(k)-\(fromMe ? "out" : "in")", seq: Int64(out.count + 1), conversationId: c.id,
                                   senderId: p.id, senderName: p.name, fromMe: fromMe, ts: ts,
                                   status: fromMe ? "delivered" : "received", protocol: "rcs", text: t))
            }
        }
        return out
    }

    static func layout(_ s: ThreadSnapshot, width: CGFloat, engine: ThreadLayoutEngine = ThreadLayoutEngine(),
                       previous: [ThreadItemKey] = [], previousId: String? = nil) -> ThreadLayoutResult {
        engine.layout(ThreadLayoutRequest(snapshot: s, bucket: ThreadMetrics.bucket(width), previous: previous,
                                          previousConversationId: previousId, now: Date(timeIntervalSince1970: 1_800_000_100)))
    }
}

final class ThreadEngineTests: XCTestCase {
    func testWidthChangesHeightsAndCacheKeepsBucketsApart() async {
        let c = ThreadTestData.conversation()
        let s = ThreadTestData.snapshot(ThreadTestData.pathological(c), conversation: c)
        let engine = ThreadLayoutEngine()
        let wide = await Task.detached { ThreadTestData.layout(s, width: 820, engine: engine) }.value
        let narrow = await Task.detached { ThreadTestData.layout(s, width: 380, engine: engine) }.value
        let wideAgain = await Task.detached { ThreadTestData.layout(s, width: 820, engine: engine) }.value
        let freshNarrow = await Task.detached { ThreadTestData.layout(s, width: 380) }.value
        XCTAssertEqual(wide.items.map(\.id), narrow.items.map(\.id))
        XCTAssertEqual(wideAgain.measuredRows, 0, "second pass at the same width should be all cache hits")
        XCTAssertEqual(wide.items.map(\.height), wideAgain.items.map(\.height))
        XCTAssertEqual(narrow.items.map(\.height), freshNarrow.items.map(\.height), "cached narrow ≠ fresh narrow")
        guard let longWide = wide.items.first(where: { $0.id == "p0-in" }),
              let longNarrow = narrow.items.first(where: { $0.id == "p0-in" }) else { return XCTFail("no long row") }
        XCTAssertGreaterThan(longNarrow.height, longWide.height * 1.5)
    }

    func testMainThreadRelayoutMatchesBackground() async {
        let c = ThreadTestData.conversation()
        let s = ThreadTestData.snapshot(ThreadTestData.pathological(c), conversation: c)
        let engine = ThreadLayoutEngine()
        let wide = await Task.detached { ThreadTestData.layout(s, width: 820, engine: engine) }.value
        let worker = engine.makeWorker()
        let narrowBucket = ThreadMetrics.bucket(380)
        let relaid = wide.items.map { engine.relayout($0, bucket: narrowBucket, worker: worker) }
        let fresh = await Task.detached { ThreadTestData.layout(s, width: 380) }.value
        XCTAssertEqual(relaid.map(\.height), fresh.items.map(\.height))
        XCTAssertEqual(relaid.map(\.key.bucket), fresh.items.map(\.key.bucket))
        // And the full pass afterwards reuses what the main thread measured.
        let after = await Task.detached { ThreadTestData.layout(s, width: 380, engine: engine) }.value
        XCTAssertEqual(after.items.map(\.height), fresh.items.map(\.height))
    }

    func testDiffAppendPrependEditRemove() {
        let c = ThreadTestData.conversation(people: 1)
        let msgs = Synthetic.messages(for: c, count: 60)
        let base = ThreadTestData.layout(ThreadTestData.snapshot(Array(msgs[20..<50]), conversation: c), width: 600)
        let keys = base.items.map { ThreadItemKey(id: $0.id, content: $0.key.content, height: $0.height) }

        // Append.
        let appended = ThreadTestData.layout(ThreadTestData.snapshot(Array(msgs[20..<52]), conversation: c), width: 600,
                                             previous: keys, previousId: c.id)
        guard case .batch(let r1, let i1, _, _) = appended.change else { return XCTFail("append: \(appended.change)") }
        XCTAssertTrue(r1.isEmpty || r1.allSatisfy { $0 >= keys.count - 3 }, "append removed \(Array(r1))")
        XCTAssertFalse(i1.isEmpty)
        XCTAssertEqual(i1.max(), appended.items.count - 1)

        // Prepend an older page.
        let prepended = ThreadTestData.layout(ThreadTestData.snapshot(Array(msgs[0..<50]), conversation: c), width: 600,
                                              previous: keys, previousId: c.id)
        guard case .batch(_, let i2, _, _) = prepended.change else { return XCTFail("prepend: \(prepended.change)") }
        XCTAssertEqual(i2.min(), 0)
        XCTAssertGreaterThan(i2.count, 15)

        // Edit (reaction) on one message: reloaded, nothing inserted.
        var edited = Array(msgs[20..<50])
        edited[5].reactions = [Reaction(emoji: "👍", participantIds: ["me"], fromMe: true)]
        let e = ThreadTestData.layout(ThreadTestData.snapshot(edited, conversation: c), width: 600, previous: keys, previousId: c.id)
        guard case .batch(let r3, let i3, let c3, _) = e.change else { return XCTFail("edit: \(e.change)") }
        XCTAssertTrue(r3.isEmpty && i3.isEmpty)
        XCTAssertEqual(c3.count, 1)
        XCTAssertEqual(c3.first.map { e.items[$0].id }, edited[5].id)

        // Other conversation: full reload.
        let other = ThreadTestData.layout(ThreadTestData.snapshot(Array(msgs[20..<50]), conversation: c), width: 600,
                                          previous: keys, previousId: "elsewhere")
        XCTAssertEqual(other.change, .reload)
    }

    func testDiffIndexesReplayToTheNewIds() {
        let c = ThreadTestData.conversation(people: 1)
        let msgs = Synthetic.messages(for: c, count: 400)
        let windows: [Range<Int>] = [100..<300, 100..<310, 50..<310, 60..<320, 0..<320, 0..<320]
        var prev: ThreadLayoutResult?
        for w in windows {
            var slice = Array(msgs[w])
            if w.count == 320, prev?.items.count ?? 0 > 0 { slice.remove(at: 40) }
            let keys = prev?.items.map { ThreadItemKey(id: $0.id, content: $0.key.content, height: $0.height) } ?? []
            let r = ThreadTestData.layout(ThreadTestData.snapshot(slice, conversation: c), width: 500, previous: keys, previousId: c.id)
            if case .batch(let removed, let inserted, _, _) = r.change {
                var ids = keys.map(\.id)
                for i in removed.reversed() { ids.remove(at: i) }
                for i in inserted { ids.insert(r.items[i].id, at: i) }
                XCTAssertEqual(ids, r.items.map(\.id), "window \(w)")
            }
            prev = r
        }
    }

    func testEarlierRowAndIndex() {
        let c = ThreadTestData.conversation(people: 1)
        let msgs = Synthetic.messages(for: c, count: 30)
        let r = ThreadTestData.layout(ThreadTestData.snapshot(msgs, conversation: c, hasEarlier: true), width: 600)
        XCTAssertEqual(r.items.first?.id, ThreadRowLayouter.earlierId)
        XCTAssertFalse(r.items.first?.isAnchor ?? true)
        for (i, item) in r.items.enumerated() { XCTAssertEqual(r.index[item.id], i) }
        XCTAssertNotNil(r.newestIncomingTs)
    }

    func testVisualSizeClampsHugeDimensions() {
        let tall = ThreadRowLayouter.visualSize(Attachment(index: 0, kind: "image", width: 50, height: 100_000), maxWidth: 400)
        let wide = ThreadRowLayouter.visualSize(Attachment(index: 0, kind: "image", width: 100_000, height: 50), maxWidth: 400)
        let unknown = ThreadRowLayouter.visualSize(Attachment(index: 0, kind: "image"), maxWidth: 400)
        let narrow = ThreadRowLayouter.visualSize(Attachment(index: 0, kind: "image", width: 3024, height: 4032), maxWidth: 120)
        XCTAssertEqual(tall, CGSize(width: ThreadMetrics.minMediaSide, height: 260))
        XCTAssertEqual(wide, CGSize(width: 260, height: ThreadMetrics.minMediaSide))
        XCTAssertEqual(unknown, CGSize(width: 260, height: 195))
        XCTAssertLessThanOrEqual(narrow.height, 120)
    }

    func testRowFramesStayInsideTheRowAtAllWidths() {
        let c = ThreadTestData.conversation(people: 5)
        var msgs = ThreadTestData.pathological(c)
        var r200 = msgs[3]
        r200.id = "r200"
        r200.ts += 1
        r200.reactions = (0..<200).map { Reaction(emoji: String(UnicodeScalar(0x1F600 + $0 % 80).map(Character.init) ?? "😀") + "\($0 / 80)",
                                                  participantIds: ["p\($0)"]) }
        msgs.append(r200)
        let s = ThreadTestData.snapshot(msgs, conversation: c)
        for width in [300, 380, 520, 760, 1100, 1600] as [CGFloat] {
            let r = ThreadTestData.layout(s, width: width)
            for item in r.items {
                guard case .bubble(let b) = item.body else { continue }
                var frames: [CGRect] = [b.bubble, b.textBlock, b.badge?.frame, b.quote?.frame, b.failed?.frame, b.note?.frame,
                                        b.status?.frame, b.avatar, b.reactButton, b.senderName?.frame].compactMap { $0 }
                frames += b.attachments.map(\.frame)
                for f in frames {
                    XCTAssertGreaterThanOrEqual(f.minX, -0.5, "\(item.id) at \(width)")
                    XCTAssertLessThanOrEqual(f.maxX, width + 0.5, "\(item.id) at \(width): \(f)")
                    XCTAssertGreaterThanOrEqual(f.minY, -0.5, "\(item.id) at \(width): \(f)")
                    XCTAssertLessThanOrEqual(f.maxY, item.height + 0.5, "\(item.id) at \(width): \(f) in \(item.height)")
                }
                if let t = b.text, let block = b.textBlock {
                    XCTAssertLessThanOrEqual(b.textRel.maxX, block.width + 0.5)
                    XCTAssertLessThanOrEqual(b.textRel.maxY, block.height + 0.5)
                    XCTAssertGreaterThanOrEqual(b.textRel.height, t.exactHeight)
                }
            }
        }
    }
}
