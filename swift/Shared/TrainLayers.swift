import AppKit
import QuartzCore

/// One round dot per train, inside `container` (one of these per map panel).
///
/// * **Moving:** white with a soft glow, and the largest dot, so the eye goes to what is moving.
/// * **Stopped** at a station: the station's circle lights up as the route's bullet (its colored circle with the
///   letter, a diamond for express variants, in a thin white ring), like the signs in the stations. The ring comes to
///   a point on the side the train will leave by, aimed along the track toward its next stop (trains waiting in both
///   directions make a point on each side). Each bullet is drawn once per direction and reused, so a waiting train
///   costs no more than a dot. On a small map, where station circles are only a few
///   points wide, it is a smaller gray dot instead.
/// * **Parked** at the end of the line, about to start a run: the same bullet, pointing the way it will leave (a train
///   that has just finished its run, whose next trip isn't known yet, gets no point). On a small map, a smaller,
///   darker dot.
///
/// Changing between them is animated over `morphSeconds`, so nothing pops: a dot changes size and color, and a bullet
/// and a dot fade into each other in place, each at its own size (`crossFade`). A hop is a
/// single Core Animation glide along the track (`.travel` commands): the dot moves continuously, speeding
/// up out of the station and slowing into the next.
///
/// **Cheap for the screen.** Whenever anything at all moves, macOS puts the whole screen together again, at up to 120 frames
/// a second, and that costs far more than the screensaver's own work. So nothing here moves without need: every change
/// asks for `frames`, a rate at which these slow movements look the same, and trains outside the panel (in the close-up,
/// most of the city) change place and look at once, unseen. It takes both: a single fade at the full rate, on screen or
/// off it, makes every other limit pointless, and with 500 trains one is nearly always running.
final class TrainLayers {
    let container = CALayer()
    /// Frames a second for the dots' movements and fades. Most glides cover 5 to 40 pixels a second, so at 30 they move
    /// about a pixel a frame at most.
    fileprivate static let frames = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
    /// For the few glides faster than `fastPixels` pixels a second (long hops at a high magnification).
    private static let fastFrames = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
    private static let fastPixels: CGFloat = 45
    /// The upper lines' bands (map units) a glide's path passes under (Locator.overpasses): the part of the dot inside
    /// them is hidden, so it slips under the line's black border and comes out the other side.
    var overpasses: (([CGPoint]) -> [CGPath])?
    /// Simpler motion, for the time-lapse: at 20 times speed there are dozens of stops and starts a second, so dots
    /// change look instantly instead of over `morphSeconds`, and glides (about 3 s long there) skip the overpass
    /// masks. Both are expensive in bulk, and neither is visible at that speed.
    var simple = false {
        didSet {
            guard simple != oldValue else { return }
            for (key, layer) in layers { breathe(layer, breathes(key)) }
        }
    }
    /// The Mac's Accessibility setting "Reduce motion": waiting trains' bullets don't breathe. (Trains still glide
    /// between stations: that motion is what the screensaver shows.)
    var reduceMotion = false {
        didSet {
            guard reduceMotion != oldValue else { return }
            for (key, layer) in layers { breathe(layer, breathes(key)) }
        }
    }

    /// Whether a train's bullet breathes: a waiting or parked train in the panel shown as its bullet, unless in the
    /// time-lapse or with Reduce motion on.
    private func breathes(_ key: String) -> Bool {
        looks[key] != .moving && bullets[key] != nil && !simple && !reduceMotion && layers[key].map { view.contains($0.position) } ?? false
    }

    /// The part of the container that is seen, with room for a dot's glow or a bullet at the edge.
    private var view: CGRect { container.bounds.insetBy(dx: -40, dy: -40) }

    /// Whether any of a command can be seen: where the train is now, where it goes, or anything between.
    private func isSeen(_ command: TrainCommand, toView: (CGPoint) -> CGPoint) -> Bool {
        let key: String, points: [CGPoint]
        switch command {
        case .place(let k, let point, _, _, _): (key, points) = (k, [toView(point)])
        case .travel(let k, let path, _): (key, points) = (k, path.map(toView))
        case .remove(let k): (key, points) = (k, [])
        }
        if let layer = layers[key], view.contains(layer.presentation()?.position ?? layer.position) { return true }
        guard let first = points.first else { return false }
        let box = points.reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
        return view.intersects(box.insetBy(dx: -0.5, dy: -0.5))  // (a box without any width intersects nothing)
    }
    /// Colors for the dots (dark or light map).
    var theme: Theme = .dark {
        didSet {
            guard theme != oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (key, layer) in layers {
                let look = looks[key] ?? .stopped
                size(layer, look, key: key)
                layer.backgroundColor = fill(look, key: key)
                layer.contents = bulletImage(key: key, look: look)
                layer.shadowColor = theme.glowColor.cgColor
                layer.shadowOpacity = look == .moving ? theme.glowOpacity : 0
            }
            CATransaction.commit()
        }
    }
    private var layers: [String: CALayer] = [:]
    /// New dots fade in (a train appearing); off while re-creating dots that were on screen a moment ago.
    var fadesIn = true
    private var looks: [String: TrainLook] = [:]
    /// The panel's base dot size in points (MapPanel.dotDiameter); each look is a multiple of it.
    private var dot: CGFloat = 6
    /// A station circle's diameter in points at this zoom (MapPanel), which a waiting train's bullet covers.
    private var circle: CGFloat = 8
    /// Screen pixels per point, for drawing the bullet images sharp.
    var scale: CGFloat = 2
    private let morphSeconds = 0.4
    /// route → (bullet color, letter color), from network.json (MapPanel.routeColors).
    var routeColors: [String: (NSColor, NSColor)] = [:]
    /// Trains standing at stations shown as their route's bullet: key → route.
    private var bullets: [String: String] = [:]
    /// The way each waiting train will leave, as an angle on screen (radians, in whole steps of `headingStep`).
    private var headings: [String: Int] = [:]
    private static let headingStep = CGFloat.pi / 36  // 5°: enough to follow the track, few enough images
    /// Bullet images by route, size and theme, drawn once.
    private var bulletImages: [String: CGImage] = [:]
    /// Bullets only where station circles are big enough to show them (the magnified map).
    private var usesBullets: Bool { circle >= 6 }

    /// Dot diameter for each look, in multiples of `dot`: moving dots are about a third larger than stopped ones.
    private static func diameter(_ look: TrainLook) -> CGFloat {
        switch look {
        case .moving: return 1.15
        case .stopped: return 0.85
        case .parked: return 0.7
        }
    }

    /// Carries out MotionPlanner's commands.
    ///
    /// - Parameters:
    ///   - toView: converts map units to this panel's points.
    ///   - dot: base marker size in points.
    ///   - animated: false for snapshots (no animations: traveling trains are drawn where they are now).
    func apply(_ commands: [TrainCommand], toView: (CGPoint) -> CGPoint, dot: CGFloat, circle: CGFloat, animated: Bool = true) {
        if dot != self.dot || circle != self.circle {
            self.dot = dot
            self.circle = circle
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (key, layer) in layers {
                let look = looks[key] ?? .stopped
                size(layer, look, key: key)
                layer.contents = bulletImage(key: key, look: look)
            }
            CATransaction.commit()
        }
        for command in commands {
            let animated = animated && isSeen(command, toView: toView)  // out of sight, everything happens at once
            switch command {
            case .place(let key, let point, let look, let route, let heading):
                let target = toView(point)
                var isNew = layers[key] == nil  // fading in: nothing to change from
                var layer = layers[key] ?? makeLayer(key, at: target, look: look, fadeIn: animated)
                let now = layer.presentation()?.position ?? layer.position  // where the dot is on screen
                if animated, distance(now, target) > TrainLayers.fadeDistance {
                    layer = replace(key, at: target, look: look)  // far: fade out here and in there
                    isNew = true
                }
                let slide = animated && distance(now, target) > 0.5 && distance(now, target) <= TrainLayers.fadeDistance
                layer.removeAnimation(forKey: "travel")
                layer.mask = nil  // standing still: never under a line
                CATransaction.begin()
                if slide {
                    CATransaction.setAnimationDuration(1.0)  // close: slide over instead of jumping
                } else {
                    CATransaction.setDisableActions(true)
                }
                layer.position = target
                CATransaction.commit()
                // A train standing at a station lights up its route's bullet (set before the look, which depends on it).
                let bullet = look != .moving && usesBullets ? route.flatMap { routeColors[$0] != nil ? $0 : nil } : nil
                // The heading on screen (the map may be flipped or scaled), rounded to a step.
                let step = bullet == nil ? nil : heading.map { h -> Int in
                    let a = toView(point), b = toView(CGPoint(x: point.x + h.dx, y: point.y + h.dy))
                    return Int((atan2(b.y - a.y, b.x - a.x) / TrainLayers.headingStep).rounded())
                }
                if bullets[key] != bullet || headings[key] != step {
                    bullets[key] = bullet
                    headings[key] = step
                    looks[key] = nil  // re-apply the look: bullet or dot
                }
                setLook(look, key: key, on: layer, animated: animated, isNew: isNew)

            case .travel(let key, let path, let duration):
                guard let first = path.first else { continue }
                let points = path.map(toView)
                var isNew = layers[key] == nil
                var layer = layers[key] ?? makeLayer(key, at: toView(first), look: .moving, fadeIn: animated)
                let now = layer.presentation()?.position ?? layer.position
                if animated, distance(now, points[0]) > TrainLayers.fadeDistance {
                    layer = replace(key, at: points[0], look: .moving)  // far from the glide's start: fade across
                    isNew = true
                }
                bullets[key] = nil
                headings[key] = nil
                setLook(.moving, key: key, on: layer, animated: animated, isNew: isNew)
                let start = layer.presentation()?.position ?? layer.position
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.position = animated ? points[points.count - 1] : points[0]  // where it ends up / where it is
                CATransaction.commit()
                guard animated, points.count > 1 || distance(start, points[0]) > 0.5 else { continue }

                // Start from where the dot is on screen right now, so it never jumps onto the path.
                let route = CGMutablePath()
                route.move(to: start)
                for p in (distance(start, points[0]) > 0.5 ? points : Array(points.dropFirst())) { route.addLine(to: p) }
                let glide = CAKeyframeAnimation(keyPath: "position")
                glide.path = route
                glide.calculationMode = .paced  // even spacing along the track's length…
                glide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)  // …with gentle start and stop
                glide.duration = duration
                // About 1.6 times its average speed in the middle, where easing in and out makes it fastest.
                let fastest = Polyline(points).length * 1.6 / CGFloat(max(duration, 0.1)) * scale
                glide.preferredFrameRateRange = simple || fastest > TrainLayers.fastPixels ? TrainLayers.fastFrames : TrainLayers.frames
                layer.add(glide, forKey: "travel")

                // Under an overpass: a mask hides the part of the dot inside the upper lines' bands. The bands stay put
                // on the map while the dot moves, so the mask moves the opposite way, in step with the glide.
                if !simple, let bands = overpasses?(path), let first = bands.first {
                    let origin = toView(.zero), scale = toView(CGPoint(x: 1, y: 0)).x - origin.x
                    var toPoints = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: origin.x, ty: origin.y)
                    let covered = bands.dropFirst().reduce(first) { $0.union($1) }.copy(using: &toPoints) ?? first
                    let everywhere = CGPath(rect: container.bounds.insetBy(dx: -2000, dy: -2000), transform: nil)
                    let half = layer.bounds.width / 2
                    // A container point q seen from the dot centered at p sits at q - p + half; the mask holds the
                    // container picture, so its offset is half - p.
                    func offset(_ p: CGPoint) -> CGPoint { CGPoint(x: half - p.x, y: half - p.y) }
                    let mask = CAShapeLayer()
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    mask.path = everywhere.subtracting(covered)
                    mask.anchorPoint = .zero
                    mask.bounds = .zero
                    mask.position = offset(points[points.count - 1])
                    layer.mask = mask
                    CATransaction.commit()
                    let follow = CGMutablePath()
                    let drawn = [start] + (distance(start, points[0]) > 0.5 ? points : Array(points.dropFirst()))
                    follow.move(to: offset(drawn[0]))
                    for p in drawn.dropFirst() { follow.addLine(to: offset(p)) }
                    let move = CAKeyframeAnimation(keyPath: "position")
                    move.path = follow
                    move.calculationMode = .paced
                    move.timingFunction = glide.timingFunction
                    move.duration = duration
                    move.preferredFrameRateRange = glide.preferredFrameRateRange  // in step with the dot
                    mask.add(move, forKey: "follow")
                } else {
                    layer.mask = nil
                }

            case .remove(let key):
                looks[key] = nil
                bullets[key] = nil
                headings[key] = nil
                guard let layer = layers.removeValue(forKey: key) else { continue }
                if animated { fadeOut(layer) } else { layer.removeFromSuperlayer() }
            }
        }
    }

    /// A dot further than this (in points) from where it must be fades out and back in there; a nearer one slides. Only
    /// small moves slide (between the circles of one station): a straight slide to the next station would cut across
    /// the map instead of following the line.
    private static let fadeDistance: CGFloat = 15

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }

    private func fadeOut(_ layer: CALayer) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(1.0)
        CATransaction.setCompletionBlock { layer.removeFromSuperlayer() }
        layer.opacity = 0
        CATransaction.commit()
    }

    /// Fades a train's dot out where it is and a new one in at `position`.
    private func replace(_ key: String, at position: CGPoint, look: TrainLook) -> CALayer {
        if let old = layers.removeValue(forKey: key) {
            old.removeAnimation(forKey: "travel")
            old.position = old.presentation()?.position ?? old.position
            fadeOut(old)
        }
        looks[key] = nil
        return makeLayer(key, at: position, look: look, fadeIn: true)
    }

    /// Removes every marker at once (before re-creating them, e.g. after a resize).
    func removeAll() {
        for layer in container.sublayers ?? [] { layer.removeFromSuperlayer() }  // the dots, and any copy still fading out
        layers.removeAll()
        looks.removeAll()
        bullets.removeAll()
        headings.removeAll()
    }

    // ---- Appearance ----

    private func makeLayer(_ key: String, at position: CGPoint, look: TrainLook, fadeIn: Bool) -> CALayer {
        let fadesIn = fadeIn && self.fadesIn
        let layer = DotLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        size(layer, look, key: key)
        layer.shadowColor = theme.glowColor.cgColor
        layer.shadowOffset = .zero
        layer.position = position
        layer.opacity = fadesIn ? 0 : 1
        container.addSublayer(layer)
        layers[key] = layer
        looks[key] = look
        CATransaction.commit()
        guard fadesIn else { return layer }
        CATransaction.begin()
        CATransaction.setAnimationDuration(1.0)
        layer.opacity = 1  // fade in where it is (no popping)
        CATransaction.commit()
        return layer
    }

    /// Sets the dot's size and outline for a look (animated if called inside an animated transaction). A train shown as
    /// its route's bullet has no dot of its own: the layer is the bullet image, with room round it for the point.
    private func size(_ layer: CALayer, _ look: TrainLook, key: String) {
        let bullet = look != .moving && bullets[key] != nil
        let d = bullet ? bulletSide : dot * TrainLayers.diameter(look)
        let bounds = CGRect(x: 0, y: 0, width: d, height: d)
        layer.bounds = bounds
        layer.cornerRadius = d / 2
        layer.borderColor = theme.trainBorder.cgColor
        layer.borderWidth = bullet ? 0 : max(d / 8, 0.75)
        layer.shadowRadius = d * 0.6
        layer.shadowPath = CGPath(ellipseIn: bounds, transform: nil)  // a known shape is much cheaper to shadow
    }

    /// The dot's color for a look: none for a train shown as its bullet (the image is the whole picture).
    private func fill(_ look: TrainLook, key: String) -> CGColor {
        look != .moving && bullets[key] != nil ? NSColor.clear.cgColor : theme.train(look).cgColor
    }

    // ---- Route bullets ----

    /// A waiting train's bullet: a little larger than the station circle it covers, so the white ring shows round it.
    private var bulletDiameter: CGFloat { circle * 1.22 }
    /// The bullet's image (and layer) is larger, with room on every side for the point.
    private var bulletSide: CGFloat { bulletDiameter * TrainLayers.pointReach * 2 }
    /// How far the point reaches from the bullet's center, in bullet diameters.
    private static let pointReach: CGFloat = 0.8

    /// The image for a train shown as its route's bullet, or nil (a plain dot).
    private func bulletImage(key: String, look: TrainLook) -> CGImage? {
        guard look != .moving, let route = bullets[key] else { return nil }
        let d = bulletDiameter, side = bulletSide
        let heading = headings[key]
        let cacheKey = "\(route)|\(Int((d * 10).rounded()))|\(scale)|\(theme.isLight)|\(heading.map(String.init) ?? "-")"
        if let image = bulletImages[cacheKey] { return image }
        let density = scale * TrainLayers.breathSwell  // sharp at the top of a breath, too
        let pixels = Int((side * density).rounded(.up))
        guard pixels > 0, let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: density, y: density)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let ring = max(d * 0.08, 1)
        let center = CGPoint(x: side / 2, y: side / 2)
        // On the light map, a thin gray outline round ring and point: white on the pale striped track (the Z's, the 6 and 7
        // express's), they couldn't be seen.
        let outline = theme.isLight ? max(d * 0.04, 0.4) : 0
        let outlineColor = NSColor(white: 0.35, alpha: 1)
        var point: NSBezierPath?
        if let heading {
            // The point: a white triangle from the tip to where its sides touch the ring, so ring and point make one
            // smooth teardrop.
            let a = CGFloat(heading) * TrainLayers.headingStep
            let r = (d - ring * 0.3) / 2, tip = d * TrainLayers.pointReach - outline, spread = acos(r / tip)
            // Its sides start on the bullet's edge: a circle's, or for an express variant the diamond's (its corners are 1.15
            // radii out, as RouteSymbolsView draws it), so the point grows out of it instead of floating beside it.
            func edge(_ angle: CGFloat) -> CGFloat {
                route.count == 2 && route.hasSuffix("X") ? r * 1.15 / (abs(cos(angle)) + abs(sin(angle))) : r
            }
            func at(_ angle: CGFloat, _ distance: CGFloat) -> CGPoint {
                CGPoint(x: center.x + cos(angle) * distance, y: center.y + sin(angle) * distance)
            }
            let path = NSBezierPath()
            path.move(to: at(a, tip))
            path.line(to: at(a + spread, edge(a + spread)))
            path.line(to: center)
            path.line(to: at(a - spread, edge(a - spread)))
            path.close()
            point = path
        }
        if outline > 0 {
            // Both shapes a little larger in gray, under the white ones.
            outlineColor.set()
            point?.lineWidth = outline * 2
            point?.lineJoinStyle = .round
            point?.stroke()
            RouteSymbolsView.draw(route, center: center, diameter: d - ring * 0.3 + outline * 2, colors: [route: (outlineColor, outlineColor)])
        }
        NSColor.white.setFill()
        point?.fill()
        // The white ring: the bullet drawn a ring-width larger in white first (a circle, or a diamond for 6X, 7X, FX).
        RouteSymbolsView.draw(route, center: center, diameter: d - ring * 0.3, colors: [route: (.white, .white)])
        RouteSymbolsView.draw(route, center: center, diameter: d - ring * 2, colors: routeColors)
        NSGraphicsContext.restoreGraphicsState()
        let image = ctx.makeImage()
        bulletImages[cacheKey] = image
        return image
    }


    /// Moving / stopped / parked: size and color change together over `morphSeconds`; between a dot and a bullet, one fades
    /// into the other (`crossFade`). `isNew`: a dot just made, which fades in as a whole.
    private func setLook(_ look: TrainLook, key: String, on layer: CALayer, animated: Bool, isNew: Bool = false) {
        let color = fill(look, key: key)
        if looks[key] == look, layer.backgroundColor == color { return }
        looks[key] = look
        CATransaction.begin()
        var morph = animated && !simple
        if morph, !isNew, (layer.contents != nil) != (bulletImage(key: key, look: look) != nil) {
            crossFade(from: layer)
            morph = false  // the layer takes its new look at once, fading in
        }
        CATransaction.setAnimationDuration(morph ? morphSeconds : 0)
        if !morph { CATransaction.setDisableActions(true) }
        size(layer, look, key: key)
        layer.contents = bulletImage(key: key, look: look)  // fades over the morph, from the dot to the bullet and back
        layer.contentsScale = scale * TrainLayers.breathSwell  // the bullet images' pixel density (see bulletImage)
        layer.backgroundColor = color
        layer.shadowOpacity = look == .moving ? theme.glowOpacity : 0
        layer.zPosition = look == .moving ? 2 : (look == .stopped ? 1 : 0)  // moving trains on top
        CATransaction.commit()
        breathe(layer, breathes(key))
    }

    /// From a dot to a bullet, or back: a copy of the train as it looks now fades out where it is, while the train's own
    /// layer, given its new look at its full size at once, fades in on top. (Stretching the one layer from the one into the
    /// other made the bullet vanish in a frame, the glow jump aside, and the mask cut a leaving dot in the wrong place.)
    private func crossFade(from layer: CALayer) {
        let now = layer.presentation() ?? layer, old = CALayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        old.bounds = layer.bounds
        old.position = now.position
        old.contents = layer.contents
        old.contentsScale = layer.contentsScale
        old.backgroundColor = layer.backgroundColor
        old.cornerRadius = layer.cornerRadius
        old.borderColor = layer.borderColor
        old.borderWidth = layer.borderWidth
        old.shadowColor = layer.shadowColor
        old.shadowOffset = layer.shadowOffset
        old.shadowOpacity = layer.shadowOpacity
        old.shadowRadius = layer.shadowRadius
        old.shadowPath = layer.shadowPath
        old.zPosition = layer.zPosition
        old.opacity = 0  // where it ends up
        container.insertSublayer(old, below: layer)
        CATransaction.commit()
        // Out and in together; the copy is removed when it's gone.
        CATransaction.begin()
        CATransaction.setCompletionBlock { old.removeFromSuperlayer() }
        let out = CABasicAnimation(keyPath: "opacity")
        out.fromValue = now.opacity  // from wherever a breath had it
        out.toValue = 0
        out.duration = morphSeconds
        out.preferredFrameRateRange = TrainLayers.frames
        old.add(out, forKey: "crossfade")
        let into = CABasicAnimation(keyPath: "opacity")
        into.fromValue = 0
        into.toValue = 1
        into.duration = morphSeconds
        into.timingFunction = CAMediaTimingFunction(name: .easeOut)
        into.preferredFrameRateRange = TrainLayers.frames
        layer.add(into, forKey: "crossfade")
        CATransaction.commit()
    }

    // ---- Breathing ----

    /// Seconds for one breath of a waiting train's bullet (swell and back).
    private static let breathSeconds: CFTimeInterval = 3.6
    /// How much a bullet grows at the top of a breath, and how far it fades (to 85%: never very see-through).
    private static let breathGrowth: CGFloat = 1.07
    private static let breathFade: Float = 0.15
    /// Bullet images are drawn this much sharper than the screen needs, so they stay crisp when they swell.
    private static let breathSwell: CGFloat = 1.1

    /// A waiting train's bullet breathes: it swells a little and fades slightly, then settles back, slowly. Kept cheap
    /// for the screen: the bullet is a finished image, so a breath only scales it and changes how strongly it is
    /// blended in, never redraws it; the animation asks for about 12 frames a second instead of the display's 60 to
    /// 120 (a slow breath looks the same); and every bullet keeps the same beat, so the map breathes as one. The fade
    /// is added to the layer's own opacity, so fading in and out still works on top of it.
    private func breathe(_ layer: CALayer, _ on: Bool) {
        guard on else { layer.removeAnimation(forKey: "breathe"); return }
        guard layer.animation(forKey: "breathe") == nil else { return }
        let ease = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, -TrainLayers.breathFade, 0]
        fade.isAdditive = true
        let swell = CAKeyframeAnimation(keyPath: "transform.scale")
        swell.values = [1, TrainLayers.breathGrowth, 1]
        for part in [fade, swell] {
            part.keyTimes = [0, 0.5, 1]
            part.timingFunctions = ease
        }
        let breath = CAAnimationGroup()
        breath.animations = [fade, swell]
        breath.duration = TrainLayers.breathSeconds
        breath.repeatCount = .infinity
        breath.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 12)
        // In step with every other bullet: each breath starts on a whole multiple of the period, so a new bullet
        // joins the beat partway through rather than starting its own.
        let now = layer.convertTime(CACurrentMediaTime(), from: nil)
        breath.beginTime = (now / TrainLayers.breathSeconds).rounded(.down) * TrainLayers.breathSeconds
        layer.add(breath, forKey: "breathe")
    }
}

/// A dot's layer. When one of its properties is set, it changes as Core Animation would have it (over the CATransaction's
/// duration), only at TrainLayers' frame rate instead of the display's.
private final class DotLayer: CALayer {
    override func action(forKey event: String) -> CAAction? {
        let action = super.action(forKey: event)
        guard let change = (action as? CAAnimation)?.copy() as? CAAnimation else { return action }
        change.preferredFrameRateRange = TrainLayers.frames
        return change
    }
}
