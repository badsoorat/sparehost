// Draws the picture behind the icons in Sparehost's disk image (what you see after double-clicking the DMG).
// Run on a Mac: swift scripts/make-dmg-background.swift OUTDIR  → background.png and background@2x.png
// package.sh then joins the two into one HiDPI background.tiff and sets the window up with Finder.
// Everything here is our own drawing. The two icons and their names are drawn by Finder on the user's own Mac,
// so nothing of Apple's ships inside the picture; the type is a font that comes with macOS.
// Layout (points, measured from the window's top-left corner; the icons' middles are at 190,262 and 490,262 and
// package.sh puts them there):
//   title 58 · "Drag to Applications" 116 · the beam between the icons at y 262 · the first-open line at the foot.
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let W: CGFloat = 680, H: CGFloat = 424

func hex(_ s: String, _ a: CGFloat = 1) -> NSColor {
    let v = Int(s.dropFirst(), radix: 16)!
    return NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
                   blue: CGFloat(v & 255) / 255, alpha: a)
}
let ink = hex("#1b1a3a"), soft = hex("#62648a"), indigo = hex("#4a40d6"), sky = hex("#35c8ff"), skyInk = hex("#22b4f0")

/// y measured from the top, turned into the bottom-up y that drawing uses.
func fy(_ top: CGFloat) -> CGFloat { H - top }

func centred(_ text: NSAttributedString, top: CGFloat) {
    let h = ceil(text.size().height)
    text.draw(in: NSRect(x: 0, y: fy(top) - h, width: W, height: h))
}
func line(_ parts: [(String, NSFont, NSColor)]) -> NSAttributedString {
    let p = NSMutableParagraphStyle(); p.alignment = .center
    let s = NSMutableAttributedString()
    for (t, f, c) in parts { s.append(NSAttributedString(string: t, attributes: [.font: f, .foregroundColor: c, .paragraphStyle: p])) }
    return s
}
/// The same stroke drawn a few times, widest and faintest first: a glow without a blur filter.
func glowStroke(_ path: NSBezierPath, widths: [(CGFloat, CGFloat)], paint: (NSBezierPath) -> Void) {
    for (w, a) in widths {
        let copy = path.copy() as! NSBezierPath
        copy.lineWidth = w; copy.lineCapStyle = .round; copy.lineJoinStyle = .round
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.cgContext.setAlpha(a)
        paint(copy)
        NSGraphicsContext.restoreGraphicsState()
    }
}
/// Fills a stroked path with a left-to-right gradient (clip to the stroke, then pour the gradient through it).
func strokeWithGradient(_ path: NSBezierPath, _ g: NSGradient, from x0: CGFloat, to x1: CGFloat) {
    NSGraphicsContext.saveGraphicsState()
    let c = NSGraphicsContext.current!.cgContext
    c.addPath(path.cgPath); c.setLineWidth(path.lineWidth)
    c.setLineCap(.round); c.setLineJoin(.round)
    c.replacePathWithStrokedPath(); c.clip()
    g.draw(from: NSPoint(x: x0, y: 0), to: NSPoint(x: x1, y: 0), options: [])
    NSGraphicsContext.restoreGraphicsState()
}

func draw(scale: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W) * scale, pixelsHigh: Int(H) * scale,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: W, height: H)          // one unit = one point, whatever the scale
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    ctx.cgContext.interpolationQuality = .high

    // 1. The paper: a soft top-to-bottom wash, with an indigo glow behind the app icon.
    NSGradient(colors: [hex("#eceef7"), hex("#f5f6fb")])!.draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: 90)
    let c = ctx.cgContext
    c.saveGState()
    c.translateBy(x: 190, y: fy(262)); c.scaleBy(x: 1, y: 190 / 210)   // a circle squashed into the wider oval
    let halo = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: [indigo.withAlphaComponent(0.22).cgColor,
                                   indigo.withAlphaComponent(0.11).cgColor,
                                   indigo.withAlphaComponent(0).cgColor] as CFArray,
                          locations: [0, 0.45, 1])!
    c.drawRadialGradient(halo, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 210, options: [])
    c.restoreGState()

    // 2. The words. The title's serif is macOS's own New York.
    let serif = NSFont(descriptor: NSFont.systemFont(ofSize: 42, weight: .semibold).fontDescriptor
                        .withDesign(.serif) ?? NSFont.systemFont(ofSize: 42, weight: .semibold).fontDescriptor,
                       size: 42) ?? NSFont.systemFont(ofSize: 42, weight: .semibold)
    centred(line([("Install Sparehost", serif, ink)]), top: 58)
    centred(line([("Drag to Applications", .systemFont(ofSize: 16), soft)]), top: 116)
    centred(line([("If macOS blocks the first open: ", .systemFont(ofSize: 12), soft),
                  ("System Settings ▸ Privacy & Security ▸ Open Anyway", .systemFont(ofSize: 12, weight: .semibold), ink)]),
            top: 390)

    // 3. The beam from the app to the folder: indigo fading in out of nothing, arriving sky blue.
    let beam = NSBezierPath()
    beam.move(to: NSPoint(x: 271, y: fy(262))); beam.line(to: NSPoint(x: 393, y: fy(262)))
    let beamColours = NSGradient(colorsAndLocations: (indigo.withAlphaComponent(0), 0.0),
                                 (indigo, 0.55), (sky, 1.0))!
    glowStroke(beam, widths: [(11, 0.18), (7, 0.30)]) { p in
        strokeWithGradient(p, beamColours, from: 271, to: 393)
    }
    beam.lineWidth = 3.5
    strokeWithGradient(beam, beamColours, from: 271, to: 393)

    // 4. Its head, just before the Applications folder.
    let head = NSBezierPath()
    head.move(to: NSPoint(x: 385, y: fy(250))); head.line(to: NSPoint(x: 399, y: fy(262))); head.line(to: NSPoint(x: 385, y: fy(274)))
    glowStroke(head, widths: [(9, 0.18), (5.5, 0.28)]) { p in sky.setStroke(); p.stroke() }
    head.lineWidth = 3.5; head.lineCapStyle = .round; head.lineJoinStyle = .round
    skyInk.setStroke(); head.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

extension NSBezierPath {
    var cgPath: CGPath {
        let path = CGMutablePath(), points = NSPointArray.allocate(capacity: 3)
        defer { points.deallocate() }
        for i in 0..<elementCount {
            switch element(at: i, associatedPoints: points) {
            case .moveTo: path.move(to: points[0])
            case .lineTo: path.addLine(to: points[0])
            case .curveTo: path.addCurve(to: points[2], control1: points[0], control2: points[1])
            case .closePath: path.closeSubpath()
            @unknown default: break
            }
        }
        return path
    }
}

for (name, scale) in [("background.png", 1), ("background@2x.png", 2)] {
    let url = out.appendingPathComponent(name)
    try! draw(scale: scale).representation(using: .png, properties: [:])!.write(to: url)
    print("Drew \(url.path)")
}
