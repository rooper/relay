import AppKit
import ImageIO
import RelayCore
import UniformTypeIdentifiers

/// Colours, fonts and symbols for the composer and its popovers (v1 Palette values).
@MainActor
enum ComposeStyle {
    /// RCS outgoing (v1 Palette.blue).
    static let blue = NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 1)
    /// SMS/MMS outgoing (v1 Palette.green).
    static let green = NSColor(srgbRed: 0.20, green: 0.78, blue: 0.35, alpha: 1)
    static let fallbackAvatar = NSColor(srgbRed: 0.55, green: 0.58, blue: 0.63, alpha: 1)
    /// Neutral chip fill (v1 `Color.secondary.opacity(0.12)`), explicit per appearance.
    static let chipFill = NSColor(name: "ComposeChipFill") { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.075)
    }
    /// The send button's circle while there's nothing to send.
    static let sendDisabled = NSColor(name: "ComposeSendDisabled") { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.28) : NSColor(white: 0, alpha: 0.18)
    }
    /// Hover/pressed version of `chipFill`.
    static let chipFillStrong = NSColor(name: "ComposeChipFillStrong") { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.2) : NSColor(white: 0, alpha: 0.13)
    }

    private static var symbols: [String: NSImage] = [:]

    /// An SF Symbol at a point size (cached; NSImage is immutable here).
    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let key = "\(name)|\(size)|\(weight.rawValue)"
        if let img = symbols[key] { return img }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight))
        symbols[key] = img
        return img
    }

    /// "#rrggbb" / "rrggbb"; nil when unparseable.
    static func color(hex: String) -> NSColor? {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                       blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }

    static func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        l.maximumNumberOfLines = 1
        l.cell?.truncatesLastVisibleLine = true
        return l
    }

    /// Runs `body` with the view's appearance as the drawing appearance, so
    /// dynamic colours resolve to the right `cgColor` (light/dark).
    static func resolving(_ view: NSView, _ body: () -> Void) {
        view.effectiveAppearance.performAsCurrentDrawingAppearance(body)
    }
}

/// A small SF Symbol button: an NSImageView that acts like a button (target/
/// action, press feedback, accessibility). About 3× cheaper to create and draw
/// than a borderless NSButton, which matters for per-row/per-chip buttons.
@MainActor
final class ComposeIconButton: NSImageView {
    /// Tint when enabled (`disabledTint` when not).
    var tint: NSColor = .secondaryLabelColor { didSet { applyTint() } }
    var disabledTint: NSColor = .tertiaryLabelColor { didSet { applyTint() } }
    /// Two-layer symbols (e.g. arrow.up.circle.fill): this colour for the glyph,
    /// the tint for the circle. nil: one-colour tint.
    var glyphColor: NSColor? { didSet { applyTint() } }
    private let symbolImage: NSImage?
    private let sizeConfig: NSImage.SymbolConfiguration
    private let symbolName: String
    private var tracking = false
    private var enabledState = true

    init(symbol: String, size: CGFloat, weight: NSFont.Weight = .regular, target: AnyObject? = nil, action: Selector? = nil) {
        symbolImage = ComposeStyle.symbol(symbol, size: size, weight: weight)
        sizeConfig = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        symbolName = symbol
        super.init(frame: .zero)
        image = symbolImage
        imageScaling = .scaleNone
        imageAlignment = .alignCenter
        isEditable = false
        animates = false
        self.target = target
        self.action = action
        applyTint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Kept here rather than in NSImageView, whose own disabled look would
    /// dim the already-dimmed tint to nearly nothing.
    override var isEnabled: Bool {
        get { enabledState }
        set {
            enabledState = newValue
            applyTint()
        }
    }

    override func isAccessibilityEnabled() -> Bool { enabledState }

    private func applyTint() {
        let color = enabledState ? tint : disabledTint
        if let glyphColor {
            let config = sizeConfig.applying(NSImage.SymbolConfiguration(paletteColors: [glyphColor, color]))
            image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(config)
            contentTintColor = nil
        } else {
            image = symbolImage
            contentTintColor = color
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard enabledState else { return }
        tracking = true
        alphaValue = 0.55
    }

    override func mouseDragged(with event: NSEvent) {
        guard tracking else { return }
        alphaValue = bounds.contains(convert(event.locationInWindow, from: nil)) ? 0.55 : 1
    }

    override func mouseUp(with event: NSEvent) {
        guard tracking else { return }
        tracking = false
        alphaValue = 1
        if bounds.contains(convert(event.locationInWindow, from: nil)) { performClick(nil) }
    }

    override func performClick(_ sender: Any?) {
        guard enabledState, let action else { return }
        NSApp.sendAction(action, to: target, from: self)
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityPerformPress() -> Bool {
        performClick(nil)
        return true
    }
}

/// A view whose layer fill and border follow light/dark appearance.
@MainActor
class ComposeFilledView: NSView {
    var fill: NSColor? { didSet { needsDisplay = true } }
    var border: NSColor? { didSet { needsDisplay = true } }
    var borderWidth: CGFloat = 1 { didSet { needsDisplay = true } }
    var cornerRadius: CGFloat = 0 { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        ComposeStyle.resolving(self) {
            layer.backgroundColor = fill?.cgColor
            layer.borderColor = border?.cgColor
        }
        layer.borderWidth = border == nil ? 0 : borderWidth
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
    }
}

/// A flipped container whose `layout()` calls back into its owner (frame layout).
@MainActor
final class ComposeLayoutView: NSView {
    var onLayout: (() -> Void)?
    var intrinsicHeight: CGFloat? { didSet { if oldValue != intrinsicHeight { invalidateIntrinsicContentSize() } } }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: intrinsicHeight ?? NSView.noIntrinsicMetric)
    }

    override func layout() {
        super.layout()
        onLayout?()
    }
}

/// A round avatar from MediaProviding: the cached image right away, otherwise
/// the colour until the async image arrives (token-checked, reuse-safe).
@MainActor
final class ComposeAvatarView: NSView {
    private let media: MediaProviding
    let diameter: CGFloat
    private(set) var key: AvatarKey?
    private var token = 0

    init(media: MediaProviding, diameter: CGFloat) {
        self.media = media
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        layer?.cornerRadius = diameter / 2
        layer?.masksToBounds = true
        layer?.contentsGravity = .resizeAspectFill
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var intrinsicContentSize: NSSize { NSSize(width: diameter, height: diameter) }

    func set(_ key: AvatarKey) {
        guard key != self.key else { return }
        self.key = key
        token &+= 1
        let t = token
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let d = diameter
        if let img = media.cachedAvatar(key, diameter: d, scale: scale) {
            layer?.contents = img
            return
        }
        layer?.contents = nil
        ComposeStyle.resolving(self) {
            layer?.backgroundColor = (ComposeStyle.color(hex: key.colorHex) ?? ComposeStyle.fallbackAvatar).cgColor
        }
        let media = self.media
        Task { [weak self] in
            let img = await media.avatar(key, diameter: d, scale: scale)
            guard let self, self.token == t else { return }
            self.layer?.contents = img
        }
    }
}

/// Files waiting to be sent, per conversation, kept in memory across composer
/// instances (v1 ComposerStaging): switching away and back keeps them.
@MainActor
public final class ComposeStagingStore {
    public static let shared = ComposeStagingStore()
    private var files: [String: [URL]] = [:]
    /// Attachments wait somewhere (they live only in memory).
    public var hasFiles: Bool { !files.isEmpty }

    func files(for conversationId: String) -> [URL] { files[conversationId] ?? [] }

    func set(_ urls: [URL], for conversationId: String) {
        files[conversationId] = urls.isEmpty ? nil : urls
    }
}

/// Thumbnails and icons for staged files. Image decoding runs off main.
@MainActor
enum ComposeFileImages {
    private static var icons: [String: NSImage] = [:]

    static func isImage(_ url: URL) -> Bool {
        guard let t = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
        return t.conforms(to: .image)
    }

    /// The Finder icon for the file's type (cached per type; no file access).
    static func icon(for url: URL) -> NSImage {
        let type = UTType(filenameExtension: url.pathExtension.lowercased()) ?? .data
        if let cached = icons[type.identifier] { return cached }
        let img = NSWorkspace.shared.icon(for: type)
        icons[type.identifier] = img
        return img
    }

    /// A small thumbnail of an image file, decoded off the main thread.
    static func thumbnail(for url: URL, maxPixel: Int) async -> CGImage? {
        await Task.detached(priority: .utility) {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        }.value
    }
}
