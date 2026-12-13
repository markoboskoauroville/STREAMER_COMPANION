// make_icon.swift (run on the GitHub runner by build.sh): the star apps' icon form, six letters (STR / CMP) over one
// symbolic picture (a broadcast mark), in the stream site's colours: warm black #0f0d0b, champagne gold #d4ad5a, cream #f3ecdf.
// swift icon/make_icon.swift <out.iconset>
import AppKit
let set = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
func col(_ v: Int) -> NSColor { NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1) }
func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let r = NSRect(x: s * 0.06, y: s * 0.06, width: s * 0.88, height: s * 0.88)
    let bg = NSBezierPath(roundedRect: r, xRadius: s * 0.2, yRadius: s * 0.2); col(0x0f0d0b).setFill(); bg.fill()
    col(0xd4ad5a).setStroke(); bg.lineWidth = max(1, s * 0.012); bg.stroke()
    if let sym = NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: s * 0.42, weight: .regular)) {
        let tinted = NSImage(size: sym.size, flipped: false) { rect in sym.draw(in: rect); col(0x7a5f2a).set(); rect.fill(using: .sourceAtop); return true }
        let w = s * 0.7, h = w * sym.size.height / max(1, sym.size.width)
        tinted.draw(in: NSRect(x: (s - w) / 2, y: (s - h) / 2, width: w, height: h))
    }
    let base = NSFont.systemFont(ofSize: s * 0.2, weight: .black)
    let f = NSFont(descriptor: base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor, size: s * 0.2) ?? base
    for (t, y) in [("STR", 0.53), ("CMP", 0.24)] {
        let a = NSAttributedString(string: t, attributes: [.font: f, .foregroundColor: col(0xf3ecdf), .kern: s * 0.01])
        let z = a.size(); a.draw(at: NSPoint(x: (s - z.width) / 2, y: s * CGFloat(y)))
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for (n, p) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
               ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! draw(p).write(to: URL(fileURLWithPath: "\(set)/icon_\(n).png"))
}
