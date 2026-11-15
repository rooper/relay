import AppKit
import ImageIO
import RelayCore

/// Draws avatars and decodes images into CGImages. Thread-safe: everything
/// here runs on background threads (CoreGraphics/CoreText/ImageIO); the one
/// AppKit use, rasterizing the SF Symbol glyphs, is serialized and cached.
public enum CommonAvatarRenderer {
    /// v1 Palette.fallbackAvatar, for a missing or unparseable colour.
    public static let fallbackRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.55, 0.58, 0.63)

    /// "#rrggbb" or "rrggbb" as 0…1 components; nil when unparseable (v1 Color(hex:)).
    public static func rgb(hex: String) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return (CGFloat((v >> 16) & 0xff) / 255, CGFloat((v >> 8) & 0xff) / 255, CGFloat(v & 0xff) / 255)
    }

    /// Avatar pixel size for a diameter in points at a backing scale (1…2048).
    public static func pixels(diameter: CGFloat, scale: CGFloat) -> Int {
        let px = (diameter * max(scale, 0.1)).rounded(.up)
        guard px.isFinite else { return 1 }
        return Int(min(max(px, 1), 2048))
    }

    /// The v1 AvatarView look as a `pixels`×`pixels` image with a transparent
    /// outside: the photo filling the circle, else initials (rounded medium,
    /// 0.4 × size) on a top-to-bottom gradient of the colour (85% → 100%),
    /// else a person glyph (0.45 × size), or a two-person glyph for groups (0.38 × size).
    public static func render(_ key: AvatarKey, pixels: Int, photo: CGImage?) -> CGImage? {
        let px = max(1, pixels)
        let side = CGFloat(px)
        guard let ctx = bitmap(px, px) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        ctx.addEllipse(in: rect)
        ctx.clip()
        ctx.interpolationQuality = .high
        if let photo, photo.width > 0, photo.height > 0 {
            // Aspect fill, centred.
            let s = max(side / CGFloat(photo.width), side / CGFloat(photo.height))
            let w = CGFloat(photo.width) * s, h = CGFloat(photo.height) * s
            ctx.draw(photo, in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
            return ctx.makeImage()
        }
        let c = rgb(hex: key.colorHex) ?? fallbackRGB
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let colors = [CGColor(colorSpace: space, components: [c.r, c.g, c.b, 0.85]),
                      CGColor(colorSpace: space, components: [c.r, c.g, c.b, 1])].compactMap { $0 }
        if let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: side), end: .zero, options: [])
        }
        if !key.initials.isEmpty {
            drawInitials(key.initials, in: ctx, side: side)
        } else {
            let (name, size) = key.isGroup ? ("person.2.fill", side * 0.38) : ("person.fill", side * 0.45)
            if let glyph = Glyphs.image(name, pointSize: size) {
                let w = CGFloat(glyph.width), h = CGFloat(glyph.height)
                ctx.draw(glyph, in: CGRect(x: ((side - w) / 2).rounded(), y: ((side - h) / 2).rounded(), width: w, height: h))
            }
        }
        return ctx.makeImage()
    }

    /// Decodes a photo so its short side covers `pixels` (aspect fill), off main.
    public static func decodePhoto(_ data: Data, pixels: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0 else { return nil }
        var maxSide = max(1, pixels)
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
           w > 0, h > 0 {
            let ratio = Double(max(w, h)) / Double(min(w, h))
            maxSide = Int((Double(pixels) * min(ratio, 4)).rounded(.up))
        }
        return thumbnail(src, maxPixel: maxSide)
    }

    /// Decodes an image no larger than `maxPixel` on its long side with
    /// ImageIO (EXIF orientation applied, decoded now rather than at first draw).
    public static func decodeThumbnail(_ data: Data, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0 else { return nil }
        return thumbnail(src, maxPixel: max(1, maxPixel))
    }

    private static func thumbnail(_ src: CGImageSource, maxPixel: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }

    static func bitmap(_ w: Int, _ h: Int) -> CGContext? {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    private static func drawInitials(_ text: String, in ctx: CGContext, side: CGFloat) {
        let font = Glyphs.roundedFont(size: side * 0.4)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        ctx.textPosition = CGPoint(x: (side - width) / 2, y: (side - (ascent + descent)) / 2 + descent)
        CTLineDraw(line, ctx)
    }

    /// White SF Symbol glyphs and the rounded font, cached (AppKit calls serialized).
    private enum Glyphs {
        private final class Store: @unchecked Sendable {
            let lock = NSLock()
            var images: [String: CGImage] = [:]
            var fonts: [Int: CTFont] = [:]
        }
        private static let store = Store()

        static func image(_ name: String, pointSize: CGFloat) -> CGImage? {
            let key = "\(name)@\(Int((pointSize * 4).rounded()))"
            store.lock.lock()
            defer { store.lock.unlock() }
            if let hit = store.images[key] { return hit }
            guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil),
                  let img = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)) else {
                return nil
            }
            let w = max(1, Int(img.size.width.rounded(.up))), h = max(1, Int(img.size.height.rounded(.up)))
            guard let ctx = bitmap(w, h) else { return nil }
            let rect = CGRect(x: 0, y: 0, width: w, height: h)
            let previous = NSGraphicsContext.current
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            img.draw(in: rect)
            NSGraphicsContext.current = previous
            // Recolour the drawn glyph white, keeping its coverage.
            ctx.setBlendMode(.sourceIn)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(rect)
            guard let glyph = ctx.makeImage() else { return nil }
            store.images[key] = glyph
            return glyph
        }

        static func roundedFont(size: CGFloat) -> CTFont {
            let key = Int((size * 4).rounded())
            store.lock.lock()
            defer { store.lock.unlock() }
            if let hit = store.fonts[key] { return hit }
            let base = NSFont.systemFont(ofSize: size, weight: .medium)
            let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? base
            let ct = font as CTFont
            store.fonts[key] = ct
            return ct
        }
    }
}
