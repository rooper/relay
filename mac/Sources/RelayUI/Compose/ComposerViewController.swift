import AppKit
import ImageIO
import RelayCore
import UniformTypeIdentifiers

/// The message composer (v1 ComposerView, in AppKit).
///
/// - Text: an NSTextView on TextKit 1 (`ComposeTextView`). Return sends,
///   ⇧Return/⌥Return insert a newline, nothing sends while an IME composes.
/// - Height: 1 to 8 lines, then it scrolls. The height is computed from the
///   layout manager on the main-loop turn after a text or width change, never
///   inside a layout pass; layout only places views with the cached height.
///   Embedders read `preferredHeight` / `onPreferredHeightChange`, or pin the
///   view with Auto Layout (its `intrinsicContentSize` carries the height).
/// - Files: attach button (NSOpenPanel), paste, drop on the text, `stage(_:)`.
///   Return sends them with the text as the first file's caption.
@MainActor
public final class ComposerViewController: NSViewController, NSTextViewDelegate {
    public enum Mode {
        /// A writable conversation. Drafts, typing pings and replies apply.
        case conversation(Conversation)
        /// New Message: `onSend(text, files)` returns true when it worked
        /// (then the composer clears); false keeps the text and files.
        case newMessage(onSend: @MainActor (String, [URL]) async -> Bool)
    }

    // Layout (v1 metrics).
    static let padH: CGFloat = 12
    static let padV: CGFloat = 10
    static let rowGap: CGFloat = 6
    static let attachWidth: CGFloat = 26
    static let fieldPadV: CGFloat = 4
    static let fieldLeading: CGFloat = 8
    static let fieldTrailing: CGFloat = 32
    static let maxLines: CGFloat = 8
    static let font = NSFont.systemFont(ofSize: 14)

    private let mode: Mode
    private var conversation: Conversation?
    private let actions: RelayActions
    private let drafts: DraftsProviding?

    // TextKit 1 stack, owned here. Never ask a view for its layoutManager.
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let textContainer = NSTextContainer(size: NSSize(width: 200, height: CGFloat.greatestFiniteMagnitude))
    private let composeTextView: ComposeTextView
    private let textUndo = UndoManager()

    private let root = ComposeLayoutView()
    private let scroll = NSScrollView()
    private let textHost = NSView()
    private let field = ComposeFilledView()
    private let replyRow: ComposeReplyRow
    private let noticeRow = ComposeNoticeRow()
    private let strip = ComposeStagedStrip()
    private let attachButton: ComposeIconButton
    private let sendButton: ComposeIconButton

    private var lineHeight: CGFloat = 17
    private var textHeight: CGFloat = 23
    private var lastTextWidth: CGFloat = -1
    private var recalcScheduled = false
    private var pendingFocus = false
    private var reportedHeight: CGFloat = 0

    /// The text view (TextKit 1). Exposed for the app's focus handling and the lab.
    public var textView: NSTextView { composeTextView }
    /// Current text.
    public var text: String { composeTextView.string }
    /// Files waiting to be sent, in order.
    public private(set) var stagedFiles: [URL] = []
    /// The message being replied to (conversation mode only).
    public private(set) var replyMessage: Message?
    private var replyConversation: Conversation?
    /// True while a text send is in flight (Send is disabled; the field stays editable).
    public private(set) var isSending = false
    /// A visible composer error (a pasted image that couldn't be saved); nil when none.
    public private(set) var notice: String?
    /// Total height the composer wants at its current width.
    public private(set) var preferredHeight: CGFloat = 0
    /// Called (outside layout) whenever `preferredHeight` changes.
    public var onPreferredHeightChange: ((CGFloat) -> Void)?
    /// Conversation mode focuses the text on appear (v1); New Message doesn't.
    public var focusesOnAppear: Bool
    /// Where pasted image data is written before it's staged.
    public var pasteDirectory: URL
    /// Replaces the attach button's NSOpenPanel (tests, or a custom picker).
    public var filePicker: (@MainActor (_ completion: @escaping @MainActor ([URL]) -> Void) -> Void)?
    /// Esc when there's no reply to clear (New Message: cancel it).
    var escapeHandler: (() -> Void)?

    /// `drafts`: where conversation mode restores and saves unsent text (nil: not kept).
    public init(mode: Mode, actions: RelayActions, drafts: DraftsProviding?) {
        self.mode = mode
        self.actions = actions
        self.drafts = drafts
        storage.addLayoutManager(layoutManager)
        // Contiguous layout for ordinary drafts: TextKit 1's non-contiguous mode
        // logs AppKit's guarded "!!! _NSLayoutTreeSetOutsideDrawsUponLineFragment
        // AtGlyphIndex invalid glyph index" on mixed-script text (Arabic +
        // combining marks) from ~230 chars, depending on where lines wrap;
        // contiguous never did in any measurement. Long drafts go non-contiguous
        // (see `updateLayoutMode`): contiguous re-typesets the whole draft on a
        // width change, 50–100 ms at 2,000 mixed-script chars.
        layoutManager.allowsNonContiguousLayout = false
        textContainer.widthTracksTextView = true
        textContainer.heightTracksTextView = false
        layoutManager.addTextContainer(textContainer)
        composeTextView = ComposeTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 23), textContainer: textContainer)
        replyRow = ComposeReplyRow(target: nil, cancelAction: #selector(ComposerViewController.cancelReplyClicked))
        attachButton = ComposeIconButton(symbol: "plus.circle.fill", size: 22)
        sendButton = ComposeIconButton(symbol: "arrow.up.circle.fill", size: 22)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        pasteDirectory = caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "RelayLab", isDirectory: true)
            .appendingPathComponent("Pasted", isDirectory: true)
        switch mode {
        case .conversation(let c):
            conversation = c
            focusesOnAppear = true
        case .newMessage:
            conversation = nil
            focusesOnAppear = false
        }
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private var conversationId: String? {
        if case .conversation = mode { return conversation?.id }
        return nil
    }

    private var isRCS: Bool { conversation?.isRCS ?? false }

    // MARK: View

    public override func loadView() {
        root.onLayout = { [weak self] in self?.layoutContent() }
        root.wantsLayer = true
        view = root

        let tv = composeTextView
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.font = Self.font
        tv.textColor = .labelColor
        tv.typingAttributes = [.font: Self.font, .foregroundColor: NSColor.labelColor]
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 0, height: 3)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isContinuousSpellCheckingEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextCompletionEnabled = false
        tv.delegate = self
        tv.onSubmit = { [weak self] in self?.submit() }
        tv.onFiles = { [weak self] urls in self?.stage(urls) }
        tv.onEscape = { [weak self] in self?.handleEscape() ?? false }
        tv.onPaste = { [weak self] pb in
            guard let self else { return false }
            self.paste(from: pb)
            return true
        }
        tv.identifier = NSUserInterfaceItemIdentifier("compose.text")
        tv.setAccessibilityLabel("Message")
        lineHeight = ceil(layoutManager.defaultLineHeight(for: Self.font))
        textHeight = lineHeight + tv.textContainerInset.height * 2

        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.documentView = tv

        field.fill = .textBackgroundColor
        field.border = .separatorColor
        field.cornerRadius = 17
        // A plain layer-backed host between the rounded field and the scroll
        // view. Directly inside the field, every redraw re-decoded each colour
        // emoji's bitmap on CoreAnimation's queue while main waited at commit.
        textHost.wantsLayer = true
        textHost.addSubview(scroll)
        field.addSubview(textHost)

        sendButton.glyphColor = .white
        sendButton.disabledTint = ComposeStyle.sendDisabled
        sendButton.target = self
        sendButton.action = #selector(sendClicked)
        sendButton.identifier = NSUserInterfaceItemIdentifier("compose.send")
        sendButton.toolTip = "Send (Return)"
        sendButton.setAccessibilityLabel("Send")
        field.addSubview(sendButton)

        attachButton.target = self
        attachButton.action = #selector(attachClicked)
        attachButton.identifier = NSUserInterfaceItemIdentifier("compose.attach")
        attachButton.toolTip = "Attach files"
        attachButton.setAccessibilityLabel("Attach files")

        replyRow.cancel.target = self
        replyRow.isHidden = true
        noticeRow.isHidden = true
        strip.isHidden = true
        strip.onRemove = { [weak self] url in self?.removeStaged(url) }

        for v in [replyRow, noticeRow, strip, attachButton, field] as [NSView] { root.addSubview(v) }

        // Restore the draft and any files staged while this conversation was away.
        if let cid = conversationId {
            if let d = drafts?.draft(for: cid), !d.isEmpty { tv.string = d }
            stagedFiles = ComposeStagingStore.shared.files(for: cid)
        }
        wasEmpty = storage.length == 0
        applyConversationLook()
        strip.setFiles(stagedFiles)
        strip.isHidden = stagedFiles.isEmpty
        updateControls()
        updatePreferredHeight()
        scheduleRecalc()
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        if pendingFocus || focusesOnAppear {
            pendingFocus = false
            focus()
        }
    }

    private func layoutContent() {
        let w = root.bounds.width
        guard w > 0 else { return }
        var y = Self.padV
        let inner = max(0, w - Self.padH * 2)
        if !replyRow.isHidden {
            replyRow.frame = NSRect(x: Self.padH + 6, y: y, width: max(0, inner - 12), height: ComposeReplyRow.height)
            y += ComposeReplyRow.height + Self.rowGap
        }
        if !noticeRow.isHidden {
            noticeRow.frame = NSRect(x: Self.padH + 6, y: y, width: max(0, inner - 12), height: ComposeNoticeRow.height)
            y += ComposeNoticeRow.height + Self.rowGap
        }
        if !strip.isHidden {
            strip.frame = NSRect(x: Self.padH, y: y, width: inner, height: ComposeStagedStrip.height)
            y += ComposeStagedStrip.height + Self.rowGap
        }
        let fieldH = textHeight + Self.fieldPadV * 2
        attachButton.frame = NSRect(x: Self.padH, y: y + fieldH - Self.attachWidth - 2, width: Self.attachWidth, height: Self.attachWidth)
        let fx = Self.padH + Self.attachWidth + 8
        let fw = max(60, w - fx - Self.padH)
        field.frame = NSRect(x: fx, y: y, width: fw, height: fieldH)
        // `field` isn't flipped: y grows upwards inside it.
        let textW = max(20, fw - Self.fieldLeading - Self.fieldTrailing)
        textHost.frame = NSRect(x: Self.fieldLeading, y: Self.fieldPadV, width: textW, height: textHeight)
        scroll.frame = textHost.bounds
        sendButton.frame = NSRect(x: fw - 4 - 26, y: 2, width: 26, height: 26)
        // A new width rewraps the text: measure on the next turn, not in this pass.
        if abs(textW - lastTextWidth) > 0.5 {
            lastTextWidth = textW
            scheduleRecalc()
        }
    }

    private func applyConversationLook() {
        composeTextView.placeholder = isRCS ? "RCS Message" : "Text Message"
        composeTextView.setAccessibilityPlaceholderValue(composeTextView.placeholder)
    }

    private var canSend: Bool {
        guard !isSending else { return false }
        if !stagedFiles.isEmpty { return true }
        // Any non-whitespace character, without copying the whole text.
        return storage.string.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    private var controlsState: (canSend: Bool, sending: Bool, rcs: Bool)?

    /// Applies send/attach/editable state; a no-op when nothing changed (runs per keystroke).
    private func updateControls() {
        let state = (canSend: canSend, sending: isSending, rcs: isRCS)
        if let c = controlsState, c == state { return }
        controlsState = state
        sendButton.tint = state.rcs ? ComposeStyle.blue : ComposeStyle.green
        // v1: while a send is in flight only Send is disabled; the field is
        // already cleared and stays editable for the next message.
        sendButton.isEnabled = state.canSend
    }

    // MARK: Height (outside layout passes)

    private func scheduleRecalc() {
        guard !recalcScheduled else { return }
        recalcScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.recalcScheduled = false
            self.recalcHeight()
        }
    }

    /// Height from the layout manager, laying out at most ~9 lines: text that
    /// reaches past the cap is capped without typesetting the rest.
    private func recalcHeight() {
        updateLayoutMode(forLength: storage.length)   // a shrunk draft goes contiguous again
        guard isViewLoaded, lastTextWidth > 0 else { return }
        let inset = composeTextView.textContainerInset.height * 2
        let maxText = lineHeight * Self.maxLines
        let used: CGFloat
        if composeTextView.frame.height - inset > maxText + lineHeight * 3 {
            // The view's own (estimated) height is well past 8 lines: capped,
            // without re-typesetting the top of a long message after a rewrap.
            used = maxText
        } else {
            let probe = NSRect(x: 0, y: 0, width: max(1, textContainer.size.width), height: maxText + lineHeight)
            layoutManager.ensureLayout(forBoundingRect: probe, in: textContainer)
            let glyphs = layoutManager.glyphRange(forBoundingRect: probe, in: textContainer)
            let chars = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            if NSMaxRange(chars) < storage.length {
                used = maxText   // more text below the probe: capped
            } else {
                used = layoutManager.usedRect(for: textContainer).height
            }
        }
        let content = max(lineHeight, used) + inset
        let maxH = maxText + inset
        let h = min(content, maxH).rounded(.up)
        if abs(h - textHeight) > 0.5 {
            textHeight = h
            composeTextView.minSize = NSSize(width: 0, height: h)
            updatePreferredHeight()
            root.needsLayout = true
        }
        // A rewrap or new height can leave the caret's line outside the visible lines.
        if composeTextView.window?.firstResponder === composeTextView {
            composeTextView.scrollRangeToVisible(composeTextView.selectedRange())
        }
    }

    private func updatePreferredHeight() {
        var h = Self.padV * 2 + textHeight + Self.fieldPadV * 2
        if replyMessage != nil { h += ComposeReplyRow.height + Self.rowGap }
        if notice != nil { h += ComposeNoticeRow.height + Self.rowGap }
        if !stagedFiles.isEmpty { h += ComposeStagedStrip.height + Self.rowGap }
        h = ceil(h)
        preferredHeight = h
        root.intrinsicHeight = h
        guard abs(h - reportedHeight) > 0.5 else { return }
        reportedHeight = h
        root.needsLayout = true
        onPreferredHeightChange?(h)
    }

    // MARK: Text changes

    public func textDidChange(_ notification: Notification) {
        textChanged()
        if let cid = conversationId, !composeTextView.string.isEmpty {
            actions.typingPing(conversationId: cid)
        }
    }

    public func undoManager(for view: NSTextView) -> UndoManager? { textUndo }

    /// Before an edit lands (outside any layout pass): a draft about to become
    /// long goes non-contiguous first, so the edit itself isn't laid out whole.
    public func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        let after = storage.length - range.length + ((replacementString as NSString?)?.length ?? 0)
        updateLayoutMode(forLength: after)
        return true
    }

    /// UTF-16 length past which the composer lays out non-contiguously, and the
    /// length it must drop below to go back (hysteresis: no flapping at the edge).
    public static let nonContiguousAbove = 1_500
    public static let contiguousBelow = 1_000

    /// Only ever called outside layout passes (before an edit, or from the
    /// async height pass after one).
    private func updateLayoutMode(forLength n: Int) {
        let nc = layoutManager.allowsNonContiguousLayout
        if !nc && n > Self.nonContiguousAbove {
            layoutManager.allowsNonContiguousLayout = true
        } else if nc && n < Self.contiguousBelow {
            layoutManager.allowsNonContiguousLayout = false
        }
    }

    /// Whether the composer currently lays out non-contiguously (tests, lab).
    public var usesNonContiguousLayout: Bool { layoutManager.allowsNonContiguousLayout }

    private var wasEmpty = true

    /// Every change, typed or programmatic: draft, controls, height.
    private func textChanged() {
        if let cid = conversationId { drafts?.setDraft(composeTextView.string, for: cid) }
        if notice != nil { setNotice(nil) }
        updateControls()
        scheduleRecalc()
        // The placeholder only appears/disappears at empty ↔ non-empty.
        let empty = storage.length == 0
        if empty != wasEmpty {
            wasEmpty = empty
            composeTextView.needsDisplay = true
        }
    }

    private func setText(_ s: String) {
        guard composeTextView.string != s else { return }
        updateLayoutMode(forLength: (s as NSString).length)
        composeTextView.string = s
        // Undo entries refer to the old text's ranges.
        textUndo.removeAllActions()
        textChanged()
    }

    // MARK: Public API

    /// Moves keyboard focus into the text (once the view is in a window).
    public func focus() {
        guard let w = view.window else {
            pendingFocus = true
            return
        }
        if w.firstResponder !== composeTextView { w.makeFirstResponder(composeTextView) }
    }

    /// Adds files (drops, the thread's drop target, paste). Duplicates are skipped.
    public func stage(_ urls: [URL]) {
        var new: [URL] = []
        for u in urls {
            let abs = u.isFileURL ? u.absoluteURL.standardizedFileURL : u
            if !stagedFiles.contains(abs) && !new.contains(abs) { new.append(abs) }
        }
        guard !new.isEmpty else { return }
        setStaged(stagedFiles + new)
        focus()
    }

    /// Shows (or with nil, clears) the reply preview. Conversation mode only;
    /// a message from another conversation is ignored, as in v1.
    public func setReply(_ message: Message?, in conversation: Conversation?) {
        guard let msg = message, case .conversation = mode, msg.conversationId == conversationId else {
            applyReply(nil, nil)
            return
        }
        applyReply(msg, conversation ?? self.conversation)
        focus()
    }

    /// New conversation data (name, protocol) without touching the text.
    public func update(conversation c: Conversation) {
        guard case .conversation = mode, c.id == conversationId else { return }
        conversation = c
        guard isViewLoaded else { return }
        applyConversationLook()
        controlsState = nil
        updateControls()
    }

    /// Handles a paste from `pb`: file URLs are staged, image data becomes a
    /// file in `pasteDirectory` (written off main) and is staged, anything
    /// else is pasted as plain text.
    public func paste(from pb: NSPasteboard) {
        let urls = ComposeTextView.fileURLs(from: pb)
        if !urls.isEmpty { stage(urls); return }
        if pb.string(forType: .string) == nil, let image = Self.imageData(pb) {
            savePasted(image.data, ext: image.ext)
            return
        }
        if pb == NSPasteboard.general {
            composeTextView.pasteAsPlainText(nil)
        } else if let s = pb.string(forType: .string) {
            composeTextView.insertText(s, replacementRange: composeTextView.selectedRange())
        }
    }

    // MARK: Reply

    private func applyReply(_ m: Message?, _ c: Conversation?) {
        replyMessage = m
        replyConversation = c
        guard isViewLoaded else { return }
        if let m { replyRow.set(m, in: c) }
        replyRow.isHidden = m == nil
        updatePreferredHeight()
        root.needsLayout = true
    }

    @objc private func cancelReplyClicked() {
        applyReply(nil, nil)
        focus()
    }

    private func handleEscape() -> Bool {
        if replyMessage != nil {
            applyReply(nil, nil)
            return true
        }
        if let escapeHandler {
            escapeHandler()
            return true
        }
        return false
    }

    // MARK: Files

    private func setStaged(_ urls: [URL]) {
        stagedFiles = urls
        if let cid = conversationId { ComposeStagingStore.shared.set(urls, for: cid) }
        guard isViewLoaded else { return }
        strip.setFiles(urls)
        strip.isHidden = urls.isEmpty
        updateControls()
        updatePreferredHeight()
        root.needsLayout = true
    }

    private func removeStaged(_ url: URL) {
        setStaged(stagedFiles.filter { $0 != url })
    }

    @objc private func attachClicked() {
        if let filePicker {
            filePicker { [weak self] urls in self?.stage(urls) }
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        let done: (NSApplication.ModalResponse) -> Void = { [weak self, weak panel] r in
            guard r == .OK, let urls = panel?.urls else { return }
            self?.stage(urls)
        }
        if let w = view.window {
            panel.beginSheetModal(for: w, completionHandler: done)
        } else {
            panel.begin(completionHandler: done)
        }
    }

    private static func imageData(_ pb: NSPasteboard) -> (data: Data, ext: String)? {
        if let d = pb.data(forType: .png) { return (d, "png") }
        if let d = pb.data(forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier)) { return (d, "jpg") }
        if let d = pb.data(forType: NSPasteboard.PasteboardType(UTType.heic.identifier)) { return (d, "heic") }
        if let d = pb.data(forType: .tiff) { return (d, "tiff") }
        return nil
    }

    private func savePasted(_ data: Data, ext: String) {
        let dir = pasteDirectory
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<URL, Error> in
                Result { try Self.writePasted(data, ext: ext, to: dir) }
            }.value
            guard let self else { return }
            switch result {
            case .success(let url): self.stage([url])
            case .failure(let e): self.setNotice("Couldn't attach the pasted image: \(e.localizedDescription)")
            }
        }
    }

    /// Writes pasted image data as "Pasted Image <time>.png" (TIFF is converted to PNG).
    nonisolated static func writePasted(_ data: Data, ext: String, to dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var bytes = data
        var outExt = ext
        if ext == "tiff" {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            CGImageDestinationAddImage(dest, img, nil)
            guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
            bytes = out as Data
            outExt = "png"
        }
        let stamp = Int(Date().timeIntervalSince1970)
        var url = dir.appendingPathComponent("Pasted Image \(stamp).\(outExt)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("Pasted Image \(stamp) \(n).\(outExt)")
            n += 1
        }
        try bytes.write(to: url, options: .atomic)
        return url
    }

    private func setNotice(_ s: String?) {
        notice = s
        guard isViewLoaded else { return }
        noticeRow.label.stringValue = s ?? ""
        noticeRow.isHidden = s == nil
        updatePreferredHeight()
        root.needsLayout = true
    }

    // MARK: Sending

    @objc private func sendClicked() { submit() }

    private func setSending(_ on: Bool) {
        isSending = on
        updateControls()
    }

    private func submit() {
        guard canSend else { return }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = stagedFiles
        switch mode {
        case .conversation:
            guard let cid = conversationId else { return }
            if !files.isEmpty {
                // v1: fire and forget; the caption rides on the first file.
                actions.sendFiles(files, conversationId: cid, caption: body.isEmpty ? nil : body)
                setStaged([])
                setText("")
                return
            }
            // v1: clear at once so the next message can be typed; put the text
            // back only if the hub refused it and nothing new was typed.
            setSending(true)
            let saved = text
            let reply = (replyMessage, replyConversation)
            let replyId = reply.0?.id
            let actions = self.actions
            let drafts = self.drafts
            setText("")
            if reply.0 != nil { applyReply(nil, nil) }
            Task { [weak self] in
                let ok = await actions.send(text: body, conversationId: cid, replyToId: replyId)
                self?.setSending(false)
                guard let self, self.conversationId == cid else {
                    // The composer went away or moved to another conversation mid-send:
                    // keep a refused message as that conversation's draft.
                    if !ok, (drafts?.draft(for: cid) ?? "").isEmpty { drafts?.setDraft(saved, for: cid) }
                    return
                }
                if !ok && self.text.isEmpty {
                    self.setText(saved)   // the app shows the error
                    if self.replyMessage == nil, reply.0 != nil { self.applyReply(reply.0, reply.1) }
                }
            }
        case .newMessage(let onSend):
            setSending(true)
            let saved = text
            setText("")
            setStaged([])
            Task { [weak self] in
                let ok = await onSend(body, files)
                guard let self else { return }
                self.setSending(false)
                if !ok {
                    if self.text.isEmpty { self.setText(saved) }
                    if self.stagedFiles.isEmpty { self.setStaged(files) }
                }
            }
        }
    }
}
