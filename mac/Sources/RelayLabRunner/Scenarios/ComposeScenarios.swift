import AppKit
import RelayCore
import RelayLab
import RelayUI

/// Add scenarios to `all`.
@MainActor
enum ComposeScenarios {
    static var all: [any LabScenario] {
        [ComposeTypingScenario(), ComposeSendScenario(), ComposeFilesScenario(), ComposeReplyScenario(),
         ComposeNewMessageScenario(), ComposePopoverScenario()]
    }
}

// MARK: - compose-typing

/// 2,000 characters (emoji, ZWJ, RTL, CJK, newlines) inserted in chunks: the
/// height grows line by line, caps at 8 lines, the view stays TextKit 1,
/// nothing stalls, then 40 resizes while typing. Also keys and IME.
struct ComposeTypingScenario: LabScenario {
    let name = "compose-typing"

    static let pieces = ["Hello ", "there, ", "this is ", "a lab ", "message ", "😀 ", "👍🏽 ", "👨‍👩‍👧‍👦 ", "مرحبا ",
                         "كيف حالك ", "日本語の ", "テキスト ", "\n", "ok ", "sounds good ", "see you ", "at the park ",
                         "\n", "e\u{301} ", "Z̷a̸l̵g̶o ", "1234 ", "https://example.com/path "]

    static func text(length: Int) -> [Character] {
        let pieces = Self.pieces
        var out: [Character] = []
        var i = 0
        while out.count < length {
            out.append(contentsOf: pieces[i % pieces.count])
            i += 5
        }
        return Array(out.prefix(length))
    }

    func run(_ lab: LabContext) async throws {
        lab.step("warm-fonts")
        let sample = Self.pieces.joined()
        await Task.detached { ComposeFakes.warmFonts(sample) }.value
        let actions = ComposeFakes.Actions()
        let drafts = ComposeFakes.Drafts()
        let conv = ComposeFakes.conversation(id: "lab-typing", rcs: true)
        var mark = ProcessInfo.processInfo.systemUptime
        var times: [String] = []
        func lap(_ what: String) {
            let now = ProcessInfo.processInfo.systemUptime
            times.append(String(format: "%@ %.0f", what, (now - mark) * 1000))
            mark = now
        }
        // The process's first window (lab cost, 10–30 ms) gets its own turn, as
        // an app's window exists long before any composer does.
        let w = ComposeFakes.window(lab, size: NSSize(width: 640, height: 420), dark: false, title: "compose-typing")
        w.showOffscreen()
        lap("window")
        await lab.pump(0.1)
        mark = ProcessInfo.processInfo.systemUptime
        let composer = ComposerViewController(mode: .conversation(conv), actions: actions, drafts: drafts)
        lap("init")
        _ = composer.view
        lap("loadView")
        ComposeFakes.host(composer, in: w)
        lap("host")
        w.displayIfNeeded()
        lap("display")
        CATransaction.flush()
        lap("flush")
        lab.note("first composer (ms): " + times.joined(separator: ", "))
        await lab.pump(0.3)
        let tv = composer.textView

        lab.step("empty")
        lab.expect(tv.textLayoutManager == nil, "composer text view isn't TextKit 1")
        lab.expect(w.firstResponder === tv, "composer didn't take focus on appear")
        let h0 = composer.preferredHeight
        lab.expect((40...56).contains(h0), "single-line composer height \(h0) (want ~47)")
        lab.snapshot(w, "empty-light")

        lab.step("type")
        let chars = Self.text(length: 2_000)
        var heights: [CGFloat] = [h0]
        var rng = SplitMix64(seed: 4)
        var i = 0
        var chunks = 0
        var slow: [(Double, Int, String)] = []
        var since = ProcessInfo.processInfo.systemUptime
        var pending = ""
        // Known AppKit behaviour, measured and accepted (ComposerViewController
        // init): once this mixed-script draft passes 1,500 chars the composer
        // lays out non-contiguously, where TextKit 1 can log a guarded "!!!"
        // message. gate.sh allows exactly that message from the switch until
        // the draft is cleared; below it (contiguous) any "!!!" fails.
        var ncAt: Int?
        while i < chars.count {
            let n = Int.random(in: 1...24, using: &rng)
            let chunk = String(chars[i..<min(chars.count, i + n)])
            tv.insertText(chunk, replacementRange: tv.selectedRange())
            if ncAt == nil, composer.usesNonContiguousLayout {
                ncAt = (tv.string as NSString).length
                LabAppKitLog.allow("_NSLayoutTreeSetOutsideDrawsUponLineFragmentAtGlyphIndex")
            }
            pending += chunk
            i += n
            chunks += 1
            if chunks % 2 == 0 {
                await lab.pump(0.004)
                heights.append(composer.preferredHeight)
                let now = ProcessInfo.processInfo.systemUptime
                slow.append(((now - since) * 1000, chunks, pending))
                since = now
                pending = ""
            }
            if chunks == 12 {
                await lab.pump(0.05)
                lab.step("snapshot-few-lines")   // snapshots run on main; keep them out of "type"
                lab.snapshot(w, "few-lines-light")
                lab.step("type")
                since = ProcessInfo.processInfo.systemUptime
            }
        }
        for x in slow.sorted(by: { $0.0 > $1.0 }).prefix(4) {
            lab.note(String(format: "slow turn %.0f ms at chunk %d: %@", x.0, x.1, x.2.debugDescription))
        }
        await lab.pump(0.2)
        heights.append(composer.preferredHeight)
        let expected = String(chars)
        lab.expect(composer.text == expected, "text after typing differs (\(composer.text.count) vs \(expected.count) chars)")
        var monotonic = true
        for k in 1..<heights.count where heights[k] + 0.5 < heights[k - 1] { monotonic = false }
        lab.expect(monotonic, "height shrank while only inserting: \(heights.prefix(40))")
        let distinct = Set(heights.map { Int($0) })
        lab.expect(distinct.count >= 5, "height didn't grow line by line (distinct heights \(distinct.sorted()))")
        let cap = heights.max() ?? 0
        lab.expect(cap > h0 + 80 && cap < h0 + 140, "capped height \(cap) isn't ~8 lines (single line \(h0))")
        lab.expect(abs((heights.last ?? 0) - cap) < 0.5, "final height \(heights.last ?? 0) isn't the cap \(cap)")
        if let scroll = tv.enclosingScrollView {
            lab.expect(tv.frame.height > scroll.contentSize.height + 100,
                       "capped text doesn't scroll (doc \(tv.frame.height), visible \(scroll.contentSize.height))")
        }
        lab.expect(tv.textLayoutManager == nil, "composer switched to TextKit 2")
        lab.expect(drafts.draft(for: conv.id) == expected, "draft not saved on edit")
        lab.expect(actions.typingPings.count > 10 && actions.typingPings.allSatisfy { $0 == conv.id },
                   "typing pings: \(actions.typingPings.count)")
        lab.expect(actions.sends.isEmpty, "typing sent something")
        lab.note("heights: \(distinct.sorted()), chunks \(chunks)")
        lab.step("snapshot-capped")
        lab.snapshot(w, "capped-light")

        lab.expect((ComposerViewController.nonContiguousAbove...ComposerViewController.nonContiguousAbove + 30).contains(ncAt ?? -1),
                   "composer went non-contiguous at \(ncAt.map(String.init) ?? "never") chars (want just past \(ComposerViewController.nonContiguousAbove))")
        if ncAt == nil { LabAppKitLog.allow("_NSLayoutTreeSetOutsideDrawsUponLineFragmentAtGlyphIndex") }   // keep BEGIN/END paired

        lab.step("resize-while-typing")
        let widths: [CGFloat] = [520, 760, 420, 900, 640]
        var maxResize = 0.0, maxInsert = 0.0
        for k in 0..<40 {
            let t0 = ProcessInfo.processInfo.systemUptime
            w.resize(to: NSSize(width: widths[k % widths.count], height: 420))
            let t1 = ProcessInfo.processInfo.systemUptime
            tv.insertText(k % 5 == 0 ? "\n" : "more text 😀 ", replacementRange: tv.selectedRange())
            let t2 = ProcessInfo.processInfo.systemUptime
            maxResize = max(maxResize, t1 - t0)
            maxInsert = max(maxInsert, t2 - t1)
            await lab.pump(0.01)
        }
        lab.note(String(format: "resize max %.1f ms, insert max %.1f ms", maxResize * 1000, maxInsert * 1000))
        w.resize(to: NSSize(width: 640, height: 420))
        await lab.pump(0.2)
        lab.expect(abs(composer.preferredHeight - cap) < 0.5, "height after resizes \(composer.preferredHeight) isn't the cap \(cap)")
        lab.expect(abs(composer.view.frame.width - 640) < 1, "composer didn't follow the window width")

        lab.step("dark")
        w.appearance = NSAppearance(named: .darkAqua)
        await lab.pump(0.2)
        lab.snapshot(w, "capped-dark")

        lab.step("clear")
        tv.selectAll(nil)
        tv.insertText("", replacementRange: tv.selectedRange())
        await lab.pump(0.1)
        LabAppKitLog.endAllow()   // the long draft is gone
        lab.expect(abs(composer.preferredHeight - h0) < 0.5, "height after clearing \(composer.preferredHeight) isn't single-line \(h0)")
        lab.expect(drafts.draft(for: conv.id) == nil, "clearing didn't clear the draft")
        lab.snapshot(w, "empty-dark")

        lab.step("ime")
        tv.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0),
                         replacementRange: NSRange(location: NSNotFound, length: 0))
        lab.expect(tv.hasMarkedText(), "marked text didn't take")
        ComposeFakes.press(36, "\r", on: tv, in: w)
        await lab.pump(0.05)
        lab.expect(actions.sends.isEmpty, "Return sent while an IME was composing")
        tv.unmarkText()
        tv.selectAll(nil)
        tv.insertText("", replacementRange: tv.selectedRange())

        lab.step("keys")
        tv.insertText("hello", replacementRange: tv.selectedRange())
        ComposeFakes.press(36, "\r", mods: .shift, on: tv, in: w)
        ComposeFakes.press(36, "\r", mods: .option, on: tv, in: w)
        tv.insertText("world", replacementRange: tv.selectedRange())
        await lab.pump(0.05)
        lab.expect(composer.text == "hello\n\nworld", "⇧Return/⌥Return didn't insert newlines: \(composer.text.debugDescription)")
        lab.expect(actions.sends.isEmpty, "⇧Return/⌥Return sent")
        actions.sendDelay = 0.05
        ComposeFakes.press(36, "\r", on: tv, in: w)
        let sent = await ComposeFakes.waitUntil(lab) { !composer.isSending && composer.text.isEmpty }
        lab.expect(sent, "Return didn't send and clear")
        lab.expect(actions.sends.last?.text == "hello\n\nworld", "sent text: \(actions.sends.last?.text.debugDescription ?? "nil")")
        ComposeFakes.press(36, "\r", on: tv, in: w)   // empty: nothing to send
        await lab.pump(0.1)
        lab.expect(actions.sends.count == 1, "Return on empty text sent")
        lab.expect(tv.textLayoutManager == nil, "composer switched to TextKit 2")
        await lab.waitForIdle(timeout: 6, "after typing")
    }
}

// MARK: - compose-send

/// v1 semantics: Return clears the text and reply at once and the field stays
/// editable; a refused send puts the text (and reply) back only if nothing new
/// was typed. Files go out with the caption on the first; New Message mode
/// restores text and files on failure.
struct ComposeSendScenario: LabScenario {
    let name = "compose-send"

    func run(_ lab: LabContext) async throws {
        let actions = ComposeFakes.Actions()
        actions.sendDelay = 0.4
        let conv = ComposeFakes.conversation(id: "lab-send", rcs: false, others: [ComposeFakes.ann, ComposeFakes.ben])
        let drafts = ComposeFakes.Drafts(["lab-send": "Draft from before"])
        let composer = ComposerViewController(mode: .conversation(conv), actions: actions, drafts: drafts)
        let w = ComposeFakes.window(lab, size: NSSize(width: 600, height: 300), dark: false, title: "compose-send")
        ComposeFakes.host(composer, in: w)
        w.showOffscreen()
        await lab.pump(0.3)
        let tv = composer.textView

        lab.step("draft-restored")
        lab.expect(composer.text == "Draft from before", "draft not restored: \(composer.text.debugDescription)")
        lab.snapshot(w, "draft-sms-light")

        lab.step("success")
        let quoted = ComposeFakes.message("m-quoted", in: conv, from: ComposeFakes.ann, text: "Are we still on for lunch?")
        composer.setReply(quoted, in: conv)
        tv.selectAll(nil)
        tv.insertText("Hello there", replacementRange: tv.selectedRange())
        ComposeFakes.press(36, "\r", on: tv, in: w)
        await lab.pump(0.05)
        let send = ComposeFakes.button("compose.send", in: composer.view)
        let attach = ComposeFakes.button("compose.attach", in: composer.view)
        lab.expect(composer.isSending, "not sending after Return")
        lab.expect(composer.text.isEmpty && composer.replyMessage == nil, "Return didn't clear text and reply at once")
        lab.expect(drafts.draft(for: conv.id) == nil, "draft not cleared at Return")
        lab.expect(tv.isEditable && attach?.isEnabled == true, "field locked while sending")
        lab.expect(send?.isEnabled == false, "Send enabled while sending")
        // The next message can be typed at once; Return mid-send must not double-send.
        tv.insertText("Next one", replacementRange: tv.selectedRange())
        ComposeFakes.press(36, "\r", on: tv, in: w)
        lab.snapshot(w, "sending-light")
        let done = await ComposeFakes.waitUntil(lab) { !composer.isSending }
        lab.expect(done, "send never finished")
        lab.expect(actions.sends == [.init(text: "Hello there", conversationId: conv.id, replyToId: "m-quoted")],
                   "sends: \(actions.sends)")
        lab.expect(composer.text == "Next one", "typing during the send was lost: \(composer.text.debugDescription)")
        lab.expect(composer.replyMessage == nil, "reply came back after success")
        lab.expect(drafts.draft(for: conv.id) == "Next one", "draft doesn't hold the new text")
        lab.expect(send?.isEnabled == true, "Send not re-enabled")

        lab.step("failure")
        actions.sendResult = false
        composer.setReply(quoted, in: conv)
        tv.selectAll(nil)
        tv.insertText("This one fails", replacementRange: tv.selectedRange())
        send?.performClick(nil)
        await lab.pump(0.05)
        lab.expect(composer.isSending, "send button didn't send")
        lab.expect(composer.text.isEmpty, "send button didn't clear the text")
        _ = await ComposeFakes.waitUntil(lab) { !composer.isSending }
        lab.expect(actions.sends.count == 2 && actions.sends.last?.replyToId == "m-quoted", "failure send: \(actions.sends)")
        lab.expect(composer.text == "This one fails", "failure didn't restore the text: \(composer.text.debugDescription)")
        lab.expect(composer.replyMessage?.id == "m-quoted", "failure didn't restore the reply")
        lab.expect(drafts.draft(for: conv.id) == "This one fails", "failure lost the draft")
        lab.expect(tv.isEditable && send?.isEnabled == true, "controls not re-enabled after failure")
        lab.snapshot(w, "failed-kept-light")
        w.appearance = NSAppearance(named: .darkAqua)
        await lab.pump(0.15)
        lab.snapshot(w, "failed-kept-dark")

        lab.step("failure-keeps-new-typing")
        composer.setReply(nil, in: nil)
        ComposeFakes.press(36, "\r", on: tv, in: w)
        await lab.pump(0.05)
        tv.insertText("typed meanwhile", replacementRange: tv.selectedRange())
        _ = await ComposeFakes.waitUntil(lab) { !composer.isSending }
        lab.expect(actions.sends.count == 3, "retry not sent: \(actions.sends.count)")
        lab.expect(composer.text == "typed meanwhile", "a refused send overwrote new typing: \(composer.text.debugDescription)")
        actions.sendResult = true
        tv.selectAll(nil)
        tv.insertText("", replacementRange: tv.selectedRange())

        lab.step("files-with-caption")
        let dir = lab.outDir.appendingPathComponent("compose-send-files", isDirectory: true)
        let files = try await Task.detached { try ComposeFakes.makeFiles(count: 2, in: dir) }.value
        let textSends = actions.sends.count
        composer.stage(files)
        tv.selectAll(nil)
        tv.insertText("  Two files  ", replacementRange: tv.selectedRange())
        ComposeFakes.press(36, "\r", on: tv, in: w)
        await lab.pump(0.05)
        lab.expect(actions.fileSends == [.init(urls: files, conversationId: conv.id, caption: "Two files")],
                   "file sends: \(actions.fileSends)")
        lab.expect(actions.sends.count == textSends, "files also sent a text message")
        lab.expect(composer.text.isEmpty && composer.stagedFiles.isEmpty, "files send didn't clear")
        composer.stage(files)
        ComposeFakes.press(36, "\r", on: tv, in: w)
        await lab.pump(0.05)
        lab.expect(actions.fileSends.last?.caption == nil, "empty caption wasn't nil")

        lab.step("new-message-mode")
        let box = ComposeSendBox()
        let nm = ComposerViewController(mode: .newMessage(onSend: { text, files in
            box.calls.append((text, files))
            try? await Task.sleep(nanoseconds: 100_000_000)
            return box.results.isEmpty ? true : box.results.removeFirst()
        }), actions: actions, drafts: nil)
        let w2 = ComposeFakes.window(lab, size: NSSize(width: 600, height: 200), dark: false, title: "compose-send-new")
        ComposeFakes.host(nm, in: w2)
        w2.showOffscreen()
        await lab.pump(0.2)
        let pingsBefore = actions.typingPings.count
        nm.focus()
        nm.stage([files[0]])
        nm.textView.insertText("First message", replacementRange: nm.textView.selectedRange())
        ComposeFakes.press(36, "\r", on: nm.textView, in: w2)
        await lab.pump(0.02)
        lab.expect(nm.text.isEmpty && nm.stagedFiles.isEmpty, "New Message Return didn't clear at once")
        _ = await ComposeFakes.waitUntil(lab) { box.calls.count == 1 && !nm.isSending }
        lab.expect(nm.text == "First message" && nm.stagedFiles == [files[0]], "New Message failure didn't keep text and files")
        ComposeFakes.press(36, "\r", on: nm.textView, in: w2)
        _ = await ComposeFakes.waitUntil(lab) { box.calls.count == 2 && !nm.isSending }
        lab.expect(nm.text.isEmpty && nm.stagedFiles.isEmpty, "New Message success didn't clear")
        lab.expect(box.calls.last?.0 == "First message" && box.calls.last?.1 == [files[0]], "onSend args")
        lab.expect(actions.typingPings.count == pingsBefore, "New Message mode sent typing pings")
        await lab.waitForIdle(timeout: 5, "after send")
    }
}

@MainActor
final class ComposeSendBox {
    var results: [Bool] = [false, true]
    var calls: [(String, [URL])] = []
}

// MARK: - compose-files

/// Stage 30 files (thumbnails decode off main), remove some, paste files,
/// image data and text, attach via the picker hook, and restore staged files
/// in a new composer for the same conversation.
struct ComposeFilesScenario: LabScenario {
    let name = "compose-files"

    func run(_ lab: LabContext) async throws {
        let dir = lab.outDir.appendingPathComponent("compose-files", isDirectory: true)
        let files = try await Task.detached { try ComposeFakes.makeFiles(count: 30, in: dir) }.value
        let actions = ComposeFakes.Actions()
        let conv = ComposeFakes.conversation(id: "lab-files", rcs: true)
        var composer = ComposerViewController(mode: .conversation(conv), actions: actions, drafts: ComposeFakes.Drafts())
        composer.pasteDirectory = lab.outDir.appendingPathComponent("compose-paste", isDirectory: true).absoluteURL
        let w = ComposeFakes.window(lab, size: NSSize(width: 700, height: 300), dark: false, title: "compose-files")
        ComposeFakes.host(composer, in: w)
        w.showOffscreen()
        await lab.pump(0.3)
        let h0 = composer.preferredHeight

        lab.step("stage-30")
        composer.stage(files)
        await lab.pump(0.05)
        lab.expect(composer.stagedFiles == files, "staged \(composer.stagedFiles.count) of 30")
        let chipCount = ComposeFakes.views("compose.chip", in: composer.view).count
        lab.expect(chipCount == 30, "chips: \(chipCount)")
        lab.expect(composer.preferredHeight > h0 + 30, "strip didn't add height")
        lab.expect(ComposeFakes.button("compose.send", in: composer.view)?.isEnabled == true, "send disabled with files and no text")
        await lab.pump(0.6)   // thumbnails
        lab.snapshot(w, "staged-light")
        w.appearance = NSAppearance(named: .darkAqua)
        await lab.pump(0.15)
        lab.snapshot(w, "staged-dark")
        w.appearance = NSAppearance(named: .aqua)

        lab.step("remove")
        let removeIdx = [0, 3, 7, 12, 19, 25, 29]
        let chips = ComposeFakes.views("compose.chip", in: composer.view)
        for i in removeIdx {
            guard chips.indices.contains(i), let b = ComposeFakes.button("compose.chip.remove", in: chips[i]) else {
                lab.expect(false, "no remove button on chip \(i)")
                continue
            }
            b.performClick(nil)
            await lab.pump(0.01)
        }
        let kept = files.enumerated().filter { !removeIdx.contains($0.offset) }.map(\.element)
        lab.expect(composer.stagedFiles == kept, "after removing 7: \(composer.stagedFiles.count) staged, wrong ones?")
        lab.expect(ComposeFakes.views("compose.chip", in: composer.view).count == 23, "chips after removal")
        composer.stage([kept[0], kept[1]])
        lab.expect(composer.stagedFiles.count == 23, "duplicates were staged")

        lab.step("paste")
        let pb = NSPasteboard(name: NSPasteboard.Name("RelayLab.compose.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.writeObjects([files[0] as NSURL, files[3] as NSURL])
        composer.paste(from: pb)
        lab.expect(composer.stagedFiles.count == 25, "pasted file URLs not staged (\(composer.stagedFiles.count))")
        pb.clearContents()
        if let png = ComposeFakes.imageData(index: 5) { pb.setData(png, forType: .png) }
        composer.paste(from: pb)
        let pasted = await ComposeFakes.waitUntil(lab) { composer.stagedFiles.count == 26 }
        lab.expect(pasted, "pasted image not staged")
        if let last = composer.stagedFiles.last {
            lab.expect(last.lastPathComponent.hasPrefix("Pasted Image ") && last.pathExtension == "png",
                       "pasted file name \(last.lastPathComponent)")
            lab.expect(last.path.hasPrefix(composer.pasteDirectory.path), "pasted file outside pasteDirectory")
            lab.expect(FileManager.default.fileExists(atPath: last.path), "pasted file missing")
        }
        pb.clearContents()
        let tiffImage = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { r in
            NSColor.systemTeal.setFill()
            r.fill()
            return true
        }
        if let tiff = tiffImage.tiffRepresentation { pb.setData(tiff, forType: .tiff) }
        composer.paste(from: pb)
        let tiffed = await ComposeFakes.waitUntil(lab) { composer.stagedFiles.count == 27 }
        lab.expect(tiffed && composer.stagedFiles.last?.pathExtension == "png", "pasted TIFF not converted to PNG and staged")
        pb.clearContents()
        pb.setString("pasted words", forType: .string)
        composer.paste(from: pb)
        lab.expect(composer.text == "pasted words", "plain text paste: \(composer.text.debugDescription)")

        lab.step("attach-button")
        composer.filePicker = { done in done([files[3]]) }   // stands in for NSOpenPanel
        ComposeFakes.button("compose.attach", in: composer.view)?.performClick(nil)
        lab.expect(composer.stagedFiles.count == 27, "attach re-staged a staged file")
        composer.filePicker = { done in done([files[7]]) }
        ComposeFakes.button("compose.attach", in: composer.view)?.performClick(nil)
        lab.expect(composer.stagedFiles.count == 28 && composer.stagedFiles.last == files[7], "attach didn't stage")

        lab.step("restore-in-new-composer")
        let before = composer.stagedFiles
        composer.view.removeFromSuperview()
        composer = ComposerViewController(mode: .conversation(conv), actions: actions, drafts: ComposeFakes.Drafts())
        ComposeFakes.host(composer, in: w)
        await lab.pump(0.3)
        lab.expect(composer.stagedFiles == before, "staged files not kept across composers for the conversation")
        lab.snapshot(w, "restored-light")

        lab.step("send-all")
        ComposeFakes.press(36, "\r", on: composer.textView, in: w)
        await lab.pump(0.05)
        lab.expect(actions.fileSends.count == 1 && actions.fileSends.first?.urls == before, "send of 28 files")
        lab.expect(composer.stagedFiles.isEmpty, "staged files not cleared after send")
        lab.expect(abs(composer.preferredHeight - h0) < 0.5, "height not back after sending files")
        await lab.waitForIdle(timeout: 5, "after files")
    }
}

// MARK: - compose-reply

struct ComposeReplyScenario: LabScenario {
    let name = "compose-reply"

    func run(_ lab: LabContext) async throws {
        let actions = ComposeFakes.Actions()
        let conv = ComposeFakes.conversation(id: "lab-reply", rcs: true, others: [ComposeFakes.ann, ComposeFakes.noName])
        let composer = ComposerViewController(mode: .conversation(conv), actions: actions, drafts: ComposeFakes.Drafts())
        let w = ComposeFakes.window(lab, size: NSSize(width: 560, height: 260), dark: false, title: "compose-reply")
        ComposeFakes.host(composer, in: w)
        w.showOffscreen()
        await lab.pump(0.3)
        let h0 = composer.preferredHeight

        lab.step("set")
        let m = ComposeFakes.message("r1", in: conv, from: ComposeFakes.ann,
                                     text: "Can you pick up the cake on the way? The bakery closes at six, so no later than 5:30 please")
        composer.setReply(m, in: conv)
        await lab.pump(0.1)
        lab.expect(composer.replyMessage?.id == "r1", "reply not set")
        let row = ComposeFakes.views("compose.reply", in: composer.view).first
        lab.expect(row?.isHidden == false, "reply row hidden")
        let texts = row.map { ComposeFakes.labels(in: $0) } ?? []
        lab.expect(texts.contains("Replying to Ann Fake:"), "reply title: \(texts)")
        lab.expect(composer.preferredHeight > h0 + 15, "reply row didn't add height")
        lab.expect(w.firstResponder === composer.textView, "reply didn't focus the text")
        lab.snapshot(w, "reply-light")
        w.appearance = NSAppearance(named: .darkAqua)
        await lab.pump(0.15)
        lab.snapshot(w, "reply-dark")
        w.appearance = NSAppearance(named: .aqua)

        lab.step("esc")
        ComposeFakes.press(53, "\u{1b}", on: composer.textView, in: w)
        await lab.pump(0.05)
        lab.expect(composer.replyMessage == nil, "Esc didn't clear the reply")
        lab.expect(abs(composer.preferredHeight - h0) < 0.5, "height not restored after Esc")

        lab.step("cancel-button")
        composer.setReply(m, in: conv)
        ComposeFakes.button("compose.reply.cancel", in: composer.view)?.performClick(nil)
        lab.expect(composer.replyMessage == nil, "cancel button didn't clear the reply")

        lab.step("wording")
        let mine = ComposeFakes.message("r2", in: conv, from: nil, text: "")
        composer.setReply(mine, in: conv)
        await lab.pump(0.05)
        let t2 = ComposeFakes.views("compose.reply", in: composer.view).first.map { ComposeFakes.labels(in: $0) } ?? []
        lab.expect(t2.contains("Replying to yourself:") && t2.contains("Attachment"), "own/attachment wording: \(t2)")
        var anon = ComposeFakes.message("r3", in: conv, from: ComposeFakes.noName, text: "hi")
        anon.senderName = ""
        composer.setReply(anon, in: conv)
        await lab.pump(0.05)
        let t3 = ComposeFakes.views("compose.reply", in: composer.view).first.map { ComposeFakes.labels(in: $0) } ?? []
        lab.expect(t3.contains("Replying to (555) 010-0003:"), "participant fallback wording: \(t3)")
        lab.snapshot(w, "reply-number-light")

        lab.step("other-conversation")
        let other = ComposeFakes.conversation(id: "lab-other")
        composer.setReply(ComposeFakes.message("x", in: other, from: ComposeFakes.ann, text: "elsewhere"), in: other)
        lab.expect(composer.replyMessage == nil, "a message from another conversation became the reply")
        composer.setReply(m, in: conv)
        composer.setReply(nil, in: nil)
        lab.expect(composer.replyMessage == nil, "setReply(nil) didn't clear")
        lab.expect(actions.sends.isEmpty, "reply flow sent something")
        await lab.waitForIdle(timeout: 5, "after reply")
    }
}

extension ComposeFakes {
    /// String values of the (non-editable) labels under `v`.
    static func labels(in v: NSView) -> [String] {
        var out: [String] = []
        func walk(_ x: NSView) {
            if let t = x as? NSTextField, !t.isEditable { out.append(t.stringValue) }
            for s in x.subviews { walk(s) }
        }
        walk(v)
        return out
    }
}
