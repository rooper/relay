import AppKit

/// iMessage-style bubble outline (port of v1 BubbleShape). One closed path, so
/// non-zero fill never punches holes. The tail sits at the bottom outer corner;
/// the tail side is inset by `tailWidth` whether or not the tail is drawn, so
/// bubbles in a run stay aligned. Coordinates are flipped (y down).
enum ThreadBubbleShape {
    static let tailWidth: CGFloat = ThreadMetrics.tail

    static func path(in rect: CGRect, fromMe: Bool, tail: Bool) -> CGPath {
        let t = tailWidth
        let body = fromMe
            ? CGRect(x: rect.minX, y: rect.minY, width: max(0, rect.width - t), height: rect.height)
            : CGRect(x: rect.minX + t, y: rect.minY, width: max(0, rect.width - t), height: rect.height)
        let r = max(0, min(17, body.height / 2, body.width / 2))
        guard tail, body.width > 2 * r * 0.75 else {
            return CGPath(roundedRect: body, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        // Draw the incoming (left-tail) outline, then mirror for outgoing.
        let w = rect.width
        let h = rect.height
        let bx = t
        let p = CGMutablePath()
        p.move(to: CGPoint(x: bx + r, y: 0))
        p.addLine(to: CGPoint(x: w - r, y: 0))
        p.addArc(center: CGPoint(x: w - r, y: r), radius: r, startAngle: -.pi / 2, endAngle: 0, clockwise: false)
        p.addLine(to: CGPoint(x: w, y: h - r))
        p.addArc(center: CGPoint(x: w - r, y: h - r), radius: r, startAngle: 0, endAngle: .pi / 2, clockwise: false)
        p.addLine(to: CGPoint(x: bx + r * 0.75, y: h))
        // Swoosh out to the tail tip at the far bottom corner…
        p.addCurve(to: CGPoint(x: 0, y: h),
                   control1: CGPoint(x: bx + r * 0.35, y: h),
                   control2: CGPoint(x: bx * 0.45, y: h + 0.5))
        // …and back into the side.
        p.addCurve(to: CGPoint(x: bx, y: h - r * 0.75),
                   control1: CGPoint(x: bx * 0.75, y: h - 1.5),
                   control2: CGPoint(x: bx, y: h - r * 0.35))
        p.addLine(to: CGPoint(x: bx, y: r))
        p.addArc(center: CGPoint(x: bx + r, y: r), radius: r, startAngle: .pi, endAngle: .pi * 1.5, clockwise: false)
        p.closeSubpath()
        var transform = CGAffineTransform(translationX: rect.minX, y: rect.minY)
        if fromMe {
            transform = transform.translatedBy(x: w, y: 0).scaledBy(x: -1, y: 1)
        }
        return p.copy(using: &transform) ?? p
    }
}

/// Draws a bubble background (and nothing else); its children draw the text.
final class ThreadBubbleBackground: NSView {
    var fromMe = false { didSet { if fromMe != oldValue { needsDisplay = true } } }
    var tail = true { didSet { if tail != oldValue { needsDisplay = true } } }
    var color: NSColor = ThreadPalette.incoming { didSet { if color != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.addPath(ThreadBubbleShape.path(in: bounds, fromMe: fromMe, tail: tail))
        color.setFill()
        ctx.fillPath()
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { needsDisplay = true }
        super.setFrameSize(newSize)
    }
}
