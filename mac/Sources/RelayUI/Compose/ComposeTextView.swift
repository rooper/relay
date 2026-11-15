import AppKit

/// The composer's text view. It's TextKit 1 from birth: the composer builds
/// its own NSTextStorage → NSLayoutManager → NSTextContainer and passes the
/// container to `init(frame:textContainer:)`, so AppKit never has to switch a
/// TextKit 2 view over to TextKit 1 (v1 crashed doing that mid-layout during
/// a sync flood: NSLayoutManager getLineStart out of range).
///
/// Return sends, ⇧Return / ⌥Return insert a newline, nothing sends while an
/// input method is composing (`hasMarkedText`). Esc goes to `onEscape`.
@MainActor
final class ComposeTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onFiles: (([URL]) -> Void)?
    /// True when handled (e.g. cleared the reply).
    var onEscape: (() -> Bool)?
    /// Paste from the general pasteboard; true when handled.
    var onPaste: ((NSPasteboard) -> Bool)?
    var placeholder = "" { didSet { if placeholder != oldValue { needsDisplay = true } } }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    static func isReturn(_ event: NSEvent) -> Bool { event.keyCode == 36 || event.keyCode == 76 }

    override func keyDown(with event: NSEvent) {
        if Self.isReturn(event) && !hasMarkedText() {
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods.contains(.shift) || mods.contains(.option) {
                insertNewlineIgnoringFieldEditor(nil)
                return
            }
            onSubmit?()
            return
        }
        if event.keyCode == 53 && !hasMarkedText() {
            cancelOperation(nil)
            return
        }
        super.keyDown(with: event)
    }

    /// Esc. NSTextView's default would open the completion popup.
    override func cancelOperation(_ sender: Any?) {
        if onEscape?() == true { return }
        nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender)
    }

    /// ⌥Esc / F5 would open the completion popup too; keep it off.
    override func complete(_ sender: Any?) {}

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), !placeholder.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.placeholderTextColor,
            .font: font ?? NSFont.systemFont(ofSize: 14),
        ]
        let x = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 5)
        (placeholder as NSString).draw(at: NSPoint(x: x, y: textContainerInset.height), withAttributes: attrs)
    }

    static func fileURLs(from pb: NSPasteboard) -> [URL] {
        (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if !Self.fileURLs(from: sender.draggingPasteboard).isEmpty { return .copy }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if !Self.fileURLs(from: sender.draggingPasteboard).isEmpty { return .copy }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = Self.fileURLs(from: sender.draggingPasteboard)
        if !urls.isEmpty { onFiles?(urls); return true }
        return super.performDragOperation(sender)
    }

    override func paste(_ sender: Any?) {
        if onPaste?(NSPasteboard.general) == true { return }
        pasteAsPlainText(sender)
    }
}
