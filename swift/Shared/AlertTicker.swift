import AppKit
import QuartzCore

/// One line of moving text: a station's service alerts, where the next-train board has no room to write them out
/// (NextTrainsView). It holds still at the start, slides along until every alert has passed, and begins again; a text
/// that fits just stays put. With the Mac's "Reduce motion" setting it steps along a page at a time instead of sliding.
///
/// Each alert is drawn once, into an image; Core Animation then slides the images, so the app itself does no work while
/// the text moves (as with the trains' glides, TrainLayers).
final class AlertTicker: NSView {
    /// What it shows and how: the same again changes nothing, so the text doesn't start over at every update of the board.
    struct Content: Equatable {
        var alerts: [String]
        var size: CGSize
        var unit: CGFloat
        var theme: Theme
        var scale: CGFloat
        var reduceMotion: Bool
    }
    private(set) var content: Content?

    // ---- Timing and spacing (lengths in the board's units, NextTrainsView.unit) ----
    private static let holdSeconds = 3.0  // still at the start of each round, to begin reading
    private static let speed: CGFloat = 2.8  // units a second: about 7 letters, an easy pace across a room
    private static let pageSeconds = 6.0  // with Reduce motion: each page
    private static let gap: CGFloat = 2.5  // between two alerts, with a dot in the middle
    private static let fade: CGFloat = 0.7  // at both ends, so letters don't get cut off at a hard edge

    /// The opening the text is seen through (its mask fades both ends), and the long strip that slides behind it.
    private let opening = CALayer(), strip = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        opening.masksToBounds = true
        strip.anchorPoint = .zero
        opening.addSublayer(strip)
        layer?.addSublayer(opening)
    }

    required init?(coder: NSCoder) {
        fatalError("AlertTicker is created in code only")
    }

    /// Shows `content`; `draw` gives an alert's text, ready to draw (route symbols and all).
    func show(_ content: Content, draw: (String) -> NSAttributedString) {
        guard content != self.content else { return }
        self.content = content
        let unit = content.unit, height = content.size.height, scale = content.scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        strip.removeAllAnimations()
        strip.sublayers?.forEach { $0.removeFromSuperlayer() }
        opening.frame = CGRect(origin: .zero, size: content.size)

        // One image per alert. (Not one long image: with many alerts it would be larger than a layer can show.)
        let pieces = content.alerts.compactMap { AlertTicker.image(of: draw($0), height: height, scale: scale) }
        let fits = pieces.count == 1 && pieces[0].width <= content.size.width
        let start = fits ? 0 : unit * AlertTicker.fade  // clear of the faded end while it holds still
        let gap = unit * AlertTicker.gap
        let round = pieces.reduce(0) { $0 + $1.width + gap }  // one round: every alert and the gap after it
        // The alerts, then again as often as it takes to fill the line behind the last one: when the strip has moved by one
        // round it looks just as it did at the start, so it can begin again unnoticed.
        let copies = fits ? 1 : 1 + Int((content.size.width / max(round, 1)).rounded(.up))
        var x: CGFloat = 0
        for _ in 0..<copies {
            for piece in pieces {
                let text = CALayer()
                text.contents = piece.image
                text.contentsScale = scale
                text.frame = CGRect(x: x, y: 0, width: piece.width, height: height)
                strip.addSublayer(text)
                x += piece.width + gap
                if !fits {
                    let dot = CALayer(), d = unit * 0.22
                    dot.backgroundColor = content.theme.secondaryInk.cgColor
                    dot.cornerRadius = d / 2
                    dot.frame = CGRect(x: x - gap / 2 - d / 2, y: height / 2 - d / 2, width: d, height: d)
                    strip.addSublayer(dot)
                }
            }
        }
        strip.position = CGPoint(x: start, y: 0)
        opening.mask = fits ? nil : AlertTicker.fadedEnds(size: content.size, fade: unit * AlertTicker.fade)
        guard !fits, round > 0 else { return }

        let move = CAKeyframeAnimation(keyPath: "position.x")
        if content.reduceMotion {
            // Pages a little shorter than the line, so a word cut off at the end of one is whole on the next.
            let page = content.size.width * 0.8, pages = Int((round / page).rounded(.up))
            move.values = (0..<pages).map { start - CGFloat($0) * page }
            move.calculationMode = .discrete
            move.duration = Double(pages) * AlertTicker.pageSeconds
        } else {
            let sliding = Double(round / (unit * AlertTicker.speed))
            move.duration = AlertTicker.holdSeconds + sliding
            move.values = [start, start, start - round]
            move.keyTimes = [0, NSNumber(value: AlertTicker.holdSeconds / move.duration), 1]
            move.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        }
        move.repeatCount = .infinity
        move.isRemovedOnCompletion = false
        strip.add(move, forKey: "slide")
    }

    /// Text drawn on one line, as an image `height` points tall.
    private static func image(of text: NSAttributedString, height: CGFloat, scale: CGFloat) -> (image: CGImage, width: CGFloat)? {
        let width = ceil(text.size().width) + 1
        guard let ctx = CGContext(data: nil, width: Int(width * scale), height: Int((height * scale).rounded(.up)), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Top to bottom, like the board, so the letters sit on the line just as they do when an alert is written out.
        ctx.translateBy(x: 0, y: CGFloat(ctx.height))
        ctx.scaleBy(x: scale, y: -scale)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        text.draw(with: CGRect(x: 0, y: 0, width: width + 10, height: height), options: [.usesLineFragmentOrigin])
        NSGraphicsContext.current = previous
        return ctx.makeImage().map { ($0, width) }
    }

    /// A mask that fades both ends of the line out.
    private static func fadedEnds(size: CGSize, fade: CGFloat) -> CALayer {
        let mask = CAGradientLayer(), clear = CGColor(gray: 0, alpha: 0), solid = CGColor(gray: 0, alpha: 1)
        mask.frame = CGRect(origin: .zero, size: size)
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        mask.colors = [clear, solid, solid, clear]
        let part = NSNumber(value: Double(fade / max(size.width, 1)))
        mask.locations = [0, part, NSNumber(value: 1 - part.doubleValue), 1]
        return mask
    }
}
