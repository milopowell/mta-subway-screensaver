import AppKit
import Metal
import QuartzCore

/// Films glides as the screensaver really draws them (the preview app's --film-audit): the same MapPanel and TrainLayers,
/// with Core Animation's own renderer drawing the layers at chosen moments into a picture, off screen. So it checks the
/// drawing itself: that the dot is where the glide puts it, and slips under the upper lines' edges rather than over them.
///
/// `check` films one glide on a plain black ground and reads the dot back from the picture: along the track, across the
/// whole dot, it must be white where nothing covers the track and black where a line does (the bands PixelAudit has
/// checked against the map).
final class GlideFilm {
    let panel: MapPanel
    /// Only the trains, on black: for `check` (drawing the map for every camera position would take most of the time).
    private let bare = CALayer()
    private let trains = TrainLayers()
    private let locator: Locator
    private let renderer: CARenderer
    private let texture: MTLTexture
    private let queue: MTLCommandQueue
    private let side: Int  // the picture's width and height in pixels
    /// Pixels per point, and points per map unit.
    static let scale: CGFloat = 2, zoom: CGFloat = 4
    private var region = CGRect.zero

    init?(document: MapDocument, locator: Locator, colors: [String: (NSColor, NSColor)], units: CGFloat = 60) {
        side = Int(units * Self.zoom * Self.scale)
        self.locator = locator
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        let about = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: side, height: side, mipmapped: false)
        about.usage = [.renderTarget, .shaderRead]
        about.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: about) else { return nil }
        self.texture = texture
        self.queue = queue
        panel = MapPanel(document: document)
        panel.dotRange = 8...30
        panel.overpasses = { locator.overpasses(path: $0) }
        panel.routeColors = colors
        renderer = CARenderer(mtlTexture: texture, options: [kCARendererColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                                kCARendererMetalCommandQueue: queue])
        renderer.layer = panel.root
        renderer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        // The bare stage.
        let points = CGFloat(side) / Self.scale
        bare.anchorPoint = .zero
        bare.bounds = CGRect(x: 0, y: 0, width: points, height: points)
        bare.transform = CATransform3DMakeScale(Self.scale, Self.scale, 1)
        bare.backgroundColor = CGColor(gray: 0, alpha: 1)
        bare.masksToBounds = true
        trains.container.frame = bare.bounds
        trains.overpasses = { locator.overpasses(path: $0) }
        bare.addSublayer(trains.container)
    }

    /// Points the camera at a spot (map units).
    func look(at center: CGPoint) {
        let units = CGFloat(side) / Self.scale / Self.zoom, points = CGFloat(side) / Self.scale
        region = CGRect(x: center.x - units / 2, y: center.y - units / 2, width: units, height: units)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.root.transform = CATransform3DIdentity
        panel.layout(frame: CGRect(x: 0, y: 0, width: points, height: points), showing: region, scale: Self.scale)
        panel.root.anchorPoint = .zero
        panel.root.position = .zero
        panel.root.transform = CATransform3DMakeScale(Self.scale, Self.scale, 1)
        CATransaction.commit()
        CATransaction.flush()
    }

    /// The layers as drawn at `time` (Core Animation's clock), as pixels (top row first, 0xAARRGGBB).
    func frame(at time: CFTimeInterval) -> [UInt32] {
        renderer.beginFrame(atTime: time, timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        // Wait for the drawing to finish before reading it (the renderer draws on this same queue, in order).
        if let wait = queue.makeCommandBuffer() { wait.commit(); wait.waitUntilCompleted() }
        var out = [UInt32](repeating: 0, count: side * side)
        texture.getBytes(&out, bytesPerRow: side * 4, from: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0)
        // The renderer draws with the first row at the bottom: turn it the right way up.
        for y in 0..<(side / 2) {
            for x in 0..<side { out.swapAt(y * side + x, (side - 1 - y) * side + x) }
        }
        return out
    }

    /// A picture's pixels as an image, for saving.
    func image(_ pixels: [UInt32]) -> CGImage? {
        var copy = pixels
        return copy.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.makeImage()
        }
    }

    // ---- Checking a glide ----

    /// Where a glide is at a time, as fractions of its length and duration: Core Animation's ease-in, ease-out curve.
    static func timeFraction(for position: Double) -> Double {
        // The curve is a Bézier with control points (0.42, 0) and (0.58, 1): find the parameter by halving.
        func bezier(_ u: Double, _ a: Double, _ b: Double) -> Double { 3 * (1 - u) * (1 - u) * u * a + 3 * (1 - u) * u * u * b + u * u * u }
        var low = 0.0, high = 1.0
        for _ in 0..<40 {
            let u = (low + high) / 2
            if bezier(u, 0, 1) < position { low = u } else { high = u }
        }
        return bezier((low + high) / 2, 0.42, 0.58)
    }

    /// Films a glide at `distances` along it (map units), and compares the dot in each picture with what should show.
    /// Returns the spots that are wrong, with what's wrong there, and how many spots were read.
    func check(path: [CGPoint], at distances: [CGFloat]) -> (wrong: [(at: CGPoint, what: String)], read: Int) {
        let line = Polyline(path), bands = locator.overpasses(path: path)
        let units = CGFloat(side) / Self.scale / Self.zoom, duration = 1000.0
        // How wide the dot's white middle is (its black rim left out), each way along the track.
        let reach = 6.5 * 1.15 / 2 * 0.62
        var wrong: [(CGPoint, String)] = [], read = 0, rest = distances.sorted()[...]
        renderer.layer = bare
        defer { renderer.layer = panel.root }
        while let first = rest.first {
            // One camera position for the spots within its view.
            let center = line.point(at: first)
            var here: [CGFloat] = []
            while let next = rest.first {
                let p = line.point(at: next)
                guard abs(p.x - center.x) < units / 2 - 6, abs(p.y - center.y) < units / 2 - 6 else { break }
                here.append(next)
                rest = rest.dropFirst()
            }
            let corner = CGPoint(x: center.x - units / 2, y: center.y - units / 2)
            trains.removeAll()
            trains.fadesIn = false
            trains.scale = Self.scale
            trains.apply([.travel(key: "film", path: path, duration: duration)],
                         toView: { CGPoint(x: ($0.x - corner.x) * Self.zoom, y: ($0.y - corner.y) * Self.zoom) },
                         dot: 6.5 * Self.zoom, circle: 8.2 * Self.zoom)
            CATransaction.flush()
            let start = CACurrentMediaTime()
            for at in here {
                let time = Self.timeFraction(for: Double(at / line.length)) * duration
                // Past the first moments, when a waiting bullet turns into a moving dot.
                guard time > 1, time < duration - 1 else { continue }
                let picture = frame(at: start + time)
                for offset in stride(from: -reach, through: reach, by: 0.5) where at + offset > 0 && at + offset < line.length {
                    let q = line.point(at: at + offset), p = line.point(at: at)
                    // On a bend the dot's middle isn't on the track: only spots inside its white middle.
                    guard hypot(q.x - p.x, q.y - p.y) <= reach else { continue }
                    let hidden = bands.contains { $0.contains(q) }
                    // Skip a hair either side of an edge, where a pixel is half and half.
                    let edge = [(0.4, 0.0), (-0.4, 0), (0, 0.4), (0, -0.4)].contains { d in
                        bands.contains { $0.contains(CGPoint(x: q.x + d.0, y: q.y + d.1)) } != hidden
                    }
                    if edge { continue }
                    let x = Int((q.x - corner.x) * Self.zoom * Self.scale), y = side - 1 - Int((q.y - corner.y) * Self.zoom * Self.scale)
                    guard x >= 0, y >= 0, x < side, y < side else { continue }
                    let rgb = picture[y * side + x], bright = Double(rgb >> 16 & 0xFF) + Double(rgb >> 8 & 0xFF) + Double(rgb & 0xFF)
                    read += 1
                    if hidden && bright > 60 { wrong.append((q, "drawn over the line above it")) }
                    if !hidden && bright < 600 { wrong.append((q, "missing where nothing covers it")) }
                }
            }
        }
        return (wrong, read)
    }

    var size: Int { side }
    /// Map point → pixel column and row in a frame.
    func pixel(_ p: CGPoint) -> CGPoint {
        let k = Self.zoom * Self.scale
        return CGPoint(x: (p.x - region.minX) * k, y: CGFloat(side) - (p.y - region.minY) * k)
    }
}
