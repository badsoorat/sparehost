// Draws the Sparehost app icon (three stacked layers) at every Mac icon size.
// Run on a Mac with macOS 26: swift scripts/make-icon.swift resources/icon  → icon-1024.png and Sparehost.iconset/
// Then: iconutil -c icns Sparehost.iconset -o Sparehost.icns
// Why the outline comes from macOS: macOS 26 puts any old-style (.icns) icon whose outline isn't exactly its own
// into a grey frame (seen on macOS 26.6.2). So the tile's outline and soft shadow are taken from
// how macOS itself draws a system app's icon (Calculator), and our artwork is painted inside it.
// Artwork geometry: the 100-unit sketch from the icon board (tile 6…94) mapped onto Apple's 1024 grid (tile 100…924).
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")

func hex(_ s: String, _ a: CGFloat = 1) -> CGColor {
    let v = Int(s.dropFirst(), radix: 16)!
    return CGColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: a)
}

// (Unused since the outline comes from macOS; kept for reference.) Superellipse n = 5.
func body() -> CGPath {
    let p = CGMutablePath(), c: CGFloat = 512, a: CGFloat = 412, n: CGFloat = 5
    for i in 0..<1440 {
        let t = CGFloat(i) / 1440 * 2 * .pi, ct = cos(t), st = sin(t)
        let pt = CGPoint(x: c + a * copysign(pow(abs(ct), 2 / n), ct), y: c + a * copysign(pow(abs(st), 2 / n), st))
        i == 0 ? p.move(to: pt) : p.addLine(to: pt)
    }
    p.closeSubpath(); return p
}

// The sketch was drawn on a 100-unit board where the tile spans 6…94; map it onto the 824 body.
func u(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: 100 + (x - 6) * 824 / 88, y: 100 + (y - 6) * 824 / 88) }
func poly(_ pts: [(CGFloat, CGFloat)]) -> CGPath {
    let p = CGMutablePath(); p.addLines(between: pts.map { u($0.0, $0.1) }); p.closeSubpath(); return p
}

func draw(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    let cg = ctx.cgContext, k = CGFloat(px) / 1024
    cg.setShouldAntialias(true); cg.interpolationQuality = .high
    cg.scaleBy(x: k, y: k); cg.translateBy(x: 0, y: 1024); cg.scaleBy(x: 1, y: -1)   // top-left origin, like the sketch
    
    // Soft shadow under the tile (shadow values are in device pixels, y up).

    // Tile: light grey-blue, lighter at the top.
    cg.saveGState()
    let bg = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [hex("#f6f7fb"), hex("#cdd4e5")] as CFArray, locations: [0, 1])!
    cg.drawLinearGradient(bg, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    // Layers, painted in the sketch's order: faint top, middle, then the solid bottom slab.
    cg.addPath(poly([(50, 22), (78, 36), (50, 50), (22, 36)])); cg.setFillColor(hex("#6366f1", 0.35)); cg.fillPath()
    cg.addPath(poly([(50, 34), (78, 48), (50, 62), (22, 48)])); cg.setFillColor(hex("#6366f1", 0.60)); cg.fillPath()
    cg.addPath(poly([(22, 60), (50, 74), (50, 78.2), (22, 64.2)])); cg.setFillColor(hex("#312e81")); cg.fillPath()
    cg.addPath(poly([(50, 74), (78, 60), (78, 64.2), (50, 78.2)])); cg.setFillColor(hex("#28246b")); cg.fillPath()
    cg.saveGState(); cg.addPath(poly([(50, 46), (78, 60), (50, 74), (22, 60)])); cg.clip()
    let top = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [hex("#4d45dc"), hex("#4036c4")] as CFArray, locations: [0, 1])!
    cg.drawLinearGradient(top, start: u(50, 46), end: u(50, 74), options: [])
    cg.restoreGState()
    cg.restoreGState()

    // Thin edge so the light tile holds its shape on white.
    ctx.flushGraphics()
    let m = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: px * 4, bitsPerPixel: 32)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: m)
    NSWorkspace.shared.icon(forFile: "/System/Applications/Calculator.app").draw(in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    let o = rep.bitmapData!, q = m.bitmapData!, ob = rep.bytesPerRow, qb = m.bytesPerRow
    for y in 0..<px { for x in 0..<px {
        let i = y * ob + x * 4, j = y * qb + x * 4, al = Int(q[j + 3])
        if al >= 250 { o[i + 3] = 255 }                              // inside: our art, opaque
        else if al <= 60 { o[i] = 0; o[i + 1] = 0; o[i + 2] = 0; o[i + 3] = UInt8(al) }   // outside: macOS's shadow
        else { for c in 0..<3 { o[i + c] = UInt8(Int(o[i + c]) * al / 255) }; o[i + 3] = UInt8(al) }   // edge
    } }
    return rep
}

func save(_ rep: NSBitmapImageRep, _ url: URL) { try! rep.representation(using: .png, properties: [:])!.write(to: url) }

let set = out.appendingPathComponent("Sparehost.iconset")
try? FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
save(draw(1024), out.appendingPathComponent("icon-1024.png"))
for s in [16, 32, 128, 256, 512] {
    save(draw(s), set.appendingPathComponent("icon_\(s)x\(s).png"))
    save(draw(s * 2), set.appendingPathComponent("icon_\(s)x\(s)@2x.png"))
}
print("drawn into \(out.path)")
