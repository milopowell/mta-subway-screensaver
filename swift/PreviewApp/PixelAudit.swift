import AppKit

/// Checks where the dots go against the finished map picture itself, pixel by pixel (the preview app's --pixel-audit).
///
/// The other checks (`Locator.visibilityCheck`, the line runs) judge over and under from the drawing order the notebook
/// exported, which is the same data the app hides the dots by: a mistake in it would fool both. This one looks at what is
/// really drawn. For every glide of every line run it walks the path half a map unit at a time and reads the map's color:
///
/// * **over and under:** a line of another color drawn at that spot covers the train, so its dot must be hidden there;
///   its own line's color means nothing covers it, so its dot must show;
/// * **on the track:** the dot is over some line or station, never over open map;
/// * **centered:** the line's edges are as far to the dot's left as to its right.
///
/// A line crossing over another of its own color (the N over the R) shows by its black edges: the map draws them across the
/// lower line, one on each side of the crossing. So a stretch hidden under the train's own color is right if there's an
/// edge on both sides of it, and a dot shown between two such edges is wrong.
final class PixelAudit {
    enum Kind: String, CaseIterable {
        case coveredButShown = "shown over a line that covers it"
        case hiddenButClear = "hidden though its own line is on top"
        case hiddenAtStation = "hidden stepping to its circle"
        case offLine = "over open map"
        case offCenter = "off the line's center"
    }

    struct Problem {
        let kind: Kind
        let route: String, from: String, to: String
        /// Where it starts and how far it goes (map units).
        let at: CGPoint
        let length: Double
        let detail: String
    }

    /// Pixels per map unit.
    static let scale: CGFloat = 4
    private let width: Int, height: Int
    private let pixels: [UInt32]  // the whole map, top row first, as 0xAARRGGBB
    private let locator: Locator
    private let strokes: [(color: String, points: [CGPoint], box: CGRect)]
    /// The map's backgrounds (land, water, parks): the three colors that fill most of the picture.
    private var backgrounds = Set<UInt32>()
    /// Drawn color → the line color (route_strokes' "#RRGGBB") it belongs to.
    private var family: [UInt32: String] = [:]

    init?(document: MapDocument, network: SubwayNetwork, locator: Locator) {
        self.locator = locator
        let size = CGSize(width: document.bounds.width * Self.scale, height: document.bounds.height * Self.scale)
        guard let image = document.renderImage(mapRect: document.bounds, pixelSize: size), let data = image.dataProvider?.data as Data?
        else { return nil }
        width = image.width
        height = image.height
        let rowPixels = image.bytesPerRow / 4, w = width, h = height
        pixels = data.withUnsafeBytes { raw -> [UInt32] in
            let all = raw.bindMemory(to: UInt32.self)
            var out = [UInt32](repeating: 0, count: w * h)
            for y in 0..<h { for x in 0..<w { out[y * w + x] = all[y * rowPixels + x] | 0xFF00_0000 } }
            return out
        }
        strokes = (network.routeStrokes ?? []).map { s in
            let points = s.points.map(CGPoint.init), xs = points.map(\.x), ys = points.map(\.y)
            return (s.color, points, CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0, width: (xs.max() ?? 0) - (xs.min() ?? 0),
                                            height: (ys.max() ?? 0) - (ys.min() ?? 0)))
        }
        learnColors()
        var filled: [UInt32: Int] = [:]
        for i in stride(from: 0, to: pixels.count, by: 97) { filled[pixels[i], default: 0] += 1 }
        backgrounds = Set(filled.sorted { $0.value > $1.value }.prefix(3).map(\.key))
    }

    // ---- Reading the picture ----

    /// The map's color at a point (map units), as 0xAARRGGBB.
    func color(at p: CGPoint) -> UInt32 {
        let x = Int(p.x * Self.scale), y = height - 1 - Int(p.y * Self.scale)
        guard x >= 0, y >= 0, x < width, y < height else { return 0xFF00_0000 }
        return pixels[y * width + x]
    }

    /// Learns which drawn colors are which line's, from the picture: along the middle of every stroke, the colors found
    /// most often are that line's own (a hatched line has two: the stripes and the wash between them).
    private func learnColors() {
        var seen: [UInt32: [String: Int]] = [:]
        for stroke in strokes {
            let line = Polyline(stroke.points)
            for along in stride(from: CGFloat(3), to: max(line.length - 3, 3), by: 1) {
                seen[color(at: line.point(at: along)), default: [:]][stroke.color, default: 0] += 1
            }
        }
        for (rgb, votes) in seen {
            let total = votes.values.reduce(0, +), top = votes.max { $0.value < $1.value }!
            // Seen often, and nearly always on one line's strokes (black and the station circles are on everyone's).
            if total >= 25, Double(top.value) >= 0.7 * Double(total), !PixelAudit.isNeutralDarkOrWhite(rgb) { family[rgb] = top.key }
        }
    }

    /// Black, near-black (casing, station circles, water) or white (letters, pills): no line's color.
    private static func isNeutralDarkOrWhite(_ rgb: UInt32) -> Bool {
        let r = Int(rgb >> 16 & 0xFF), g = Int(rgb >> 8 & 0xFF), b = Int(rgb & 0xFF)
        let high = max(r, g, b), low = min(r, g, b)
        return (high < 48 && high - low < 24) || low > 190
    }

    /// A line's edge (its casing): black on the dark map, not the dark gray of a station circle; white on the light one.
    private func isEdge(_ rgb: UInt32) -> Bool {
        let channels = [rgb >> 16 & 0xFF, rgb >> 8 & 0xFF, rgb & 0xFF]
        return isLight ? channels.min()! > 225 : channels.max()! < 16
    }
    /// The light map (its land is off-white).
    private var isLight: Bool { backgrounds.contains { ($0 & 0xFF) > 200 } }

    /// The line whose color is drawn at a point: an exact match, or for a blended pixel (an edge, a hatched line's
    /// stripes) the nearest learned color if it's close. Nil over anything that isn't a line.
    func line(at p: CGPoint) -> String? {
        let rgb = color(at: p)
        if let known = family[rgb] { return known }
        if PixelAudit.isNeutralDarkOrWhite(rgb) { return nil }
        func distance(_ a: UInt32, _ b: UInt32) -> Int {
            [16, 8, 0].reduce(0) { $0 + abs(Int(a >> UInt32($1) & 0xFF) - Int(b >> UInt32($1) & 0xFF)) }
        }
        let near = family.min { distance($0.key, rgb) < distance($1.key, rgb) }
        return near.flatMap { distance($0.key, rgb) <= 40 ? $0.value : nil }
    }

    /// The colors found, for the report.
    var learned: [(color: String, drawn: [String])] {
        Dictionary(grouping: family, by: \.value).map { ($0.key, $0.value.map { String(format: "%06X", $0.key & 0xFF_FFFF) }.sorted()) }
            .sorted { $0.0 < $1.0 }
    }

    // ---- Checking a station ----

    enum Stand: String, CaseIterable {
        case circle = "on a circle"  // a station circle (or diamond) is drawn right there
        case track = "on its track"  // no circle, but on a line, beside the station (a stop made only late at night)
        case nothing = "on nothing"  // neither: between two circles, or off the line
    }

    /// What is drawn where a train stands: the dark disc of a station circle all round the spot, or a line, or neither.
    func stand(at p: CGPoint) -> Stand {
        func dark(_ rgb: UInt32) -> Bool {  // the circles' near-black, not the casings' black
            let r = Int(rgb >> 16 & 0xFF), g = Int(rgb >> 8 & 0xFF), b = Int(rgb & 0xFF)
            return max(r, g, b) < 60 && min(r, g, b) > 14
        }
        // Round the letter, inside the edge: 16 points at three radii (a diamond reaches further one way than the other).
        let rings = [2.7, 3.1, 3.5].map { radius in
            (0..<16).filter { k in
                let a = Double(k) * .pi / 8
                return dark(color(at: CGPoint(x: p.x + cos(a) * radius, y: p.y + sin(a) * radius)))
            }.count
        }
        // The part-time circles are white with a dark letter (the 5 along the 2 in the Bronx).
        let white = (0..<16).filter { k in
            let a = Double(k) * .pi / 8, rgb = color(at: CGPoint(x: p.x + cos(a) * 3.1, y: p.y + sin(a) * 3.1))
            return min(rgb >> 16 & 0xFF, rgb >> 8 & 0xFF, rgb & 0xFF) > 235
        }.count
        if rings.max()! >= 12 || white >= 12 { return .circle }
        // On a line, by most of the spots around (a label's thin leader line may cross the very middle).
        let onLine = [(0.0, 0.0), (1.5, 0), (-1.5, 0), (0, 1.5), (0, -1.5)].filter { line(at: CGPoint(x: p.x + $0.0, y: p.y + $0.1)) != nil }
        return onLine.count >= 3 ? .track : .nothing
    }

    // ---- Checking a glide ----

    /// The line colors the glide runs along (its own line, or one it shares): those with a stroke under and along the path
    /// for 6 map units or more.
    private func tracks(_ line: Polyline) -> Set<String> {
        var along: [String: Double] = [:], at: CGFloat = 0
        while at <= line.length {
            let p = line.point(at: at), ahead = line.point(at: min(at + 1, line.length)), behind = line.point(at: max(at - 1, 0))
            let direction = CGPoint(x: ahead.x - behind.x, y: ahead.y - behind.y)
            var here = Set<String>()
            for s in strokes where !here.contains(s.color) && s.box.insetBy(dx: -2, dy: -2).contains(p) {
                if Locator.runsAlong(s.points, at: p, direction: direction) { here.insert(s.color) }
            }
            for c in here { along[c, default: 0] += 1 }
            at += 1
        }
        return Set(along.filter { $0.value >= 6 }.keys)
    }

    /// Problems along one glide's path, and how much of it was judged.
    func check(route: String, from: String, to: String, path: [CGPoint]) -> (problems: [Problem], judged: Double, covered: Double) {
        let line = Polyline(path)
        guard line.length > 1 else { return ([], 0, 0) }
        let own = tracks(line), bands = locator.overpasses(path: path), onTrack = locator.trackSpan(line)
        let step: CGFloat = 0.5
        var edges: [Bool] = [], shows: [Bool] = []  // on a black edge across the track; dot shown, on its own color
        var marks: [Kind: [Bool]] = [:], points: [CGPoint] = [], notes: [String] = []
        for kind in Kind.allCases { marks[kind] = [] }
        var judged = 0.0, covered = 0.0
        for along in stride(from: CGFloat(0), through: line.length, by: step) {
            let p = line.point(at: along)
            points.append(p)
            let drawn = self.line(at: p), hidden = bands.contains { $0.contains(p) }
            // At a station (within a circle and a half of either end, or stepping from its circle to the track) the dot is
            // still off the line.
            let atStation = along < max(6, onTrack.lowerBound) || along > min(line.length - 6, onTrack.upperBound)
            var other = false, mine = false
            if let drawn, !own.isEmpty { mine = own.contains(drawn); other = !mine }
            if mine || other { judged += Double(step) }
            if other { covered += Double(step) }
            marks[.coveredButShown]!.append(other && !hidden && !atStation)
            marks[.hiddenButClear]!.append(mine && hidden && !atStation)
            marks[.hiddenAtStation]!.append(hidden && (along < onTrack.lowerBound || along > onTrack.upperBound))
            edges.append(drawn == nil && isEdge(color(at: p)))
            shows.append(mine && !hidden && !atStation)
            // Open map: no line within the width of a line's casing, and no station circle or label either.
            marks[.offLine]!.append(drawn == nil && !hidden && !atStation && isOpen(p))
            // Centered: the drawn line's edges to the left and right.
            var off = 0.0
            if mine, !hidden, !atStation, let drawn {
                let a = line.point(at: max(along - 2, 0)), b = line.point(at: min(along + 2, line.length))
                off = offset(from: p, across: CGPoint(x: b.x - a.x, y: b.y - a.y), of: drawn) ?? 0
            }
            marks[.offCenter]!.append(abs(off) > 1)
            notes.append(other ? "covered by \(drawn ?? "?")" : String(format: "%.1f units off", off))
        }
        // Same color over same color: hidden is right with a black edge on both sides (within 2.5 map units of its ends)…
        func edge(near i: Int) -> Bool { (max(i - 5, 0)...min(i + 5, edges.count - 1)).contains { edges[$0] } }
        var at = 0
        while at < points.count {
            guard marks[.hiddenButClear]![at] else { at += 1; continue }
            var end = at
            while end + 1 < points.count, marks[.hiddenButClear]![end + 1] { end += 1 }
            if edge(near: at), edge(near: end) { for i in at...end { marks[.hiddenButClear]![i] = false } }
            at = end + 1
        }
        // …and showing is wrong between two edges a line's width apart (7 to 11 map units, edge to edge), with its own color
        // carrying on beyond both (between the edges of other lines, its own line just shows through a gap: the 3 between
        // the B/D's curve and corner at Columbus Circle).
        let starts = edges.indices.filter { edges[$0] && ($0 == 0 || !edges[$0 - 1]) }
        for (a, b) in zip(starts, starts.dropFirst()) where (14...22).contains(b - a) {
            let between = (a..<b).filter { !edges[$0] }
            var beyond = b
            while beyond < edges.count, edges[beyond] { beyond += 1 }
            if a > 0, beyond < shows.count, shows[a - 1], shows[beyond], between.allSatisfy({ shows[$0] }) {
                for i in between { marks[.coveredButShown]![i] = true; notes[i] = "between the black edges of a line of its own color" }
            }
        }
        // Each kind's stretches: how long before it shows (in map units; a dot is about 7 across).
        let least: [Kind: Double] = [.coveredButShown: 2, .hiddenButClear: 2, .hiddenAtStation: 2, .offLine: 3, .offCenter: 5]
        var problems: [Problem] = []
        for kind in Kind.allCases {
            var start: Int?
            for (i, flag) in (marks[kind]! + [false]).enumerated() {
                if flag { start = start ?? i; continue }
                guard let s = start else { continue }
                start = nil
                let length = Double(i - s) * Double(step)
                if length >= least[kind]! {
                    problems.append(Problem(kind: kind, route: route, from: from, to: to, at: points[(s + i - 1) / 2], length: length,
                                            detail: notes[(s + i - 1) / 2]))
                }
            }
        }
        return (problems, judged, covered)
    }

    /// True if nothing but open map is drawn within 2 map units of a point (no line, circle, letter or label).
    private func isOpen(_ p: CGPoint) -> Bool {
        for dx in stride(from: CGFloat(-2), through: 2, by: 0.5) {
            for dy in stride(from: CGFloat(-2), through: 2, by: 0.5) {
                let q = CGPoint(x: p.x + dx, y: p.y + dy)
                if !backgrounds.contains(color(at: q)) { return false }
            }
        }
        return true
    }

    /// How far a point is from the middle of the drawn line, measured across `direction` (map units); nil when an edge
    /// isn't found within a line's width (a junction, or a station pill).
    private func offset(from p: CGPoint, across direction: CGPoint, of drawn: String) -> Double? {
        let length = hypot(direction.x, direction.y)
        guard length > 0.1 else { return nil }
        let n = CGPoint(x: -direction.y / length, y: direction.x / length)
        func edge(_ sign: CGFloat) -> CGFloat? {
            for d in stride(from: CGFloat(0.25), through: 7, by: 0.25) {
                if line(at: CGPoint(x: p.x + n.x * d * sign, y: p.y + n.y * d * sign)) != drawn { return d }
            }
            return nil
        }
        guard let left = edge(1), let right = edge(-1), left + right > 6.5, left + right < 9 else { return nil }
        return Double(left - right) / 2
    }
}
