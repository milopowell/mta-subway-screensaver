import AppKit
import QuartzCore

/// Rain and snow over a map panel, above the map and under the trains, so a train or its bullet is never covered.
///
/// It's drawn in sheets, two or three deep: the nearer ones have larger, clearer drops and fall faster. A sheet is one small
/// picture (a tile) repeated over the panel, each row a step to the side of the one below, so drops don't keep falling down
/// the same tracks. After `rowCycle` rows the pattern repeats, so sliding it down by exactly that much and starting again looks
/// like endless rain. The tiles are drawn once and Core Animation does the sliding, like the trains' glides, so the
/// app itself does nothing while it falls.
final class WeatherLayer {
    let container = CALayer()

    private var weather = Weather.dry
    private var theme = Theme.dark
    private var scale: CGFloat = 2
    private var size: CGSize = .zero
    private var sheets: CALayer?

    /// Each row of tiles is this part of a tile further right than the row below, which brings it back in line after 5 rows.
    private static let rowStep: CGFloat = 2 / 5, rowCycle = 5
    /// How long rain or snow takes to come and go.
    private static let fade: TimeInterval = 3
    /// Falling is redrawn this often: smooth enough for something this faint, at half the work of the usual 60.
    private static let frameRate = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)

    /// One sheet: its tile's width in points, how many drops are on a tile, their size, how clear they are, and their speed.
    private struct Sheet {
        let tile: CGFloat
        let drops: Int
        let size: ClosedRange<CGFloat>  // a streak's length, or a flake's diameter
        let opacity: CGFloat
        let speed: CGFloat  // points per second
    }

    // The tiles differ in width so the sheets never line up the same way twice, which would show the pattern.
    private static func rain(_ intensity: Weather.Intensity) -> [Sheet] {
        let drops: CGFloat = [0.45, 1, 1.9][intensity.rawValue], clear: CGFloat = [0.8, 1, 1.15][intensity.rawValue]
        return [
            Sheet(tile: 300, drops: Int(26 * drops), size: 9...14, opacity: 0.26 * clear, speed: 420),
            Sheet(tile: 380, drops: Int(24 * drops), size: 14...22, opacity: 0.36 * clear, speed: 560),
            Sheet(tile: 460, drops: Int(16 * drops), size: 22...32, opacity: 0.44 * clear, speed: 720),
        ]
    }

    private static func snow(_ intensity: Weather.Intensity) -> [Sheet] {
        let drops: CGFloat = [0.45, 1, 1.9][intensity.rawValue]
        return [
            Sheet(tile: 300, drops: Int(26 * drops), size: 1.6...2.6, opacity: 0.45, speed: 22),
            Sheet(tile: 380, drops: Int(22 * drops), size: 2.6...3.8, opacity: 0.6, speed: 34),
            Sheet(tile: 460, drops: Int(14 * drops), size: 3.8...5.6, opacity: 0.7, speed: 50),
        ]
    }

    /// Shows `weather`, fading from what was shown before. Does nothing if nothing changed.
    func show(_ weather: Weather, animated: Bool) {
        guard weather != self.weather else { return }
        self.weather = weather
        rebuild(fade: animated)
    }

    /// The panel's size, the screen's pixels per point, and the theme.
    func layout(size: CGSize, scale: CGFloat, theme: Theme) {
        guard size != self.size || scale != self.scale || theme != self.theme else { return }
        (self.size, self.scale, self.theme) = (size, scale, theme)
        rebuild(fade: false)
    }

    private func rebuild(fade: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let old = sheets
        sheets = nil
        if !weather.isDry, size.width > 0, size.height > 0 {
            let new = CALayer()
            new.frame = CGRect(origin: .zero, size: size)
            if let rain = weather.rain { Self.rain(rain).enumerated().forEach { new.addSublayer(sheet($1, snow: false, seed: $0)) } }
            if let snow = weather.snow { Self.snow(snow).enumerated().forEach { new.addSublayer(sheet($1, snow: true, seed: 10 + $0)) } }
            container.addSublayer(new)
            sheets = new
            if fade { new.add(Self.fading(from: 0, to: 1), forKey: "fade") }
        }
        guard let old else { return }
        guard fade else { old.removeFromSuperlayer(); return }
        let from = old.presentation()?.opacity ?? 1
        old.opacity = 0
        CATransaction.setCompletionBlock { old.removeFromSuperlayer() }
        old.add(Self.fading(from: from, to: 0), forKey: "fade")
    }

    private static func fading(from: Float, to: Float) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = fade
        return animation
    }

    /// One sheet, covering the panel however it's tilted and wherever it is in its slide.
    private func sheet(_ sheet: Sheet, snow: Bool, seed: Int) -> CALayer {
        // Drops shrink on a small panel (the thumbnail in System Settings), where full-size ones would look like sticks.
        let unit = min(max(size.height / 800, 0.5), 1.25)
        let tile = (sheet.tile * unit).rounded()
        let image = tileImage(sheet, side: tile, unit: unit, snow: snow, seed: seed)
        // Rain leans with the wind; snow leans a little and also sways.
        let lean: CGFloat = snow ? 0.06 : 0.16
        let sway: CGFloat = snow ? 14 * unit : 0
        let reach = hypot(size.width, size.height) + 2 * sway  // covers the panel at any angle
        let across = Int((reach / tile).rounded(.up))  // tiles that cover the panel
        let columns = across + 1, rows = across + Self.rowCycle  // more of them, for the steps to the side and the slide

        let tilted = CALayer()  // holds the angle; what's inside only ever falls straight down
        tilted.position = CGPoint(x: size.width / 2, y: size.height / 2)
        tilted.bounds = CGRect(x: 0, y: 0, width: CGFloat(across) * tile, height: CGFloat(across) * tile)
        tilted.transform = CATransform3DMakeRotation(-lean, 0, 0, 1)
        let sliding = CALayer()
        sliding.frame = tilted.bounds
        for row in 0..<rows {
            let step = (CGFloat(row) * Self.rowStep).truncatingRemainder(dividingBy: 1)
            for column in 0..<columns {
                let piece = CALayer()
                piece.frame = CGRect(x: (CGFloat(column) - 1 + step) * tile, y: CGFloat(row) * tile, width: tile, height: tile)
                piece.contents = image  // the same picture for every piece: held in memory once
                piece.contentsScale = scale
                sliding.addSublayer(piece)
            }
        }
        tilted.addSublayer(sliding)

        let fall = CABasicAnimation(keyPath: "transform.translation.y")
        fall.fromValue = 0
        fall.toValue = -tile * CGFloat(Self.rowCycle)
        fall.duration = Double(sheet.tile / sheet.speed) * Double(Self.rowCycle)
        fall.repeatCount = .infinity
        fall.isRemovedOnCompletion = false
        fall.preferredFrameRateRange = Self.frameRate
        sliding.add(fall, forKey: "fall")
        if sway > 0 {
            let swing = CABasicAnimation(keyPath: "transform.translation.x")
            swing.fromValue = -sway
            swing.toValue = sway
            swing.duration = 5 + Double(seed % 3) * 1.7  // each sheet at its own pace
            swing.autoreverses = true
            swing.repeatCount = .infinity
            swing.isRemovedOnCompletion = false
            swing.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            swing.preferredFrameRateRange = Self.frameRate
            sliding.add(swing, forKey: "sway")
        }
        return tilted
    }

    /// Draws a tile: drops at random places, and any that crosses an edge again where the next tile takes over (a step to the
    /// side in the rows above and below), so tiles join unseen.
    private func tileImage(_ sheet: Sheet, side: CGFloat, unit: CGFloat, snow: Bool, seed: Int) -> CGImage? {
        let pixels = Int(side * scale)
        guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.scaleBy(x: CGFloat(pixels) / side, y: CGFloat(pixels) / side)
        ctx.setLineCap(.round)
        let color = theme.precipitation(snow: snow)
        var random = Random(seed: UInt64(seed + 1))
        for _ in 0..<sheet.drops {
            let x = random.next(in: 0...side), y = random.next(in: 0...side)
            let length = random.next(in: sheet.size) * unit, alpha = sheet.opacity * random.next(in: 0.6...1)
            for row in [-1, 0, 1] as [CGFloat] {
                let dy = row * side
                guard y + dy > -length, y + dy < side + length else { continue }
                for column in [-2, -1, 0, 1, 2] as [CGFloat] {
                    let dx = (column + row * Self.rowStep) * side
                    guard x + dx > -length, x + dx < side + length else { continue }
                    if snow {
                        flake(ctx, at: CGPoint(x: x + dx, y: y + dy), diameter: length, color: color.withAlphaComponent(alpha))
                    } else {
                        streak(ctx, from: CGPoint(x: x + dx, y: y + dy), length: length, width: 0.7 + length / 45,
                               color: color.withAlphaComponent(alpha))
                    }
                }
            }
        }
        return ctx.makeImage()
    }

    /// A falling drop: a thin line, clear at the bottom and fading out behind it.
    private func streak(_ ctx: CGContext, from: CGPoint, length: CGFloat, width: CGFloat, color: NSColor) {
        guard let fade = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    colors: [color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1]) else { return }
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: CGRect(x: from.x - width / 2, y: from.y, width: width, height: length),
                           cornerWidth: width / 2, cornerHeight: width / 2, transform: nil))
        ctx.clip()
        ctx.drawLinearGradient(fade, start: from, end: CGPoint(x: from.x, y: from.y + length), options: [])
        ctx.restoreGState()
    }

    /// A snowflake: a small round dot with a soft edge.
    private func flake(_ ctx: CGContext, at center: CGPoint, diameter: CGFloat, color: NSColor) {
        guard let soft = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    colors: [color.cgColor, color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray,
                                    locations: [0, 0.45, 1]) else { return }
        ctx.drawRadialGradient(soft, startCenter: center, startRadius: 0, endCenter: center, endRadius: diameter / 2 * 1.2, options: [])
    }

    /// Random numbers that come out the same every time, so a snapshot can be compared with an earlier one.
    private struct Random {
        private var state: UInt64
        init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 }
        mutating func next(in range: ClosedRange<CGFloat>) -> CGFloat {
            state = state &+ 0x9E37_79B9_7F4A_7C15  // SplitMix64
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return range.lowerBound + CGFloat(Double(z >> 11) / Double(1 << 53)) * (range.upperBound - range.lowerBound)
        }
    }
}
