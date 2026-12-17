import AppKit

// Draws the light app icon. usage: swiftc -O -o icongen Tools/icon2.swift && ./icongen <variant> icon.png
// Variants: "window" (the pop-up itself: card above, input capsule below; this is Resources/AppIcon.icns, packed with
// sips and iconutil) and "bar" (the input capsule with a caret).
let variant = CommandLine.arguments[1]
let out = CommandLine.arguments[2]
let size = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [CGFloat((hex >> 16) & 0xff) / 255, CGFloat((hex >> 8) & 0xff) / 255, CGFloat(hex & 0xff) / 255, a])!
}
func gradient(_ colors: [CGColor], _ stops: [CGFloat]) -> CGGradient { CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: stops)! }
func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil) }
/// A rounded rectangle whose top and bottom corners have different radii.
func shape(_ r: CGRect, top: CGFloat, bottom: CGFloat) -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: r.minX + bottom, y: r.minY))
    p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.maxY), radius: bottom)
    p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY), radius: top)
    p.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.minY), radius: top)
    p.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY), radius: bottom)
    p.closeSubpath()
    return p
}

// macOS icon grid: 824 pt body centred in 1024, soft shadow below.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let tile = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185).cgPath

// The tile: warm paper, lighter at the top.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 26, color: rgb(0x000000, 0.22))
ctx.addPath(tile); ctx.setFillColor(rgb(0xEDEAE4)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(tile); ctx.clip()
ctx.drawLinearGradient(gradient([rgb(0xFAF8F5), rgb(0xE1DDD5)], [0, 1]), start: CGPoint(x: 512, y: body.maxY), end: CGPoint(x: 512, y: body.minY), options: [])
ctx.drawRadialGradient(gradient([rgb(0xFFFFFF, 0.75), rgb(0xFFFFFF, 0)], [0, 1]), startCenter: CGPoint(x: 400, y: 900), startRadius: 0, endCenter: CGPoint(x: 400, y: 900), endRadius: 560, options: [])
ctx.restoreGState()
ctx.addPath(NSBezierPath(roundedRect: body.insetBy(dx: 1.5, dy: 1.5), xRadius: 183.5, yRadius: 183.5).cgPath)
ctx.setStrokeColor(rgb(0x000000, 0.07)); ctx.setLineWidth(3); ctx.strokePath()

/// A white piece lifted off the paper: a wide soft shadow, a tight one for the edge, and a faint shade towards its foot.
func piece(_ path: CGPath, _ r: CGRect) {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -22), blur: 56, color: rgb(0x5A4A3A, 0.24))
    ctx.addPath(path); ctx.setFillColor(rgb(0xFFFFFF)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 8, color: rgb(0x3A3028, 0.22))
    ctx.addPath(path); ctx.setFillColor(rgb(0xFFFFFF)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    ctx.drawLinearGradient(gradient([rgb(0xFFFFFF), rgb(0xF6F4F1)], [0.5, 1]), start: CGPoint(x: 512, y: r.maxY), end: CGPoint(x: 512, y: r.minY), options: [])
    ctx.restoreGState()
}
func caret(in bar: CGRect, inset: CGFloat, width: CGFloat, height: CGFloat) {
    let c = CGRect(x: bar.minX + inset, y: bar.midY - height / 2, width: width, height: height)
    ctx.addPath(rounded(c, width / 2)); ctx.setFillColor(rgb(0x26272B)); ctx.fillPath()
}

if variant == "window" {
    // The pop-up as it looks open: the card and, under a narrow seam, the input capsule, sharing one outline.
    let w: CGFloat = 536, x = 512 - w / 2
    let bar = CGRect(x: x, y: 250, width: w, height: 140)
    let card = CGRect(x: x, y: bar.maxY + 17, width: w, height: 372)
    piece(shape(card, top: 84, bottom: 26), card)
    piece(shape(bar, top: 26, bottom: 70), bar)
    caret(in: bar, inset: 66, width: 16, height: 62)
    // Two quiet lines of an answer on the card.
    for (i, len) in [CGFloat(300), 210].enumerated() {
        let line = CGRect(x: card.minX + 66, y: card.maxY - 124 - CGFloat(i) * 66, width: len * 1.07, height: 24)
        ctx.addPath(rounded(line, 12)); ctx.setFillColor(rgb(0x26272B, i == 0 ? 0.20 : 0.12)); ctx.fillPath()
    }
} else {
    // The input capsule on its own, with the caret waiting.
    let bar = CGRect(x: 512 - 290, y: 512 - 104, width: 580, height: 208)
    piece(rounded(bar, 104), bar)
    caret(in: bar, inset: 100, width: 18, height: 96)
}

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
