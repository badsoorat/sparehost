// The virtual Mac's screen as Sparehost's own window shows it (1.0.2), without Apple's private screenshot call.
//
// Apple's `_takeScreenshotWithCompletionHandler:` stops the virtual Mac (an assertion in its VM process) whenever the
// view isn't receiving pictures: no window, a window off screen, and, on 2026-12-12, a window on screen while the
// guest sat at its lock screen. So Sparehost never calls it. Instead it copies the picture its own screen view already
// holds: the view draws each frame of the virtual Mac into a layer whose contents is an IOSurface, the GPU buffer the
// frame arrived in. Reading a layer's contents is plain Core Animation; nothing is sent to the virtual Mac, so nothing
// there can fail.
import AppKit
import CoreImage
import IOSurface

@MainActor
enum ViewPicture {
    /// The newest picture in `view`'s layers: the largest IOSurface or CGImage any of them shows.
    static func take(_ view: NSView) -> CGImage? {
        var best: (image: CGImage, area: Int)?
        func consider(_ image: CGImage?) {
            guard let image else { return }
            let area = image.width * image.height
            if area > (best?.area ?? 0) { best = (image, area) }
        }
        var layers: [CALayer] = []
        func collect(_ view: NSView) {
            if let layer = view.layer { layers.append(layer) }
            view.subviews.forEach(collect)
        }
        collect(view)
        var seen = Set<ObjectIdentifier>()
        while let layer = layers.popLast() {
            guard seen.insert(ObjectIdentifier(layer)).inserted else { continue }
            consider(image(from: layer.contents))
            layers.append(contentsOf: layer.sublayers ?? [])
        }
        return best?.image
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// A layer's contents as a picture, if it is one.
    static func image(from contents: Any?) -> CGImage? {
        guard let contents else { return nil }
        let object = contents as CFTypeRef
        if CFGetTypeID(object) == IOSurfaceGetTypeID() {
            let surface = unsafeBitCast(object, to: IOSurfaceRef.self)
            guard IOSurfaceGetWidth(surface) > 0, IOSurfaceGetHeight(surface) > 0 else { return nil }
            let image = CIImage(ioSurface: surface)
            return context.createCGImage(image, from: image.extent)
        }
        if CFGetTypeID(object) == CGImage.typeID { return (object as! CGImage) }
        return nil
    }
}
