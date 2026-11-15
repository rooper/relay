// Renders Resources/AppIcon.icns: a blue squircle with two white chat bubbles.
// Run: swift scripts/make-icon.swift  (from mac/)
import AppKit

let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext
let inset: CGFloat = 100
let rect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let squircle = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 30, color: NSColor.black.withAlphaComponent(0.3).cgColor)
NSGradient(colors: [NSColor(red: 0.20, green: 0.62, blue: 1.0, alpha: 1), NSColor(red: 0.02, green: 0.40, blue: 0.95, alpha: 1)])!
    .draw(in: squircle, angle: -90)
ctx.restoreGState()

func bubble(_ r: CGRect, tailLeft: Bool, color: NSColor) {
    let p = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
    let tail = NSBezierPath()
    if tailLeft {
        tail.move(to: CGPoint(x: r.minX + 40, y: r.minY + 30))
        tail.curve(to: CGPoint(x: r.minX - 10, y: r.minY - 30), controlPoint1: CGPoint(x: r.minX + 30, y: r.minY), controlPoint2: CGPoint(x: r.minX + 10, y: r.minY - 20))
        tail.curve(to: CGPoint(x: r.minX + 110, y: r.minY + 10), controlPoint1: CGPoint(x: r.minX + 40, y: r.minY - 30), controlPoint2: CGPoint(x: r.minX + 90, y: r.minY - 10))
    } else {
        tail.move(to: CGPoint(x: r.maxX - 40, y: r.minY + 30))
        tail.curve(to: CGPoint(x: r.maxX + 10, y: r.minY - 30), controlPoint1: CGPoint(x: r.maxX - 30, y: r.minY), controlPoint2: CGPoint(x: r.maxX - 10, y: r.minY - 20))
        tail.curve(to: CGPoint(x: r.maxX - 110, y: r.minY + 10), controlPoint1: CGPoint(x: r.maxX - 40, y: r.minY - 30), controlPoint2: CGPoint(x: r.maxX - 90, y: r.minY - 10))
    }
    tail.close()
    color.setFill()
    p.fill()
    tail.fill()
}
bubble(CGRect(x: 230, y: 520, width: 440, height: 210), tailLeft: true, color: .white)
bubble(CGRect(x: 360, y: 280, width: 440, height: 210), tailLeft: false, color: NSColor(red: 0.84, green: 0.90, blue: 0.99, alpha: 1))
img.unlockFocus()

let fm = FileManager.default
let iconset = URL(fileURLWithPath: "build/AppIcon.iconset")
try? fm.removeItem(at: iconset)
try! fm.createDirectory(at: iconset, withIntermediateDirectories: true)
let tiff = img.tiffRepresentation!
let rep = NSBitmapImageRep(data: tiff)!
let png = rep.representation(using: .png, properties: [:])!
let master = URL(fileURLWithPath: "build/icon-1024.png")
try! png.write(to: master)
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                   ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    let out = iconset.appendingPathComponent("icon_\(name).png")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
    p.arguments = ["-z", "\(px)", "\(px)", master.path, "--out", out.path]
    p.standardOutput = FileHandle.nullDevice
    try! p.run(); p.waitUntilExit()
}
let ic = Process()
ic.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
ic.arguments = ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
try! ic.run(); ic.waitUntilExit()
print(ic.terminationStatus == 0 ? "wrote Resources/AppIcon.icns" : "iconutil failed")
