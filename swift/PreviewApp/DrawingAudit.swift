import AppKit

/// Checks our drawing of the map against the MTA's own PDF, pixel by pixel (the preview app's --drawing-audit).
///
/// The other checks follow the trains over our map, so they can't tell when the map itself is drawn wrong: thin cuts ran
/// across the lines in Midtown for weeks (the R at 23 St, the N and Q below 34 St) and every one of them passed. This one
/// draws both maps and compares them:
///
/// * **the lines:** wherever the MTA's map shows a route line's color, ours shows exactly the same color;
/// * **stray marks** (dark map): nothing bright where the light map has only open land, such as a piece of a white patch
///   that should have turned black.
///
/// Left out: the striped part-time lines, whose stripes we draw at our own spacing, and the Staten Island Railway, which the
/// MTA prints see-through, so its shade depends on the land behind it.
final class DrawingAudit {
    enum Kind: String, CaseIterable {
        case lineDiffers = "line drawn differently"
        case strayMark = "stray mark on open land"
    }

    /// One place where the maps differ: pixels next to each other, taken together.
    struct Spot {
        let kind: Kind
        let box: CGRect  // map units
        let pixels: Int
    }

    /// Pixels per map unit: fine enough to show a cut a tenth of a unit wide.
    static let scale: CGFloat = 6
    /// How far two colors may be apart (red, green and blue added up, each 0 to 255) and still count as the same.
    private static let tolerance = 5
    /// The light map's land (LAND_LIGHT in mtamap/style.py).
    private static let land: (UInt8, UInt8, UInt8) = (242, 242, 237)
    private static let tile: CGFloat = 138  // map units: the map is compared a square at a time, several at once

    private let original: URL, ours: URL, light: URL?
    private let size: CGSize
    private let solid: CGPath, striped: CGPath

    /// `light`: the light map, to look for stray marks on the dark one (nil when `ours` is the light map itself).
    init?(original: URL, ours: URL, light: URL?, network: SubwayNetwork) {
        guard let page = CGPDFDocument(ours as CFURL)?.page(at: 1), let theirs = DrawingAudit.render(original, in: page.getBoxRect(.mediaBox), scale: 2),
              let strokes = network.routeStrokes else { return nil }
        (self.original, self.ours, self.light) = (original, ours, light)
        let map = page.getBoxRect(.mediaBox)
        size = map.size
        // Tell the striped lines from the solid ones by the MTA's picture: along a striped line's middle, white keeps coming back.
        let plain = CGMutablePath(), stripes = CGMutablePath()
        let seeThrough = network.routes["SI"].map { NSColor(hex: $0.color) }
        for stroke in strokes where NSColor(hex: stroke.color) != seeThrough {
            let points = stroke.points.map { CGPoint(x: $0[0], y: $0[1]) }
            guard points.count > 1 else { continue }
            var white = 0, total = 0
            for (a, b) in zip(points, points.dropFirst()) {
                let steps = max(Int(hypot(b.x - a.x, b.y - a.y) / 0.5), 1)
                for i in 0..<steps {
                    let t = CGFloat(i) / CGFloat(steps), p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                    let c = theirs.color(at: p)
                    total += 1
                    if min(c.0, c.1, c.2) > 200 { white += 1 }
                }
            }
            let line = CGMutablePath()
            line.addLines(between: points)
            // A little narrower than the line (its edges are smoothed), or for the striped ones a little wider.
            let isStriped = Double(white) > 0.2 * Double(total)
            (isStriped ? stripes : plain).addPath(line.copy(strokingWithWidth: CGFloat(stroke.halfWidth) * 2 + (isStriped ? 2 : -0.5),
                                                            lineCap: .butt, lineJoin: .round, miterLimit: 10))
        }
        (solid, striped) = (plain, stripes)
    }

    /// A part of a map as pixels, top row first.
    private struct Picture {
        let pixels: [UInt8], width: Int, height: Int, origin: CGPoint, scale: CGFloat
        func color(at p: CGPoint) -> (UInt8, UInt8, UInt8) {
            let x = Int((p.x - origin.x) * scale), y = height - 1 - Int((p.y - origin.y) * scale)
            guard x >= 0, y >= 0, x < width, y < height else { return (0, 0, 0) }
            return color(x, y)
        }
        func color(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
            let i = (y * width + x) * 4
            return (pixels[i], pixels[i + 1], pixels[i + 2])
        }
        /// The same color all around: inside a line or a shape, not on its smoothed edge.
        func isEven(_ x: Int, _ y: Int) -> Bool {
            let c = color(x, y)
            for dy in -1...1 { for dx in -1...1 where DrawingAudit.apart(c, color(x + dx, y + dy)) > 6 { return false } }
            return true
        }
    }

    private static func apart(_ a: (UInt8, UInt8, UInt8), _ b: (UInt8, UInt8, UInt8)) -> Int {
        abs(Int(a.0) - Int(b.0)) + abs(Int(a.1) - Int(b.1)) + abs(Int(a.2) - Int(b.2))
    }

    private static func draw(in rect: CGRect, scale: CGFloat, _ body: (CGContext) -> Void) -> Picture? {
        let w = Int(rect.width * scale), h = Int(rect.height * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = ctx.data else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        body(ctx)
        return Picture(pixels: Array(UnsafeRawBufferPointer(start: data, count: w * h * 4)), width: w, height: h, origin: rect.origin, scale: scale)
    }

    private static func render(_ url: URL, in rect: CGRect, scale: CGFloat) -> Picture? {
        // Opened each time: a CGPDFDocument can't be drawn on several threads at once.
        guard let page = CGPDFDocument(url as CFURL)?.page(at: 1) else { return nil }
        return draw(in: rect, scale: scale) { $0.drawPDFPage(page) }
    }

    /// Compares the whole map: how many pixels of the MTA's lines were checked, and every place that differs, largest first.
    func run() -> (linePixels: Int, spots: [Spot]) {
        var tiles: [CGRect] = []
        for y in stride(from: 0, to: size.height, by: DrawingAudit.tile) {
            for x in stride(from: 0, to: size.width, by: DrawingAudit.tile) {
                tiles.append(CGRect(x: x, y: y, width: min(DrawingAudit.tile, size.width - x), height: min(DrawingAudit.tile, size.height - y))
                    .insetBy(dx: -1, dy: -1))
            }
        }
        var linePixels = 0, spots: [Spot] = []
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: tiles.count) { i in
            let result = check(tiles[i])
            lock.lock()
            linePixels += result.linePixels
            spots += result.spots
            lock.unlock()
        }
        return (linePixels, spots.sorted { $0.pixels > $1.pixels })
    }

    private func check(_ rect: CGRect) -> (linePixels: Int, spots: [Spot]) {
        let scale = DrawingAudit.scale
        guard let theirs = DrawingAudit.render(original, in: rect, scale: scale), let mine = DrawingAudit.render(ours, in: rect, scale: scale),
              // Black where there's a solid line to compare, white elsewhere.
              let lines = DrawingAudit.draw(in: rect, scale: scale, { ctx in
                  ctx.addPath(solid)
                  ctx.setFillColor(CGColor(gray: 0, alpha: 1))
                  ctx.fillPath()
                  ctx.addPath(striped)
                  ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                  ctx.fillPath()
              }) else { return (0, []) }
        let paper = light.flatMap { DrawingAudit.render($0, in: rect, scale: scale) }
        let w = mine.width, h = mine.height
        var marks = [Kind?](repeating: nil, count: w * h), linePixels = 0
        for y in 1..<h - 1 {
            for x in 1..<w - 1 {
                let c = theirs.color(x, y), m = mine.color(x, y)
                // A line's color: neither the white between lines nor the black of circles and letters.
                if lines.color(x, y).0 == 0, min(c.0, c.1, c.2) < 200, max(c.0, c.1, c.2) > 60, theirs.isEven(x, y) {
                    linePixels += 1
                    if DrawingAudit.apart(c, m) > DrawingAudit.tolerance { marks[y * w + x] = .lineDiffers }
                } else if let paper, paper.color(x, y) == DrawingAudit.land, Int(m.0) + Int(m.1) + Int(m.2) > 420, mine.isEven(x, y) {
                    marks[y * w + x] = .strayMark
                }
            }
        }
        // Neighboring pixels of one kind make one spot; one or two alone are only smoothing.
        var spots: [Spot] = []
        for start in marks.indices {
            guard let kind = marks[start] else { continue }
            var stack = [start], count = 0, box = (x0: w, y0: h, x1: 0, y1: 0)
            marks[start] = nil
            while let at = stack.popLast() {
                let x = at % w, y = at / w
                count += 1
                box = (min(box.x0, x), min(box.y0, y), max(box.x1, x), max(box.y1, y))
                for ny in max(y - 2, 0)...min(y + 2, h - 1) {
                    for nx in max(x - 2, 0)...min(x + 2, w - 1) where marks[ny * w + nx] == kind {
                        marks[ny * w + nx] = nil
                        stack.append(ny * w + nx)
                    }
                }
            }
            guard count >= 3 else { continue }
            spots.append(Spot(kind: kind, box: CGRect(x: rect.minX + CGFloat(box.x0) / scale, y: rect.minY + CGFloat(h - 1 - box.y1) / scale,
                                                      width: CGFloat(box.x1 - box.x0 + 1) / scale, height: CGFloat(box.y1 - box.y0 + 1) / scale),
                              pixels: count))
        }
        return (linePixels, spots)
    }
}
