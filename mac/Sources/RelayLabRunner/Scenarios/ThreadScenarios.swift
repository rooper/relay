import AppKit
import RelayCore
import RelayLab
import RelayUI

/// Add scenarios to `all`.
@MainActor
enum ThreadScenarios {
    static var all: [any LabScenario] {
        [ThreadOpenScenario(), ThreadC8Scenario(), ThreadPathologicalScenario(), ThreadAppendFloodScenario(),
         ThreadPagingScenario(), ThreadResizeScenario(), ThreadHighlightScenario(), ThreadSwitchScenario(),
         ThreadMenusScenario(), ThreadTypingScenario(),
         // From the independent review: random-operation chaos and the height-cache trim stall.
         ThreadReviewChaosScenario(), ThreadReviewTrimStallScenario(),
         ThreadReviewTrimStallScenario(name: "review-thread-trim-stall-300", count: 1_000, limit: 300, seconds: 25),
         ThreadReviewTrimStallScenario(name: "review-thread-wide-10k", count: 10_000, limit: 10_050, seconds: 4)]
    }
}

/// 300 rows, group and 1:1, light and dark.
struct ThreadOpenScenario: LabScenario {
    let name = "thread-open"
    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let convs = await Task.detached { Synthetic.conversations(count: 20) }.value
        guard convs.count > 13 else { throw LabFailure("synthetic conversations") }
        for (conv, label) in [(convs[13], "group"), (convs[3], "sms")] {
            let msgs = await Task.detached { Synthetic.messages(for: conv, count: 300) }.value
            for (appearance, look) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                lab.step("\(label)-\(look)")
                let rig = try await ThreadLab.makeRig(lab, conversation: conv, messages: msgs, appearance: appearance)
                lab.expect(await ThreadLab.settle(rig), "\(label)-\(look): never applied the first snapshot")
                let s = rig.controller.debugState
                lab.expect(s.isAtBottom, "\(label)-\(look): not at the bottom after open (y \(s.scrollY), doc \(s.documentHeight))")
                lab.expect(s.itemCount > 300, "\(label)-\(look): only \(s.itemCount) rows")
                lab.expect(rig.actions.count("markRead") == 1, "\(label)-\(look): markRead \(rig.actions.count("markRead"))× on open")
                await lab.pump(0.3)   // thumbnails and avatars arrive
                ThreadLab.expectClean(lab, rig, "\(label)-\(look) bottom")
                lab.snapshot(rig.window, "\(label)-\(look)-bottom")
                rig.controller.debugScroll(toY: max(0, s.documentHeight - s.viewportHeight * 2.6))
                await lab.pump(0.3)
                ThreadLab.expectClean(lab, rig, "\(label)-\(look) middle")
                lab.snapshot(rig.window, "\(label)-\(look)-middle")
                await ThreadLab.expectHeights(lab, rig, "\(label)-\(look)")
                await lab.waitForIdle(timeout: 5, "\(label)-\(look)")
                rig.window.orderOut(nil)
            }
        }
    }
}

/// The v1 freeze: a short 15-person group, one 885-char message, many widths. Must go idle.
struct ThreadC8Scenario: LabScenario {
    let name = "thread-c8"

    static func data() -> (Conversation, [Message]) {
        let c = ThreadFakes.conversation(id: "c8", people: 14, name: "Weekend Crew")
        let o = c.otherParticipants
        let base = Int64(Date().timeIntervalSince1970 * 1_000_000) - 20 * 60_000_000
        var long = ""
        while long.count < 885 { long += "Okay so here is the whole plan for Saturday, read it before you ask again. " }
        long = String(long.prefix(885))
        let texts: [(Int, String)] = [
            (0, "anyone up for the lake on saturday?"), (1, "yes!!"), (2, "what time"), (-1, "thinking 9 at the north lot"),
            (3, long), (4, "ok 😂"), (-1, "I'll bring the paddleboards"), (5, "can I bring my cousin"), (-1, "of course"),
            (6, "🎉"), (7, "running late already lol"), (-1, "see you there"), (8, "👍"),
        ]
        var msgs: [Message] = []
        for (j, (who, text)) in texts.enumerated() {
            let fromMe = who < 0
            let p = fromMe ? Synthetic.me : o[who % o.count]
            var m = Message(id: "c8-m\(j)", seq: Int64(j + 1), conversationId: c.id, senderId: p.id,
                            senderName: fromMe ? "" : p.name, fromMe: fromMe, ts: base + Int64(j) * 70_000_000,
                            status: fromMe ? "delivered" : "received", protocol: "rcs", text: text)
            switch j {
            case 0: m.reactions = [Reaction(emoji: "❤️", participantIds: [o[1].id, o[2].id, o[5].id])]
            case 3: m.reactions = [Reaction(emoji: "👍", participantIds: ["me"], fromMe: true)]
            case 4: m.reactions = [Reaction(emoji: "😂", participantIds: [o[1].id, o[7].id, "me"], fromMe: true),
                                   Reaction(emoji: "😮", participantIds: [o[9].id])]
            case 11: m.reactions = [Reaction(emoji: "😢", participantIds: [o[3].id])]
            default: break
            }
            msgs.append(m)
        }
        if let i = msgs.lastIndex(where: \.fromMe) { msgs[i].status = "read" }
        return (c, msgs)
    }

    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let (c, msgs) = Self.data()
        lab.step("open")
        let rig = try await ThreadLab.makeRig(lab, conversation: c, messages: msgs, size: NSSize(width: 760, height: 720))
        lab.expect(await ThreadLab.settle(rig), "never applied the first snapshot")
        await lab.waitForIdle(timeout: 3, "after open")
        for w in [340, 380, 460, 560, 680, 760, 900, 1100, 1300, 1500, 620, 420, 760] as [CGFloat] {
            lab.step("width-\(Int(w))")
            rig.window.resize(to: NSSize(width: w, height: 720))
            lab.expect(await ThreadLab.settle(rig), "width \(w): layout never settled")
            let s = rig.controller.debugState
            lab.expect(s.isAtBottom, "width \(w): not at the bottom (y \(s.scrollY), doc \(s.documentHeight), viewport \(s.viewportHeight))")
            ThreadLab.expectClean(lab, rig, "width \(w)")
            await ThreadLab.expectHeights(lab, rig, "width \(w)")
            if [380, 760, 1100].contains(Int(w)) { lab.snapshot(rig.window, "w\(Int(w))-light") }
            await lab.waitForIdle(timeout: 3, "width \(w)")
        }
        lab.step("dark")
        rig.window.appearance = NSAppearance(named: .darkAqua)
        await lab.pump(0.2)
        lab.snapshot(rig.window, "w760-dark")
        rig.window.resize(to: NSSize(width: 420, height: 720))
        _ = await ThreadLab.settle(rig)
        lab.snapshot(rig.window, "w420-dark")
        await lab.waitForIdle(timeout: 3, "dark")
    }
}

/// Every pathological text, 200 reactions, huge image dimensions, a 50-person group.
struct ThreadPathologicalScenario: LabScenario {
    let name = "thread-pathological"

    static func data() -> (Conversation, [Message]) {
        let c = ThreadFakes.conversation(id: "path", people: 49, name: "Big Group (50 people)")
        let o = c.otherParticipants
        let now = Int64(Date().timeIntervalSince1970 * 1_000_000)
        var ts = now - 400 * 60_000_000
        var msgs: [Message] = []
        var n = 0
        func msg(_ fromMe: Bool, _ text: String, sender: Int = 0, gap: Int64 = 50_000_000) -> Message {
            n += 1
            ts += gap
            let p = fromMe ? Synthetic.me : o[sender % o.count]
            return Message(id: "path-m\(n)", seq: Int64(n), conversationId: c.id, senderId: p.id, senderName: fromMe ? "" : p.name,
                           fromMe: fromMe, ts: ts, status: fromMe ? "delivered" : "received", protocol: "rcs", text: text)
        }
        for (k, t) in Synthetic.pathologicalTexts.enumerated() {
            msgs.append(msg(false, t, sender: k, gap: 20 * 60_000_000))
            msgs.append(msg(true, t))
        }
        // 200 different reactions on one message, 49 + me on another, every tapback on a one-letter bubble.
        var emoji: [String] = []
        for v in 0x1F600...0x1F64F { if let s = Unicode.Scalar(v) { emoji.append(String(s)) } }
        for v in 0x1F680...0x1F6C5 { if let s = Unicode.Scalar(v), s.properties.isEmojiPresentation { emoji.append(String(s)) } }
        for v in 0x1F330...0x1F37F { if let s = Unicode.Scalar(v), s.properties.isEmojiPresentation { emoji.append(String(s)) } }
        var r200 = msg(false, "This one has 200 reactions", sender: 3, gap: 20 * 60_000_000)
        r200.reactions = emoji.prefix(200).enumerated().map { Reaction(emoji: $1, participantIds: [o[$0 % o.count].id]) }
        msgs.append(r200)
        var all = msg(true, "everyone reacted")
        all.reactions = [Reaction(emoji: "❤️", participantIds: o.map(\.id) + ["me"], fromMe: true)]
        msgs.append(all)
        var short = msg(false, "k", sender: 4)
        short.reactions = Tapbacks.all.map { Reaction(emoji: $0, participantIds: [o[1].id, o[2].id]) }
        msgs.append(short)
        // Huge / odd image dimensions, video, long file name.
        let dims: [(Int, Int)] = [(100_000, 50), (50, 100_000), (40_000, 30_000), (0, 0)]
        for (k, d) in dims.enumerated() {
            var m = msg(k % 2 == 0, "", sender: 5 + k, gap: 3 * 60_000_000)
            m.attachments = [Attachment(index: 0, kind: "image", mime: "image/jpeg", name: "IMG_\(k).jpg", size: 9_000_000,
                                        width: d.0, height: d.1, hasThumbnail: true)]
            msgs.append(m)
        }
        var video = msg(false, "the video", sender: 9)
        video.attachments = [Attachment(index: 0, kind: "video", mime: "video/mp4", name: "clip.mp4", size: 40_000_000,
                                        width: 1920, height: 1080, hasThumbnail: true)]
        msgs.append(video)
        var file = msg(true, "")
        file.attachments = [Attachment(index: 0, kind: "file", mime: "application/pdf",
                                       name: String(repeating: "Very long document name ", count: 12) + ".pdf", size: 1_234_567),
                            Attachment(index: 1, kind: "audio", mime: "audio/mp4", name: "", size: 0)]
        msgs.append(file)
        // Replies, subject, notes, statuses.
        var reply = msg(false, "replying to the long one", sender: 10, gap: 20 * 60_000_000)
        reply.replyToId = msgs[0].id
        msgs.append(reply)
        var missing = msg(true, "replying to something old")
        missing.replyToId = "path-gone"
        msgs.append(missing)
        var subj = msg(false, "Body under a subject line that is long enough to wrap onto a second line in a narrow window.", sender: 11)
        subj.subject = "Subject: Saturday plan"
        msgs.append(subj)
        var subjOnly = msg(false, "", sender: 12)
        subjOnly.subject = "Subject only"
        msgs.append(subjOnly)
        var info = msg(false, "Ann Fake added Ben Sample, Cara Tester and 12 others to the group", sender: 13)
        info.status = "info"
        msgs.append(info)
        var pending = msg(false, "", sender: 14)
        pending.status = "pending_download"
        msgs.append(pending)
        var dlFailed = msg(false, "", sender: 15)
        dlFailed.status = "download_failed"
        dlFailed.statusText = "timeout"
        msgs.append(dlFailed)
        var failedSent = msg(true, "this didn't go through")
        failedSent.status = "failed"
        failedSent.statusText = "Carrier rejected the message"
        msgs.append(failedSent)
        var tmpFailed = msg(true, "neither did this one, and the error is long")
        tmpFailed.id = "tmp:path-1"
        tmpFailed.status = "failed"
        tmpFailed.statusText = "Couldn't send: the phone didn't answer in time and the network reported an unusually long error message"
        msgs.append(tmpFailed)
        var sending = msg(true, "sending right now…")
        sending.id = "tmp:path-2"
        sending.status = "sending"
        msgs.append(sending)
        return (c, msgs)
    }

    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let (c, msgs) = Self.data()
        for (appearance, look) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            lab.step("open-\(look)")
            let rig = try await ThreadLab.makeRig(lab, conversation: c, messages: msgs, limit: 1000,
                                            size: NSSize(width: 700, height: 720), appearance: appearance)
            lab.expect(await ThreadLab.settle(rig), "\(look): never applied the first snapshot")
            await lab.pump(0.4)
            lab.expect(rig.controller.debugState.isAtBottom, "\(look): not at the bottom")
            ThreadLab.expectClean(lab, rig, "\(look) bottom")
            lab.snapshot(rig.window, "\(look)-bottom")
            await ThreadLab.expectHeights(lab, rig, look)
            lab.step("pages-\(look)")
            await ThreadLab.auditAllPages(lab, rig, look)
            for (k, row) in ["path-m1", "path-m9", "path-m17", "path-m25", "path-m28", "path-m31"].enumerated() {
                ThreadLab.scroll(rig, toRow: row)
                await lab.pump(0.3)
                lab.snapshot(rig.window, "\(look)-page\(k)")
            }
            lab.step("narrow-\(look)")
            rig.window.resize(to: NSSize(width: 380, height: 720))
            lab.expect(await ThreadLab.settle(rig), "\(look) narrow: layout never settled")
            await ThreadLab.expectHeights(lab, rig, "\(look) narrow")
            await ThreadLab.auditAllPages(lab, rig, "\(look) narrow")
            ThreadLab.scroll(rig, toRow: "path-m25")
            await lab.pump(0.3)
            lab.snapshot(rig.window, "\(look)-narrow")
            await lab.waitForIdle(timeout: 5, look)
            rig.window.orderOut(nil)
        }
    }
}

/// 500 appends at 20 Hz while at the bottom: stays at the bottom.
struct ThreadAppendFloodScenario: LabScenario {
    let name = "thread-append-flood"
    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let c = ThreadFakes.conversation(id: "flood", people: 1)
        let msgs = await Task.detached { Synthetic.messages(for: c, count: 300) }.value
        let rig = try await ThreadLab.makeRig(lab, conversation: c, messages: msgs)
        lab.step("open")
        lab.expect(await ThreadLab.settle(rig), "never applied the first snapshot")
        lab.step("flood")
        var rng = SplitMix64(seed: 77)
        var ts = msgs.last?.ts ?? 0
        var offBottom = 0
        var lastId = ""
        for n in 0..<500 {
            let m = ThreadFakes.newMessage(c, n: n, after: ts, rng: &rng)
            ts = m.ts
            lastId = m.id
            rig.feed.append([m])
            try? await Task.sleep(nanoseconds: 50_000_000)
            if !rig.controller.debugState.isAtBottom { offBottom += 1 }
        }
        lab.expect(offBottom == 0, "left the bottom \(offBottom) times during the flood")
        lab.step("settle")
        lab.expect(await ThreadLab.settle(rig), "never settled after the flood")
        let s = rig.controller.debugState
        lab.expect(s.isAtBottom, "not at the bottom after the flood (y \(s.scrollY), doc \(s.documentHeight))")
        lab.expect(rig.controller.debugVisibleRowIds().last == lastId, "last visible row isn't the newest message")
        lab.expect(rig.actions.count("markRead") > 10, "markRead only \(rig.actions.count("markRead"))× for ~330 new incoming messages")
        lab.note("markRead calls: \(rig.actions.count("markRead")), snapshots delivered: \(rig.feed.delivered)")
        ThreadLab.expectClean(lab, rig, "after flood")
        await ThreadLab.expectHeights(lab, rig, "after flood")
        lab.snapshot(rig.window, "after")
        await lab.waitForIdle(timeout: 5, "after flood")
    }
}

/// 10k messages: scroll to the top five times; each older page keeps the position.
struct ThreadPagingScenario: LabScenario {
    let name = "thread-paging"
    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let c = ThreadFakes.conversation(id: "paging", people: 3)
        let msgs = await Task.detached { Synthetic.messages(for: c, count: 10_000) }.value
        let rig = try await ThreadLab.makeRig(lab, conversation: c, messages: msgs)
        lab.step("open")
        lab.expect(await ThreadLab.settle(rig), "never applied the first snapshot")
        lab.expect(rig.controller.debugState.hasEarlierRow, "no Load earlier row")
        for page in 1...5 {
            lab.step("page-\(page)")
            let rows = rig.controller.debugState.itemCount
            rig.controller.debugScroll(toY: 0)
            // Anchor on the first visible message: separators ("ts-…") can vanish
            // legitimately when the older page closes the time gap above them.
            guard let anchor = rig.controller.debugVisibleRowIds().first(where: { !$0.hasPrefix("ts-") && !$0.hasPrefix("__") }),
                  let anchorFrame = rig.controller.debugFrame(ofRowId: anchor) else {
                lab.expect(false, "page \(page): no visible message at the top")
                continue
            }
            let start = ProcessInfo.processInfo.systemUptime
            while rig.controller.debugState.itemCount <= rows && ProcessInfo.processInfo.systemUptime - start < 5 {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            lab.expect(await ThreadLab.settle(rig), "page \(page): never settled")
            let after = rig.controller.debugState
            lab.expect(after.itemCount > rows, "page \(page): no older rows arrived (\(rows) → \(after.itemCount))")
            lab.expect(rig.feed.loadEarlierCalls == page, "page \(page): loadEarlier called \(rig.feed.loadEarlierCalls)×")
            if let f = rig.controller.debugFrame(ofRowId: anchor) {
                lab.expect(abs(f.minY - anchorFrame.minY) <= 1,
                           "page \(page): \(anchor) moved from \(anchorFrame.minY) to \(f.minY)")
            } else {
                lab.expect(false, "page \(page): anchor row \(anchor) disappeared")
            }
            ThreadLab.expectClean(lab, rig, "page \(page)")
            if page == 5 { lab.snapshot(rig.window, "page5") }
        }
        await ThreadLab.expectHeights(lab, rig, "after paging")
        lab.note("rows after 5 pages: \(rig.controller.debugState.itemCount)")
        await lab.waitForIdle(timeout: 5, "after paging")
    }
}

/// 40 width steps inside a simulated live resize; heights correct afterwards.
struct ThreadResizeScenario: LabScenario {
    let name = "thread-resize"
    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let convs = await Task.detached { Synthetic.conversations(count: 20) }.value
        guard convs.count > 13 else { throw LabFailure("synthetic conversations") }
        let c = convs[13]
        let msgs = await Task.detached { Synthetic.messages(for: c, count: 300) }.value
        let rig = try await ThreadLab.makeRig(lab, conversation: c, messages: msgs, size: NSSize(width: 1000, height: 720))
        lab.step("open")
        lab.expect(await ThreadLab.settle(rig), "never applied the first snapshot")
        var widths: [CGFloat] = []
        for k in 0..<20 { widths.append(1000 - CGFloat(k) * 31) }
        for k in 0..<20 { widths.append(410 + CGFloat(k) * 41) }

        ThreadLab.expectClean(lab, rig, "at open")
        lab.expect(rig.controller.debugState.isAtBottom, "not at the bottom after open")
        lab.step("live-bottom")
        LabLiveResize.willStart(rig.window)
        for w in widths {
            rig.window.resize(to: NSSize(width: w, height: 720))
            await lab.pump(0.016)
            ThreadLab.expectClean(lab, rig, "live width \(Int(w))")
            lab.expect(rig.controller.debugState.isAtBottom, "live width \(Int(w)): left the bottom")
        }
        LabLiveResize.didEnd(rig.window)
        lab.expect(await ThreadLab.settle(rig), "never settled after the live resize")
        await ThreadLab.expectHeights(lab, rig, "after live resize")
        ThreadLab.expectClean(lab, rig, "after live resize")
        lab.expect(rig.controller.debugState.isAtBottom, "not at the bottom after the live resize")
        lab.snapshot(rig.window, "after-live")

        lab.step("live-middle")
        let doc = rig.controller.debugState.documentHeight
        rig.controller.debugScroll(toY: doc * 0.5)
        await ThreadLab.settleFrames()
        let before = rig.controller.debugState
        LabLiveResize.willStart(rig.window)
        for w in [1100, 900, 700, 520, 640, 860, 1050] as [CGFloat] {
            rig.window.resize(to: NSSize(width: w, height: 680))
            await lab.pump(0.016)
            ThreadLab.expectClean(lab, rig, "middle live width \(Int(w))")
        }
        LabLiveResize.didEnd(rig.window)
        lab.expect(await ThreadLab.settle(rig), "never settled after the second live resize")
        if let id = before.firstVisibleRowId, let f = rig.controller.debugFrame(ofRowId: id) {
            lab.expect(abs(f.minY - before.firstVisibleRowOffset) <= 1,
                       "first visible row \(id) moved from \(before.firstVisibleRowOffset) to \(f.minY)")
        } else {
            lab.expect(false, "lost the first visible row")
        }
        await ThreadLab.expectHeights(lab, rig, "after the second live resize")
        ThreadLab.expectClean(lab, rig, "after the second live resize")
        lab.step("plain-resizes")
        for w in [600, 1200, 800] as [CGFloat] {
            rig.window.resize(to: NSSize(width: w, height: 720))
            lab.expect(await ThreadLab.settle(rig), "width \(w): never settled")
            await ThreadLab.expectHeights(lab, rig, "plain width \(Int(w))")
            ThreadLab.expectClean(lab, rig, "plain width \(Int(w))")
        }
        lab.snapshot(rig.window, "after-plain")
        await lab.waitForIdle(timeout: 5, "after resizes")
    }
}

/// Jump to a message 2,000 back: loads it, centres it, flashes 2 s.
struct ThreadHighlightScenario: LabScenario {
    let name = "thread-highlight"
    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let c = ThreadFakes.conversation(id: "hl", people: 4)
        let msgs = await Task.detached { Synthetic.messages(for: c, count: 5_000) }.value
        let rig = try await ThreadLab.makeRig(lab, conversation: c, messages: msgs)
        lab.step("open")
        lab.expect(await ThreadLab.settle(rig), "never applied the first snapshot")
        let target = msgs[msgs.count - 2_000].id
        lab.step("jump")
        rig.controller.highlight(messageId: target)
        let start = ProcessInfo.processInfo.systemUptime
        while rig.controller.debugState.flashingMessageId != target && ProcessInfo.processInfo.systemUptime - start < 5 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        lab.note(String(format: "flash after %.0f ms", (ProcessInfo.processInfo.systemUptime - start) * 1000))
        let s = rig.controller.debugState
        lab.expect(s.flashingMessageId == target, "never flashed \(target)")
        lab.expect(rig.feed.ensureLoadedCalls.contains(target), "ensureLoaded wasn't called")
        if let f = rig.controller.debugFrame(ofRowId: target) {
            lab.expect(abs(f.midY - s.viewportHeight / 2) <= 2, "not centred: midY \(f.midY) in \(s.viewportHeight)")
        } else {
            lab.expect(false, "target row not on screen")
        }
        await lab.pump(0.2)
        ThreadLab.expectClean(lab, rig, "at target")
        lab.snapshot(rig.window, "flash")
        await lab.pump(2.2)
        lab.expect(rig.controller.debugState.flashingMessageId == nil, "flash didn't end after 2 s")
        lab.snapshot(rig.window, "after")
        lab.step("visible-target")
        let near = msgs[msgs.count - 3].id
        rig.controller.highlight(messageId: near)
        lab.expect(rig.controller.debugState.flashingMessageId == near, "loaded message didn't flash right away")
        await lab.waitForIdle(timeout: 5, "after highlight")
    }
}

/// Open and close 50 threads quickly: controllers and feeds deinit, subscriptions end.
struct ThreadSwitchScenario: LabScenario {
    let name = "thread-switch"

    final class Weak {
        weak var value: AnyObject?
        init(_ v: AnyObject) { value = v }
    }

    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let convs = await Task.detached { Synthetic.conversations(count: 60) }.value
        let data = await Task.detached {
            convs.prefix(50).enumerated().map { k, c in (c, Synthetic.messages(for: c, count: 40 + (k * 37) % 260)) }
        }.value
        guard let media = ThreadFakes.Media() else { throw LabFailure("couldn't create fake media") }
        let typing = ThreadFakes.Typing()
        let window = lab.makeWindow(size: NSSize(width: 760, height: 700))
        window.showOffscreen()
        let feeds0 = ThreadFakes.liveFeeds
        var weakControllers: [Weak] = []
        var weakFeeds: [Weak] = []
        lab.step("switch")
        for (k, (c, msgs)) in data.enumerated() {
            let feed = ThreadFakes.Feed(conversation: c, messages: msgs)
            let vc = ThreadViewController(feed: feed, typing: typing, media: media,
                                          actions: ThreadFakes.Actions(), presenter: ThreadFakes.Presenter())
            ThreadLab.install(vc, in: window)
            if k % 7 == 3 { typing.set(["p\(k)"], in: c.id) }
            if k % 5 == 2, let mid = msgs.dropLast(msgs.count / 2).last { vc.highlight(messageId: mid.id) }
            try? await Task.sleep(nanoseconds: UInt64((k % 3 == 0 ? 60 : 15) * 1_000_000))
            vc.view.removeFromSuperview()
            weakControllers.append(Weak(vc))
            weakFeeds.append(Weak(feed))
        }
        lab.step("drain")
        let start = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - start < 5 {
            if weakControllers.allSatisfy({ $0.value == nil }) && weakFeeds.allSatisfy({ $0.value == nil })
                && ThreadFakes.liveFeedSubscriptions == 0 && ThreadFakes.liveTypingSubscriptions == 0 { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let liveVC = weakControllers.filter { $0.value != nil }.count
        let liveFeeds = weakFeeds.filter { $0.value != nil }.count
        lab.expect(liveVC == 0, "\(liveVC) of 50 controllers never deinited")
        lab.expect(liveFeeds == 0, "\(liveFeeds) of 50 feeds never deinited")
        lab.expect(ThreadFakes.liveFeeds <= feeds0, "live fake feeds \(ThreadFakes.liveFeeds) (was \(feeds0) before)")
        lab.expect(ThreadFakes.liveFeedSubscriptions == 0, "\(ThreadFakes.liveFeedSubscriptions) feed subscriptions still live")
        lab.expect(ThreadFakes.liveTypingSubscriptions == 0, "\(ThreadFakes.liveTypingSubscriptions) typing subscriptions still live")
        lab.note(String(format: "drained in %.0f ms", (ProcessInfo.processInfo.systemUptime - start) * 1000))
        await lab.waitForIdle(timeout: 5, "after switching")
    }
}

/// Context menus (built, never shown) and the clickable parts of a bubble.
struct ThreadMenusScenario: LabScenario {
    let name = "thread-menus"

    static func data() -> (Conversation, [Message]) {
        let c = ThreadFakes.conversation(id: "menus", people: 1)
        let p = c.otherParticipants.first ?? Synthetic.me
        let base = Int64(Date().timeIntervalSince1970 * 1_000_000) - 60 * 60_000_000
        func m(_ id: String, _ j: Int, fromMe: Bool, text: String) -> Message {
            Message(id: id, seq: Int64(j), conversationId: c.id, senderId: fromMe ? "me" : p.id, senderName: fromMe ? "" : p.name,
                    fromMe: fromMe, ts: base + Int64(j) * 60_000_000, status: fromMe ? "delivered" : "received", protocol: "rcs", text: text)
        }
        var msgs: [Message] = []
        for j in 0..<40 { msgs.append(m("menus-old\(j)", j - 40, fromMe: j % 2 == 0, text: "older message \(j)")) }
        var incoming = m("menus-in", 10, fromMe: false, text: "plain incoming text")
        incoming.reactions = [Reaction(emoji: "😮", participantIds: [p.id, "me"], fromMe: true)]
        msgs.append(incoming)
        var two = m("menus-two", 11, fromMe: true, text: "two attachments")
        two.attachments = [Attachment(index: 0, kind: "image", mime: "image/jpeg", name: "a.jpg", size: 1000, width: 400, height: 300, hasThumbnail: true),
                           Attachment(index: 1, kind: "file", mime: "application/pdf", name: "b.pdf", size: 2000)]
        msgs.append(two)
        var photo = m("menus-photo", 12, fromMe: false, text: "")
        photo.attachments = [Attachment(index: 0, kind: "image", mime: "image/png", name: "c.png", size: 500, width: 300, height: 400, hasThumbnail: true)]
        msgs.append(photo)
        var failedOld = m("menus-failed", 13, fromMe: true, text: "failed on the phone")
        failedOld.status = "failed"
        failedOld.statusText = "Carrier rejected the message"
        msgs.append(failedOld)
        var tmpFailed = m("tmp:menus-1", 14, fromMe: true, text: "never left the hub")
        tmpFailed.status = "failed"
        tmpFailed.statusText = "Hub offline"
        msgs.append(tmpFailed)
        var tmpSending = m("tmp:menus-2", 15, fromMe: true, text: "on its way")
        tmpSending.status = "sending"
        msgs.append(tmpSending)
        msgs.append(m("menus-last-in", 16, fromMe: false, text: "newest incoming"))
        return (c, msgs)
    }

    static func titles(_ menu: NSMenu?) -> [String] {
        (menu?.items ?? []).map { $0.isSeparatorItem ? "—" : $0.title }
    }

    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let (c, msgs) = Self.data()
        let rig = try await ThreadLab.makeRig(lab, conversation: c, messages: msgs, limit: msgs.count - 3,
                                        size: NSSize(width: 760, height: 900))
        lab.step("open")
        lab.expect(await ThreadLab.settle(rig), "never applied the first snapshot")
        await lab.pump(0.3)
        lab.snapshot(rig.window, "open")
        let vc = rig.controller

        lab.step("menus")
        let expected: [(String, [String])] = [
            ("menus-in", ["Tapback", "Reply", "Copy", "Delete…"]),
            ("menus-two", ["Tapback", "Reply", "Save Photo 1 to Downloads", "Copy Photo 1", "Save Attachment 2 to Downloads",
                           "Copy Attachment 2", "—", "Copy", "Delete…"]),
            ("menus-photo", ["Tapback", "Reply", "Save Photo to Downloads", "Copy Photo", "—", "Delete…"]),
            ("menus-failed", ["Tapback", "Reply", "Copy", "Delete…", "Copy Error"]),
            ("tmp:menus-1", ["Copy", "Try Again", "Remove", "Copy Error"]),
            ("tmp:menus-2", ["Copy", "Remove"]),
        ]
        for (id, want) in expected {
            let got = Self.titles(vc.debugContextMenu(messageId: id))
            lab.expect(got == want, "\(id) menu: \(got) ≠ \(want)")
        }
        if let menu = vc.debugContextMenu(messageId: "menus-in"), let palette = menu.items.first?.submenu {
            lab.expect(palette.presentationStyle == .palette, "tapback row isn't a palette")
            lab.expect(palette.items.map(\.title) == Tapbacks.all, "tapbacks \(palette.items.map(\.title))")
            lab.expect(palette.items.filter { $0.state == .on }.map(\.title) == ["😮"], "your reaction isn't marked")
            ThreadLab.perform(palette, at: 0)
            lab.expect(rig.actions.log.last == "react(menus-in,❤️)", "tapback item: \(rig.actions.log.last ?? "-")")
            if let copy = menu.items.firstIndex(where: { $0.title == "Copy" }) {
                ThreadLab.perform(menu, at: copy)
                lab.expect(rig.actions.log.last == "copyText(plain incoming text)", "Copy: \(rig.actions.log.last ?? "-")")
            }
            if let reply = menu.items.firstIndex(where: { $0.title == "Reply" }) {
                ThreadLab.perform(menu, at: reply)
                lab.expect(rig.actions.log.last == "reply(menus-in)", "Reply: \(rig.actions.log.last ?? "-")")
            }
        } else {
            lab.expect(false, "no tapback palette")
        }
        if let menu = vc.debugContextMenu(messageId: "tmp:menus-1") {
            for (title, want) in [("Try Again", "retry(tmp:menus-1)"), ("Remove", "deleteMessage(tmp:menus-1)"),
                                  ("Copy Error", "copyText(Hub offline)")] {
                if let i = menu.items.firstIndex(where: { $0.title == title }) {
                    ThreadLab.perform(menu, at: i)
                    lab.expect(rig.actions.log.last == want, "\(title): \(rig.actions.log.last ?? "-")")
                }
            }
        }
        if let menu = vc.debugContextMenu(messageId: "menus-two"),
           let i = menu.items.firstIndex(where: { $0.title == "Save Attachment 2 to Downloads" }) {
            ThreadLab.perform(menu, at: i)
            lab.expect(rig.actions.log.last == "saveAttachment(menus-two,1)", "save: \(rig.actions.log.last ?? "-")")
        }

        lab.step("clicks")
        lab.expect(vc.debugClick("badge", messageId: "menus-in"), "no badge to click")
        lab.expect(rig.presenter.log.last == "details(1)", "badge: \(rig.presenter.log.last ?? "-")")
        lab.expect(vc.debugClick("react", messageId: "menus-in"), "no react button")
        lab.expect(rig.presenter.log.last == "picker(😮)", "react button: \(rig.presenter.log.last ?? "-")")
        rig.presenter.lastPick?("👍")
        lab.expect(rig.actions.log.last == "react(menus-in,👍)", "picker pick: \(rig.actions.log.last ?? "-")")
        lab.expect(vc.debugClick("tryAgain", messageId: "tmp:menus-1"), "no Try Again link")
        lab.expect(rig.actions.log.last == "retry(tmp:menus-1)", "Try Again: \(rig.actions.log.last ?? "-")")
        lab.expect(vc.debugClick("delete", messageId: "tmp:menus-1"), "no Delete link")
        lab.expect(rig.actions.log.last == "deleteMessage(tmp:menus-1)", "Delete: \(rig.actions.log.last ?? "-")")
        lab.expect(!vc.debugClick("tryAgain", messageId: "menus-failed"), "Try Again shown on a message that reached the phone")

        lab.step("react-to-latest")
        vc.reactToLatest()
        lab.expect(rig.presenter.log.last == "picker(-)", "⌘T: \(rig.presenter.log.last ?? "-")")
        rig.presenter.lastPick?("😂")
        lab.expect(rig.actions.log.last == "react(menus-last-in,😂)", "⌘T target: \(rig.actions.log.last ?? "-")")

        lab.step("load-earlier")
        let calls = rig.feed.loadEarlierCalls
        lab.expect(vc.debugClick("earlier", messageId: ""), "no Load earlier row")
        lab.expect(rig.feed.loadEarlierCalls == calls + 1, "Load earlier click didn't call loadEarlier")
        lab.expect(await ThreadLab.settle(rig), "never settled after loading earlier")
        lab.expect(!rig.controller.debugState.hasEarlierRow, "Load earlier row still shown with everything loaded")

        lab.step("read-only")
        var ro = c
        ro.readOnly = true
        rig.feed.setConversation(ro)
        lab.expect(await ThreadLab.settle(rig), "never settled after read-only")
        await lab.pump(0.1)
        ThreadLab.expectClean(lab, rig, "read-only")
        lab.expect(!vc.debugClick("react", messageId: "menus-in"), "react button in a read-only conversation")
        rig.feed.setError("Couldn't read messages: disk I/O error (synthetic)")
        lab.expect(await ThreadLab.settle(rig), "never settled after the error")
        await lab.pump(0.1)
        ThreadLab.expectClean(lab, rig, "error strip")
        lab.snapshot(rig.window, "readonly-error")
        rig.window.appearance = NSAppearance(named: .darkAqua)
        await lab.pump(0.2)
        lab.snapshot(rig.window, "readonly-error-dark")
        await lab.waitForIdle(timeout: 5, "after menus")
    }
}

/// Typing bubble on and off; the dots animate without using the CPU.
struct ThreadTypingScenario: LabScenario {
    let name = "thread-typing"
    func run(_ lab: LabContext) async throws {
        await ThreadLab.prewarm()
        let (c, msgs) = ThreadC8Scenario.data()
        let typing = ThreadFakes.Typing()
        let rig = try await ThreadLab.makeRig(lab, conversation: c, messages: msgs, typing: typing)
        lab.step("open")
        lab.expect(await ThreadLab.settle(rig), "never applied the first snapshot")
        lab.step("typing-on")
        typing.set([c.otherParticipants.first?.id ?? "p1"], in: c.id)
        await lab.pump(0.1)
        var s = rig.controller.debugState
        lab.expect(s.typingVisible, "typing row not shown")
        lab.expect(s.isAtBottom, "not at the bottom with the typing row")
        ThreadLab.expectClean(lab, rig, "typing")
        lab.snapshot(rig.window, "typing-light")
        await lab.waitForIdle(timeout: 5, "typing dots animating")
        rig.window.appearance = NSAppearance(named: .darkAqua)
        await lab.pump(0.2)
        lab.snapshot(rig.window, "typing-dark")
        lab.step("typing-off")
        typing.set([], in: c.id)
        await lab.pump(0.1)
        s = rig.controller.debugState
        lab.expect(!s.typingVisible, "typing row still shown")
        lab.expect(s.isAtBottom, "not at the bottom after typing stopped")
        lab.step("typing-scrolled-up")
        let long = await Task.detached { Synthetic.messages(for: c, count: 300) }.value
        let rig2 = try await ThreadLab.makeRig(lab, conversation: c, messages: long, typing: typing)
        lab.expect(await ThreadLab.settle(rig2), "never applied the long thread")
        rig2.controller.debugScroll(toY: 400)
        await ThreadLab.settleFrames()
        let before = rig2.controller.debugState
        typing.set(["p1"], in: c.id)
        await lab.pump(0.1)
        if let id = before.firstVisibleRowId, let f = rig2.controller.debugFrame(ofRowId: id) {
            lab.expect(abs(f.minY - before.firstVisibleRowOffset) <= 1, "typing moved the scrolled-up view")
        }
        typing.set([], in: c.id)
        await lab.waitForIdle(timeout: 5, "after typing")
    }
}
