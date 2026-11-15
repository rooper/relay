import AppKit
import CoreText
import ImageIO
import RelayCore
import RelayLab
import RelayUI
import UniformTypeIdentifiers

/// Fakes and helpers for the compose scenarios. Synthetic data only.
@MainActor
enum ComposeFakes {
    // MARK: Actions

    /// Records every call. `send` waits `sendDelay` and returns `sendResult`.
    final class Actions: RelayActions {
        struct TextSend: Equatable { var text: String; var conversationId: String; var replyToId: String? }
        struct FileSend: Equatable { var urls: [URL]; var conversationId: String; var caption: String? }
        struct NewSend: Equatable { var recipients: [Person]; var groupName: String; var text: String; var files: [URL] }

        var sendResult = true
        var sendNewResult = true
        var sendDelay: Double = 0.2
        private(set) var sends: [TextSend] = []
        private(set) var fileSends: [FileSend] = []
        private(set) var newSends: [NewSend] = []
        private(set) var typingPings: [String] = []
        private(set) var cancelNewMessageCount = 0
        private(set) var copied: [String] = []
        private(set) var calls: [String] = []

        func select(conversationId: String?) { calls.append("select \(conversationId ?? "nil")") }
        func startNewMessage() { calls.append("startNewMessage") }
        func cancelNewMessage() { cancelNewMessageCount += 1; calls.append("cancelNewMessage") }
        func open(searchHit: LocalStore.SearchHit) { calls.append("open hit") }
        func toggleUnread(_ c: Conversation) { calls.append("toggleUnread \(c.id)") }
        func togglePin(_ c: Conversation) { calls.append("togglePin \(c.id)") }
        func toggleMute(_ c: Conversation) { calls.append("toggleMute \(c.id)") }
        func toggleArchive(_ c: Conversation) { calls.append("toggleArchive \(c.id)") }
        func delete(_ c: Conversation) { calls.append("delete \(c.id)") }
        func block(_ c: Conversation) { calls.append("block \(c.id)") }
        func markReadIfNeeded(conversationId: String) { calls.append("markRead \(conversationId)") }
        func addToContacts(number: String, suggestedName: String) { calls.append("addToContacts \(number)") }
        func react(to message: Message, emoji: String) { calls.append("react \(emoji)") }
        func reply(to message: Message) { calls.append("reply \(message.id)") }
        func retry(_ message: Message) { calls.append("retry") }
        func deleteMessage(_ message: Message) { calls.append("deleteMessage") }
        func saveAttachment(_ message: Message, _ attachment: Attachment) { calls.append("save") }
        func copyAttachment(_ message: Message, _ attachment: Attachment) { calls.append("copyAttachment") }
        func openAttachment(_ message: Message, _ attachment: Attachment) { calls.append("openAttachment") }
        func copyText(_ text: String) { copied.append(text) }

        func send(text: String, conversationId: String, replyToId: String?) async -> Bool {
            sends.append(TextSend(text: text, conversationId: conversationId, replyToId: replyToId))
            try? await Task.sleep(nanoseconds: UInt64(max(0, sendDelay) * 1e9))
            return sendResult
        }

        func sendFiles(_ urls: [URL], conversationId: String, caption: String?) {
            fileSends.append(FileSend(urls: urls, conversationId: conversationId, caption: caption))
        }

        func sendNew(to recipients: [Person], groupName: String, text: String, files: [URL]) async -> Bool {
            newSends.append(NewSend(recipients: recipients, groupName: groupName, text: text, files: files))
            try? await Task.sleep(nanoseconds: UInt64(max(0, sendDelay) * 1e9))
            return sendNewResult
        }

        func typingPing(conversationId: String) { typingPings.append(conversationId) }
        func stageFiles(_ urls: [URL], conversationId: String) { calls.append("stageFiles \(urls.count)") }
        func openSettings() { calls.append("openSettings") }
        func openPairing() { calls.append("openPairing") }
        func reclaim() { calls.append("reclaim") }
        func resync() { calls.append("resync") }
    }

    // MARK: Drafts

    final class Drafts: DraftsProviding {
        private(set) var store: [String: String] = [:]
        private(set) var setCount = 0

        init(_ initial: [String: String] = [:]) { store = initial }

        func draft(for conversationId: String) -> String? { store[conversationId] }

        func setDraft(_ text: String, for conversationId: String) {
            setCount += 1
            store[conversationId] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }

        func subscribe(_ onChange: @escaping @MainActor (Set<String>) -> Void) -> FeedSubscription { FeedSubscription {} }
    }

    // MARK: People

    /// 5,000 synthetic people; search and lookup run off main with a random
    /// delay so results can arrive out of order (the UI must drop stale ones).
    final class People: PeopleProviding {
        private(set) var current: PeopleSnapshot
        let conversations: [Conversation]
        var searchJitter: Double = 0.04
        private(set) var refreshCount = 0
        private(set) var searchCount = 0
        private(set) var lookupCount = 0
        private var handlers: [Int: @MainActor @Sendable (PeopleSnapshot) -> Void] = [:]
        private var nextId = 0

        init(people: [Person], conversations: [Conversation], loading: Bool = false, error: String? = nil) {
            current = PeopleSnapshot(people: people, loading: loading, error: error)
            self.conversations = conversations
        }

        func subscribe(_ onChange: @escaping @MainActor @Sendable (PeopleSnapshot) -> Void) -> FeedSubscription {
            let id = nextId
            nextId += 1
            handlers[id] = onChange
            return FeedSubscription { [weak self] in Task { @MainActor in self?.handlers[id] = nil } }
        }

        func push(_ s: PeopleSnapshot) {
            current = s
            let hs = Array(handlers.values)
            Task { @MainActor in for h in hs { h(s) } }
        }

        func refresh() { refreshCount += 1 }

        func search(_ query: String, excluding: Set<String>) async -> [Person] {
            searchCount += 1
            let all = current.people
            let delay = UInt64(Double.random(in: 0...max(0, searchJitter)) * 1e9)
            return await Task.detached(priority: .userInitiated) {
                try? await Task.sleep(nanoseconds: delay)
                return PeopleIndex.search(query, in: all, excluding: excluding)
            }.value
        }

        func conversation(with people: [Person]) async -> Conversation? {
            lookupCount += 1
            let convs = conversations
            return await Task.detached(priority: .userInitiated) {
                PeopleIndex.conversation(with: people, in: convs)
            }.value
        }
    }

    nonisolated static let firstNames = ["Ann", "Ben", "Cara", "Dev", "Eli", "Fay", "Gus", "Hana", "Ivo", "Jun", "Kai", "Lena", "Moe",
                             "Nia", "Oz", "Pia", "Quin", "Rae", "Sol", "Tia", "Uma", "Vic", "Wes", "Xan", "Yara", "Zed",
                             "Annika", "Bennett", "Andre", "Anouk"]
    nonisolated static let lastNames = ["Fake", "Sample", "Tester", "Demo", "Mock", "Lab", "Stub", "Dummy", "Proto", "Pilot",
                            "Draft", "Trial", "Sketch", "Model", "Copy", "Probe", "Spec", "Bench", "Rig", "Synth"]
    nonisolated static let colors = ["#e57373", "#64b5f6", "#81c784", "#ffb74d", "#ba68c8", "#4db6ac", ""]

    /// People from 1,600 synthetic conversations plus synthetic contacts, `count` in all.
    nonisolated static func makePeople(count: Int = 5000) -> (people: [Person], conversations: [Conversation]) {
        let convs = Synthetic.conversations(count: 1600, seed: 11)
        let fromConvs = PeopleIndex.build(contacts: [], conversations: convs).count
        var contacts: [Contact] = []
        let needed = max(0, count - fromConvs)
        let pairs = firstNames.count * lastNames.count
        for k in 0..<needed {
            let name = "\(firstNames[k % firstNames.count]) \(lastNames[(k / firstNames.count) % lastNames.count])"
                + (k >= pairs ? " \(k / pairs + 1)" : "")
            contacts.append(Contact(id: "ct\(k)", name: name, number: String(format: "+1666%07d", k),
                                    formattedNumber: String(format: "(666) %03d-%04d", k / 10000 % 1000, k % 10000),
                                    avatarColor: colors[k % colors.count]))
        }
        return (PeopleIndex.build(contacts: contacts, conversations: convs), convs)
    }

    // MARK: Media

    /// Draws initials avatars off main; no thumbnails.
    final class Media: MediaProviding {
        private var cache: [String: CGImage] = [:]
        private let placeholder: CGImage
        private(set) var avatarRequests = 0

        init?() {
            guard let p = ComposeFakes.drawAvatar(initials: "", hex: "", diameter: 8, scale: 1) else { return nil }
            placeholder = p
        }

        private func cacheKey(_ k: AvatarKey, _ d: CGFloat, _ s: CGFloat) -> String {
            "\(k.participantId)|\(k.initials)|\(k.colorHex)|\(k.isGroup)|\(d)|\(s)"
        }

        func cachedAvatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) -> CGImage? {
            cache[cacheKey(key, diameter, scale)]
        }

        func avatar(_ key: AvatarKey, diameter: CGFloat, scale: CGFloat) async -> CGImage {
            avatarRequests += 1
            let k = cacheKey(key, diameter, scale)
            if let c = cache[k] { return c }
            let initials = key.isGroup ? "👥" : key.initials
            let hex = key.colorHex
            let img = await Task.detached(priority: .utility) {
                ComposeFakes.drawAvatar(initials: initials, hex: hex, diameter: diameter, scale: scale)
            }.value ?? placeholder
            cache[k] = img
            return img
        }

        func cachedThumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) -> CGImage? { nil }
        func thumbnail(_ message: Message, _ attachment: Attachment, maxPixel: Int) async throws -> CGImage? { nil }
    }

    nonisolated static func drawAvatar(initials: String, hex: String, diameter: CGFloat, scale: CGFloat) -> CGImage? {
        let px = max(1, Int(diameter * scale))
        guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        var r: CGFloat = 0.55, g: CGFloat = 0.58, b: CGFloat = 0.63
        var s = hex
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 6, let v = UInt32(s, radix: 16) {
            r = CGFloat((v >> 16) & 0xff) / 255
            g = CGFloat((v >> 8) & 0xff) / 255
            b = CGFloat(v & 0xff) / 255
        }
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 0, y: 0, width: px, height: px))
        let text = initials.isEmpty ? "?" : initials
        let font = CTFontCreateUIFontForLanguage(.system, CGFloat(px) * 0.4, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, CGFloat(px) * 0.4, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        ctx.textPosition = CGPoint(x: (CGFloat(px) - bounds.width) / 2 - bounds.minX,
                                   y: (CGFloat(px) - bounds.height) / 2 - bounds.minY)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }

    /// Typesets and draws `text` at the composer's 14 pt off the main thread,
    /// so the first use of each fallback font (emoji, Arabic, CJK) — a
    /// once-per-process cost like the runner's warm-up — isn't measured as a stall.
    nonisolated static func warmFonts(_ text: String) {
        let font = CTFontCreateUIFontForLanguage(.system, 14, nil) ?? CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        let attrs: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        let framesetter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: 500, height: 4000), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        guard let ctx = CGContext(data: nil, width: 1000, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.scaleBy(x: 2, y: 2)
        CTFrameDraw(frame, ctx)
    }

    // MARK: Data

    static let me = Participant(id: "me", name: "Me", number: "+15550000000", isMe: true)
    static let ann = Participant(id: "p-ann", name: "Ann Fake", number: "+15550100001", formattedNumber: "(555) 010-0001",
                                 avatarColor: "#e57373")
    static let ben = Participant(id: "p-ben", name: "Ben Sample", number: "+15550100002", formattedNumber: "(555) 010-0002",
                                 avatarColor: "#64b5f6")
    static let noName = Participant(id: "p-nn", number: "+15550100003", formattedNumber: "(555) 010-0003")

    static func conversation(id: String, rcs: Bool = true, others: [Participant] = [ann]) -> Conversation {
        Conversation(id: id, seq: 1, name: "", isGroup: others.count > 1, protocol: rcs ? "rcs" : "sms",
                     participants: [me] + others)
    }

    static func message(_ id: String, in c: Conversation, from p: Participant?, text: String) -> Message {
        Message(id: id, seq: 1, conversationId: c.id, senderId: p?.id ?? "me", senderName: p?.name ?? "",
                fromMe: p == nil, ts: Int64(Date().timeIntervalSince1970 * 1_000_000), status: p == nil ? "delivered" : "received",
                protocol: c.protocol, text: text)
    }

    /// `count` files in `dir`: real PNG images, plus fake PDFs, text, movies and docs (long names too). Off main.
    nonisolated static func makeFiles(count: Int, in relativeDir: URL) throws -> [URL] {
        let dir = relativeDir.absoluteURL.standardizedFileURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var out: [URL] = []
        let kinds = ["png", "pdf", "txt", "mov", "png", "docx", "zip", "jpg"]
        for i in 0..<count {
            let ext = kinds[i % kinds.count]
            let name = i % 7 == 3
                ? "A very long file name that keeps going and going to test truncation in the middle \(i).\(ext)"
                : "Lab file \(i).\(ext)"
            let url = dir.appendingPathComponent(name)
            if ext == "png" || ext == "jpg" {
                guard let data = imageData(index: i, type: ext == "png" ? UTType.png : UTType.jpeg) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try data.write(to: url)
            } else {
                try Data("synthetic lab file \(i)\n".utf8).write(to: url)
            }
            out.append(url)
        }
        return out
    }

    /// A small coloured test image (PNG or JPEG bytes).
    nonisolated static func imageData(index: Int, type: UTType = .png) -> Data? {
        let w = 120 + (index % 3) * 60, h = 120 + (index % 2) * 80
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let hue = CGFloat(index % 6) / 6
        ctx.setFillColor(CGColor(red: 0.3 + hue * 0.6, green: 0.8 - hue * 0.5, blue: 0.5 + hue * 0.3, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.7))
        ctx.fillEllipse(in: CGRect(x: w / 4, y: h / 4, width: w / 2, height: h / 2))
        guard let img = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: Embedded thread stand-in

    final class ThreadStub: NSViewController {
        let conversation: Conversation
        init(_ c: Conversation) {
            conversation = c
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }

        private final class Flipped: NSView { override var isFlipped: Bool { true } }

        override func loadView() {
            let v = Flipped()
            v.wantsLayer = true
            let label = NSTextField(labelWithString: "Thread: \(conversation.displayName)")
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.textColor = .secondaryLabelColor
            label.frame = NSRect(x: 20, y: 20, width: 500, height: 18)
            label.autoresizingMask = [.width]
            v.addSubview(label)
            let bubble = NSTextField(labelWithString: "Existing messages would show here")
            bubble.textColor = .tertiaryLabelColor
            bubble.frame = NSRect(x: 20, y: 44, width: 500, height: 18)
            v.addSubview(bubble)
            view = v
        }
    }

    // MARK: Helpers

    /// Hosts a composer at the bottom of the window, sized by `preferredHeight`.
    static func host(_ composer: ComposerViewController, in window: NSWindow) {
        guard let content = window.contentView else { return }
        let v = composer.view
        v.autoresizingMask = [.width, .maxYMargin]
        let place: (CGFloat) -> Void = { [weak v, weak content] h in
            guard let v, let content else { return }
            v.frame = NSRect(x: 0, y: 0, width: content.bounds.width, height: h)
        }
        composer.onPreferredHeightChange = place
        content.addSubview(v)
        place(composer.preferredHeight)
    }

    static func window(_ lab: LabContext, size: NSSize, dark: Bool, title: String) -> OffscreenWindow {
        let w = lab.makeWindow(size: size, title: title)
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        return w
    }

    static func key(_ code: UInt16, _ chars: String, mods: NSEvent.ModifierFlags = [], in window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
    }

    static func press(_ code: UInt16, _ chars: String, mods: NSEvent.ModifierFlags = [], on view: NSResponder?, in window: NSWindow) {
        guard let view, let e = key(code, chars, mods: mods, in: window) else { return }
        view.keyDown(with: e)
    }

    static func views(_ id: String, in root: NSView) -> [NSView] {
        var out: [NSView] = []
        func walk(_ v: NSView) {
            if v.identifier?.rawValue == id { out.append(v) }
            for s in v.subviews { walk(s) }
        }
        walk(root)
        return out
    }

    static func button(_ id: String, in root: NSView) -> NSControl? {
        views(id, in: root).compactMap { $0 as? NSControl }.first
    }

    /// Polls until `cond` holds (or the timeout passes); the run loop keeps turning.
    static func waitUntil(_ lab: LabContext, timeout: Double = 3, _ cond: () -> Bool) async -> Bool {
        let start = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - start < timeout {
            if cond() { return true }
            await lab.pump(0.02)
        }
        return cond()
    }

    /// Types into a text field through its field editor, one character per run-loop turn.
    static func type(_ s: String, into field: NSTextField, window: NSWindow, lab: LabContext, pause: Double = 0.03) async {
        if field.currentEditor() == nil { window.makeFirstResponder(field) }
        guard let ed = field.currentEditor() as? NSTextView else {
            lab.expect(false, "no field editor for \(field.identifier?.rawValue ?? "field")")
            return
        }
        for ch in s {
            ed.insertText(String(ch), replacementRange: ed.selectedRange())
            await lab.pump(pause)
        }
    }

    static func command(_ sel: Selector, in field: NSTextField) {
        (field.currentEditor() as? NSTextView)?.doCommand(by: sel)
    }

    /// Wraps popover content the way NSPopover shows it (material, rounded) for snapshots.
    static func popoverFrame(_ content: NSView, size: NSSize, in window: NSWindow) {
        guard let root = window.contentView else { return }
        let fx = NSVisualEffectView(frame: NSRect(x: 30, y: 30, width: size.width, height: size.height))
        fx.material = .popover
        fx.blendingMode = .withinWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 10
        fx.layer?.masksToBounds = true
        content.frame = fx.bounds
        content.autoresizingMask = [.width, .height]
        fx.addSubview(content)
        root.addSubview(fx)
    }
}
