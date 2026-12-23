import AppKit
import QuartzCore

/// The screensaver's picture, used by both the preview app and the `.saver`.
///
/// Layout on a wide screen (`layout()`):
/// ```
/// ┌──────────────┬──────────────────┐
/// │              │  magnified map   │  ← framed around the home stations
/// │  full map    │  (zoomPanel)     │
/// │ (fullPanel)  │                  │
/// │  dashed box  ├──────────────────┤
/// │  = zoom area │  next trains     │  ← as tall as its content; tram button = home-station picker
/// └──────────────┴──────────────────┘     (preview app only)
/// ```
/// On a narrow view only the full map is shown.
///
/// Close-up layout (`SubwaySettings.Layout.closeUp`):
/// ```
/// ┌──────────────────────────────────┐
/// │                                  │
/// │   one section of the map at a    │  ← the full map (fullPanel) is hidden here and gets
/// │   readable zoom (zoomPanel)      │    no trains
/// │                                  │
/// │ ┌─────────────┐                  │
/// │ │ next trains │                  │
/// │ └─────────────┘                  │
/// └──────────────────────────────────┘
/// ```
///
/// Motion: once a second MotionPlanner checks every train against its predicted timetable and, when one
/// sets off, hands Core Animation the whole hop as a single glide along the track (on the graphics chip). The feeds are downloaded
/// every 30 s in the background, shared by all views (FeedHub; `start()` / `stop()`).
final class SubwayView: NSView {
    /// Where the bundled resources live: the app's bundle in the preview app, the `.saver` bundle in the
    /// screensaver. (`Bundle.main` would be macOS's screensaver host in the second case, not ours.)
    static let resources = Bundle(for: SubwayView.self)

    // ---- Settings ----
    /// Seconds between position updates (Core Animation fills in the motion in between).
    var tick: TimeInterval = 1.0
    /// For testing: feeds treated as failed in every round after the first ("all" = every feed).
    var simulatedOutage: Set<String> = []
    /// For testing: no live data at all, from the first round (as when starting without internet).
    var simulatedOfflineStart = false
    /// For testing, in snapshots: how long ago `simulatedOutage` began. Past the stale limit (5 minutes), those lines
    /// have no data left and run from the timetable.
    var simulatedOutageAge: Double = 120
    /// For testing: replay recorded history (the time-lapse) even while live data is available. Otherwise the
    /// time-lapse only takes over when live data is unavailable (every feed failing), as a backup.
    var forceTimeLapse = false {
        didSet { if tickTimer != nil { startTicking() } }
    }
    /// The magnified map is at least this many map units wide (a station circle is 8.2), for context.
    var zoomMinWidth: CGFloat = 300
    /// For snapshots: service alerts to show instead of the shared download loop's (FeedHub.alerts).
    var alertsOverride: [ServiceAlert]?
    /// For testing on a dry day: weather to show instead of the real one (nil = what's falling in New York).
    var weatherOverride: Weather?
    /// Burn-in protection, for the screensaver: the whole view moves a few points every few minutes (see `drift`).
    var driftsAgainstBurnIn = false { didSet { needsLayout = true } }
    /// Show the status line (time, counts, data age, CPU): useful in the preview app; off in the screensaver.
    var showsStatus = false { didSet { statusLayer.isHidden = !showsStatus } }

    // ---- Parts ----
    let settings: SubwaySettings
    private let document: MapDocument?
    private let network: SubwayNetwork?
    private let locator: Locator?
    private let planner: MotionPlanner?
    /// The timetable: lines without live data run from it (nil for an export made before it was added).
    private let schedule: Schedule?
    /// What actually happened over the last half hour (recorded from every download), and its replay.
    private let history: TripHistory?
    private let timeLapse: TimeLapse?
    /// True while the time-lapse (not the live planner) is moving the dots.
    private var showingTimeLapse = false
    /// When the next-train board was last refreshed (the time-lapse ticks four times a second; the board needn't).
    private var boardUpdatedAt = -Double.infinity
    private var fullPanel: MapPanel?
    private var zoomPanel: MapPanel?
    private let nextTrains = NextTrainsView()
    /// The glass the board sits on in the close-up (Board: Glass or Clear glass), holding the board; nil when solid.
    private var boardGlass: NSView?
    /// Where layout() last put the board, so a change of board style or tint can re-place it without a full layout.
    private var boardPlacement: (frame: CGRect, closeUp: Bool)?
    private let statusLayer = CATextLayer()
    /// "Live data unavailable since …": shown only when every feed fails (also in the screensaver).
    private let offlineLayer = CATextLayer()
    /// "Time-lapse 20× (testing) · 2:41 PM": which moment a forced time-lapse is showing.
    private let modeLayer = CATextLayer()
    private var pickerButton: NSButton?

    /// The colors and map in use, chosen from the Appearance setting by `applyTheme()`.
    private(set) var theme: Theme = .dark
    /// The exported maps, by resource name (map_black, map_light), loaded when first needed.
    private var documents: [String: MapDocument] = [:]

    // ---- Live state ----
    /// Each feed's last good download (see FeedCache): a feed that fails briefly keeps its trains on screen.
    private var feedCache: FeedCache?
    private var reduceMotionObserver: NSObjectProtocol?
    /// Display sleep and wake (see `pauseWhileDisplaySleeps`).
    private var displayObservers: [NSObjectProtocol] = []
    /// True while downloads and updates are paused because the display is asleep; they resume when it wakes.
    private var pausedForDisplaySleep = false
    /// Burn-in protection: how far the view moves from its home position (points), how often it moves on to the next
    /// position, and how long each move takes. The positions go round a small circle in 8 steps.
    private static let driftRadius: CGFloat = 6
    private static let driftEvery: Double = 240
    private static let driftSeconds: Double = 20
    private var driftStep = 0
    private var driftedAt = Date().timeIntervalSince1970
    /// A note when the bundled timetable is about to run out, or has (see `updateExpiryNote`).
    private let expiryLayer = CATextLayer()
    /// Shown in the middle of the screen instead of a black one when the map or the network data is missing or can't
    /// be read (see `problem`).
    private let problemLayer = CATextLayer()
    private var liveTrips: [Trip] = []
    /// The trains shown this tick: live, plus scheduled ones on lines without live data (see `trains(now:)`).
    private var shownTrips: [Trip] = []
    /// The timetable's trains for those lines, as last built (see `trains(now:)`).
    private var scheduledTrips: (feeds: Set<String>, at: Double, trips: [Trip])?
    /// Per home station: the routes the timetable has stopping there within half an hour of `at` (for its alerts),
    /// looked up again every 5 minutes.
    private var scheduledRoutes: [String: (at: Double, routes: Set<String>)] = [:]
    /// When each line was last known to serve each home station (station → route → time), for the same alerts.
    private var servedAt: [String: [String: Double]] = [:]
    private var fetchedAt: Double = 0
    private var tickTimer: Timer?
    /// This view's subscription to the shared downloads (FeedHub), while started.
    private var feedSubscription: UUID?
    /// Forces the pixel scale (for snapshots without a window); nil = use the screen's.
    private var forcedScale: CGFloat?
    private var cpuSample = (cpu: SubwayView.processCPUSeconds(), wall: CFAbsoluteTimeGetCurrent())

    /// - Parameters:
    ///   - settings: where home stations are stored.
    ///   - allowsInteraction: show the home-station picker button (the screensaver can't be clicked, so it's off there).
    init(frame: NSRect, settings: SubwaySettings = SubwaySettings(), allowsInteraction: Bool = false) {
        self.settings = settings
        document = SubwayView.resources.url(forResource: "map_black", withExtension: "pdf").flatMap(MapDocument.init)
        do {
            let net = try SubwayNetwork.loadBundled()
            network = net
            let loc = Locator(network: net)
            locator = loc
            planner = MotionPlanner(locator: loc)
            let lapse = TimeLapse(locator: loc)
            timeLapse = lapse
            history = TripHistory(platforms: net.platforms, keep: lapse.window + 120)
            schedule = Schedule.loadBundled()
        } catch {
            NSLog("SubwayView: couldn't load network.json: %@", error.localizedDescription)
            network = nil
            locator = nil
            planner = nil
            schedule = nil
            timeLapse = nil
            history = nil
        }
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        if let document {
            let full = MapPanel(document: document), zoom = MapPanel(document: document)
            full.dotRange = 6...10  // base marker size in points
            zoom.dotRange = 8...14  // a little bigger when magnified
            if let units = network?.settings.trainDotUnits { full.dotUnits = units; zoom.dotUnits = units }
            layer?.insertSublayer(full.root, at: 0)  // below the subviews (next-train panel, button)
            layer?.insertSublayer(zoom.root, at: 1)
            fullPanel = full
            zoomPanel = zoom
            applyReduceMotion()
            // Follow the Accessibility setting when it changes.
            reduceMotionObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.applyReduceMotion() } }
            pauseWhileDisplaySleeps()
        } else {
            NSLog("SubwayView: map_black.pdf not found in %@. Run the notebook's §8 export, then rebuild.",
                  SubwayView.resources.bundlePath)
        }
        if let network {
            nextTrains.routeColors = network.routes.mapValues { (NSColor(hex: $0.color), NSColor(hex: $0.textColor)) }
            for panel in [fullPanel, zoomPanel] {  // trains pass under overpasses on the map
                panel?.overpasses = { [weak locator = self.locator] path in locator?.overpasses(path: path) ?? [] }
                panel?.routeColors = nextTrains.routeColors  // trains waiting at stations show their route's bullet
            }
        }
        addSubview(nextTrains)

        statusLayer.fontSize = 11
        statusLayer.foregroundColor = NSColor.white.cgColor
        statusLayer.backgroundColor = NSColor(white: 0, alpha: 0.7).cgColor
        statusLayer.isHidden = true
        statusLayer.zPosition = 10
        layer?.addSublayer(statusLayer)

        for note in [offlineLayer, modeLayer, expiryLayer] {  // small notes in the top-right corner
            note.fontSize = 12
            note.foregroundColor = NSColor(white: 0.8, alpha: 1).cgColor
            note.backgroundColor = NSColor(white: 0, alpha: 0.7).cgColor
            note.cornerRadius = 4
            note.alignmentMode = .center
            note.anchorPoint = CGPoint(x: 1, y: 1)  // positioned by its top-right corner
            note.isHidden = true
            note.zPosition = 10
            layer?.addSublayer(note)
        }

        if let network {
            feedCache = FeedCache(feeds: network.settings.feeds, keepFor: network.settings.staleAfterS)
        }

        if allowsInteraction { addPickerButton() }
        if let document { documents[Theme.dark.mapResource] = document }
        applyTheme(force: true)
        if let problem { showProblem(problem) }
    }

    /// What's wrong, if this copy can't show the map: the files the notebook exports are bundled in when the app or
    /// screensaver is built, so a build made before running the notebook (or from a damaged export) has none.
    private var problem: (title: String, detail: String)? {
        let fix = "Run the setup again: in the project's folder, run  zsh tools/setup.sh  in Terminal. It "
            + "rebuilds the map and data and reinstalls the screensaver."
        if document == nil {
            return ("The subway map is missing", "This copy was built without the map. " + fix)
        }
        if network == nil {
            return ("The subway data is missing or damaged", "This copy can't read its station and track data. " + fix)
        }
        return nil
    }

    private func showProblem(_ problem: (title: String, detail: String)) {
        let text = NSMutableAttributedString(string: problem.title + "\n\n", attributes: [
            .font: NSFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor: NSColor.white])
        text.append(NSAttributedString(string: problem.detail, attributes: [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor(white: 0.8, alpha: 1)]))
        problemLayer.string = text
        problemLayer.isWrapped = true
        problemLayer.alignmentMode = .center
        problemLayer.zPosition = 20
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(problemLayer)
    }

    // ---- Appearance ----

    /// Picks the theme from the Appearance setting (and the Mac's appearance, or the time of day) and, when it
    /// changes, recolors everything and redraws the map in the matching colors.
    func applyTheme(force: Bool = false) {
        let wanted: Theme
        switch settings.appearance {
        case .dark: wanted = .dark
        case .light: wanted = .light
        case .system: wanted = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua ? .light : .dark
        case .timeOfDay:
            let hour = Calendar.current.component(.hour, from: Date())
            wanted = (SubwaySettings.dayStartHour..<SubwaySettings.dayEndHour).contains(hour) ? .light : .dark
        }
        guard force || wanted != theme else { return }
        theme = wanted
        if documents[wanted.mapResource] == nil {
            documents[wanted.mapResource] = SubwayView.resources.url(forResource: wanted.mapResource, withExtension: "pdf")
                .flatMap(MapDocument.init)
        }
        let map = documents[wanted.mapResource]  // nil: an old export without the light map; keep the black one
        for panel in [fullPanel, zoomPanel].compactMap({ $0 }) {
            if let map { panel.document = map }
            panel.theme = wanted
        }
        nextTrains.theme = wanted
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = wanted.background.cgColor
        statusLayer.foregroundColor = wanted.ink.cgColor
        statusLayer.backgroundColor = wanted.noteBackground.cgColor
        for note in [offlineLayer, modeLayer, expiryLayer] {
            note.foregroundColor = wanted.noteInk.cgColor
            note.backgroundColor = wanted.noteBackground.cgColor
        }
        CATransaction.commit()
        pickerButton?.contentTintColor = wanted.ink
        pickerButton?.layer?.backgroundColor = (wanted.isLight ? NSColor(white: 1, alpha: 0.9) : NSColor(white: 0.18, alpha: 0.9)).cgColor
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if settings.appearance == .system { applyTheme() }
    }

    /// Call after changing the appearance in the settings.
    func settingsChanged() {
        applyTheme()
        FeedHub.shared.fetchesAlerts = settings.showsAlerts
        FeedHub.shared.fetchesWeather = settings.showsWeather
        if let boardPlacement { placeBoard(boardPlacement.frame, closeUp: boardPlacement.closeUp) }
        if network != nil { updateBoards(now: Date().timeIntervalSince1970) }  // alerts turned on or off
    }

    // ---- The board's glass ----

    /// Puts the next-train board at `frame`, on glass or on its own background as the Board setting says. Glass is for
    /// the close-up only, where the board floats over the map; in the split layout it sits beside the map, with nothing
    /// behind it to see through.
    ///
    /// Clear glass is drawn by the board itself (the map shows through, unblurred, under a tint and the text backdrops)
    /// rather than with Apple's clear glass style, which the screensaver drew like regular glass: a screensaver's window
    /// is never the active one.
    /// The board can grow up to this tall.
    private var boardMaxHeight: CGFloat { bounds.height * 0.7 }

    /// The board's height after its service alerts changed. In the close-up the board floats over the map, so only the
    /// board is resized (a full layout would recreate every train dot); in the split layout its height sets the
    /// magnified map's, so the whole view is laid out again.
    private func refitBoard() {
        guard let (frame, closeUp) = boardPlacement else { return }
        guard closeUp else { needsLayout = true; return }
        placeBoard(CGRect(x: frame.minX, y: frame.minY, width: frame.width,
                          height: boardHeight(width: frame.width, maxHeight: boardMaxHeight)), closeUp: true)
    }

    private func placeBoard(_ frame: CGRect, closeUp: Bool) {
        boardPlacement = (frame, closeUp)
        let style = closeUp ? settings.boardStyle : .solid
        guard style == .glass else {
            if let glass = boardGlass {
                addSubview(nextTrains)  // takes the board out of the glass
                glass.removeFromSuperview()
                boardGlass = nil
            }
            nextTrains.autoresizingMask = []
            nextTrains.frame = frame
            styleAsCard(nextTrains.layer, closeUp)
            let clear = style == .clearGlass
            nextTrains.backgroundAlpha = clear ? CGFloat(settings.boardTint) : 1
            nextTrains.textBackdrops = clear && settings.boardBackdrops
            return
        }
        let glass = boardGlass ?? makeGlass()
        boardGlass = glass
        glass.isHidden = false
        glass.frame = frame
        glass.appearance = NSAppearance(named: theme.isLight ? .aqua : .darkAqua)  // the glass follows the theme
        let tint = CGFloat(settings.boardTint)
        if #available(macOS 26.0, *), let glass = glass as? NSGlassEffectView {
            glass.style = .regular
            glass.cornerRadius = 8
            glass.tintColor = tint > 0 ? theme.background.withAlphaComponent(tint) : nil
            nextTrains.backgroundAlpha = 0
        } else if let glass = glass as? NSVisualEffectView {
            glass.material = theme.isLight ? .popover : .hudWindow
            glass.layer?.cornerRadius = 8
            glass.layer?.masksToBounds = true
            nextTrains.backgroundAlpha = tint  // tints the blur, as the glass's tint color does on macOS 26
        }
        nextTrains.textBackdrops = false
        nextTrains.frame = glass.bounds
        nextTrains.autoresizingMask = [.width, .height]
        nextTrains.layer?.borderWidth = 0  // the glass draws its own edge
    }

    /// Liquid Glass on macOS 26 and later; before that, a blur of the map behind the board.
    private func makeGlass() -> NSView {
        let glass: NSView
        if #available(macOS 26.0, *) {
            let liquid = NSGlassEffectView()
            liquid.contentView = nextTrains
            glass = liquid
        } else {
            let blur = NSVisualEffectView()
            blur.blendingMode = .withinWindow  // blurs the map in this window, not what's behind the window
            blur.state = .active
            blur.wantsLayer = true
            blur.addSubview(nextTrains)
            glass = blur
        }
        addSubview(glass)
        return glass
    }

    required init?(coder: NSCoder) {
        fatalError("SubwayView is created in code only")
    }

    // ---- Start / stop (the screensaver calls these from startAnimation/stopAnimation) ----

    /// Starts receiving feed downloads (shared with any other SubwayView, see FeedHub) and moving trains.
    func start() {
        guard let network, feedSubscription == nil else { return }
        FeedHub.shared.fetchesAlerts = settings.showsAlerts
        FeedHub.shared.fetchesWeather = settings.showsWeather
        var round = 0
        feedSubscription = FeedHub.shared.subscribe(settings: network.settings) { [weak self] fresh, at in
            guard let self else { return }
            var fresh = self.simulatedOfflineStart ? [:] : fresh
            if round > 0, !self.simulatedOutage.isEmpty {
                fresh = fresh.filter { !self.simulatedOutage.contains($0.key) && !self.simulatedOutage.contains("all") }
            }
            round += 1
            self.receive(fresh, at: at)
            if self.tickTimer == nil { self.startTicking() }
        }
    }

    /// Takes in a download round: fresh feeds replace their old data, failed ones keep it for a while.
    private func receive(_ fresh: [String: [Trip]], at: Double) {
        guard var cache = feedCache else { return }
        cache.receive(fresh, at: at)
        feedCache = cache
        liveTrips = cache.trips
        fetchedAt = cache.lastSuccess ?? at
        if !fresh.isEmpty {  // a round where nothing downloaded tells us nothing about what happened
            history?.observe(cache.trips, at: at, downloaded: Set(fresh.keys))
        }
        if !cache.failed.isEmpty {
            NSLog("SubwayView: holding previous data for %@", cache.failed.joined(separator: ", "))
        }
        updateOfflineNote()
        updateExpiryNote(now: at)
    }

    /// The bundled timetable (the notebook's export) is valid until a date; after it, new stopping patterns are
    /// unknown and offline service follows an old timetable. From two weeks before that date, a corner note says so,
    /// with what to do: the screensaver can't refresh its own data.
    private func updateExpiryNote(now: Double) {
        guard let end = network?.meta.feedEndDate, end.count == 8,
              let year = Int(end.prefix(4)), let month = Int(end.dropFirst(4).prefix(2)), let day = Int(end.suffix(2)),
              let last = Calendar.current.date(from: DateComponents(year: year, month: month, day: day)) else { return }
        let ends = last.addingTimeInterval(86_400)  // valid through its last day
        let date = DateFormatter.localizedString(from: last, dateStyle: .medium, timeStyle: .none)
        let text: String?
        if now >= ends.timeIntervalSince1970 {
            text = "Timetable out of date since \(date)  ·  run the setup again to refresh it"
        } else if now >= ends.timeIntervalSince1970 - 14 * 86_400 {
            text = "Timetable ends \(date)  ·  run the setup again to refresh it"
        } else {
            text = nil
        }
        expiryLayer.isHidden = text == nil
        if let text, expiryLayer.string as? String != text {
            expiryLayer.string = text
            fitNote(expiryLayer)
        }
    }

    private func updateOfflineNote() {
        guard let cache = feedCache else { return }
        let scheduled = scheduledFeeds
        if schedule != nil, !scheduled.isEmpty, !cache.isOffline || scheduled.count < cache.feeds.count {
            // Some lines only: name them as their bullets do, by feed ("A C E S · L"; S = the Rockaway shuttle).
            let lines = cache.feeds.filter { scheduled.contains($0) }.map { feed in
                var names: [String] = []
                for route in (schedule?.feedOf ?? [:]).filter({ $0.value == feed }).keys.sorted(by: { ($0.count, $0) < ($1.count, $1) })
                where !route.hasSuffix("X") {
                    let name = RouteSymbolsView.label(for: route)
                    if !names.contains(name) { names.append(name) }
                }
                return names.joined(separator: " ")
            }
            offlineLayer.string = "Scheduled service on \(lines.joined(separator: " · "))  ·  live data unavailable"
            offlineLayer.isHidden = false
            fitNote(offlineLayer)
            return
        }
        guard cache.isOffline else {
            offlineLayer.isHidden = true
            return
        }
        if let since = cache.lastSuccess {
            let time = DateFormatter.localizedString(from: Date(timeIntervalSince1970: since), dateStyle: .none,
                                                     timeStyle: .short)
            offlineLayer.string = "Live data unavailable since \(time)"
        } else {
            offlineLayer.string = "Live data unavailable"
        }
        if schedule != nil, !scheduled.isEmpty {
            offlineLayer.string = (offlineLayer.string as? String ?? "") + "  ·  scheduled service"
        }
        if showingTimeLapse, let timeLapse {
            offlineLayer.string = (offlineLayer.string as? String ?? "")
                + String(format: "  ·  replaying the last %.0f min", min(timeLapse.window, timeLapse.recorded(history!)) / 60)
        }
        offlineLayer.isHidden = false
        fitNote(offlineLayer)
    }

    deinit {
        if let reduceMotionObserver { NSWorkspace.shared.notificationCenter.removeObserver(reduceMotionObserver) }
        for observer in displayObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    /// Nothing is seen while the display sleeps, but macOS may leave the screensaver running until the Mac is woken
    /// (measured on 2 November 2026: it kept updating at about 1% of a core with the display dark). So downloads and
    /// updates pause when the display sleeps and resume when it wakes; the trains then catch up, as after any gap in
    /// the data.
    private func pauseWhileDisplaySleeps() {
        let center = NSWorkspace.shared.notificationCenter
        displayObservers = [
            center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.feedSubscription != nil else { return }
                    self.stop()
                    self.pausedForDisplaySleep = true
                    NSLog("SubwayView: display asleep, paused")
                }
            },
            center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.pausedForDisplaySleep else { return }
                    self.pausedForDisplaySleep = false
                    NSLog("SubwayView: display awake, resuming")
                    self.start()
                }
            },
        ]
    }

    /// Burn-in protection (`driftsAgainstBurnIn`, the screensaver): every `driftEvery` seconds the whole view glides to
    /// the next of 8 positions on a circle `driftRadius` points across, over `driftSeconds`. The map, the trains, the
    /// board and the notes all move together, so nothing bright stays on the same pixels for hours (OLED displays can
    /// keep a faint ghost of a picture shown unchanged for a long time). Far too slow to notice, and cheap: a few
    /// points over 20 seconds at about 10 frames a second, once every 4 minutes. Only in the close-up, where the map
    /// fills the screen and is drawn a little larger than it (see `layout`), so no gap opens at an edge.
    private func drift(now: Double) {
        driftedAt = now
        guard driftsAgainstBurnIn, settings.layout == .closeUp, let layer else { return }
        driftStep = (driftStep + 1) % 8
        let to = driftOffset(driftStep)
        let move = CABasicAnimation(keyPath: "sublayerTransform")
        move.fromValue = layer.presentation()?.sublayerTransform ?? layer.sublayerTransform
        move.toValue = to
        move.duration = Self.driftSeconds
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        move.preferredFrameRateRange = CAFrameRateRange(minimum: 5, maximum: 15, preferred: 10)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.sublayerTransform = to
        CATransaction.commit()
        layer.add(move, forKey: "drift")
    }

    /// The view's move for drift position `step` (of 8 round the circle).
    private func driftOffset(_ step: Int) -> CATransform3D {
        let angle = Double(step) * .pi / 4
        return CATransform3DMakeTranslation(Self.driftRadius * cos(angle), Self.driftRadius * sin(angle), 0)
    }

    /// For testing: jump to drift position `step` at once (snapshots show where everything is at each position).
    func setDriftPosition(_ step: Int) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.sublayerTransform = driftOffset(step)
        CATransaction.commit()
    }

    /// The Mac's Accessibility setting "Reduce motion", passed to the map panels (no breathing bullets).
    private func applyReduceMotion() {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for panel in [fullPanel, zoomPanel].compactMap({ $0 }) { panel.reduceMotion = reduce }
        nextTrains.reduceMotion = reduce
    }

    /// Sizes a note to its text.
    private func fitNote(_ note: CATextLayer) {
        let text = NSAttributedString(string: note.string as? String ?? "",
                                      attributes: [.font: NSFont.systemFont(ofSize: note.fontSize)])
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        note.bounds = CGRect(x: 0, y: 0, width: ceil(text.size().width) + 14, height: note.fontSize + 6)
        CATransaction.commit()
    }

    /// Stops all work: no timers, no downloads (important for a screensaver: nothing may keep running).
    func stop() {
        pausedForDisplaySleep = false  // stopped for good (a pause for display sleep sets it again just after)
        if let feedSubscription { FeedHub.shared.unsubscribe(feedSubscription) }
        feedSubscription = nil
        tickTimer?.invalidate()
        tickTimer = nil
        for panel in [fullPanel, zoomPanel].compactMap({ $0 }) { panel.show(.dry, animated: true) }  // it would fall forever
    }

    /// (Re)starts the update timer at the rate the current mode needs; `updateNow` also updates straight away.
    private func startTicking(updateNow: Bool = true) {
        tickTimer?.invalidate()
        if updateNow { updateTrains(now: Date().timeIntervalSince1970) }
        // The time-lapse runs 20 times faster, so it checks four times a second (a station stop lasts ~1.5 s).
        let interval = showingTimeLapse ? tick / 4 : tick
        tickTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTrains(now: Date().timeIntervalSince1970) }
        }
        tickTimer?.tolerance = interval * 0.1  // lets macOS batch timer wake-ups (saves energy)
    }

    /// For testing: how much history the time-lapse needs before it can start (normally TimeLapse.minimumHistory, 5 min).
    func setTimeLapseMinimumHistory(_ seconds: Double) {
        timeLapse?.minimumHistory = seconds
    }

    /// Whether the time-lapse should be showing: forced for testing. (It was the backup when live data is
    /// unavailable; the timetable is now, and the time-lapse remains that only for an export without one.)
    private var wantsTimeLapse: Bool {
        forceTimeLapse || (schedule == nil && feedCache?.isOffline == true)
    }

    /// Feeds whose lines run from the timetable: those with no live data at all (failed, and nothing held from
    /// earlier). A feed that fails briefly keeps its last predictions for up to 5 minutes first (FeedCache).
    private var scheduledFeeds: Set<String> {
        schedule == nil ? [] : feedCache?.withoutData ?? []
    }

    /// The trains to show at `now`: every live one, plus the timetable's on lines without live data. When a feed
    /// comes back, its live trains take over their scheduled twins (same MotionPlanner key, Trip.identity): each
    /// glides on from where its twin is, or fades across if far off, like any correction; scheduled trains with no
    /// live twin fade out, and live ones the timetable didn't have fade in.
    private func trains(now: Double) -> [Trip] {
        guard let schedule, let network else { return liveTrips }
        // Rebuilt every 15 s, not every tick: like live data, they're a timetable of times the planner follows, and
        // building every scheduled train (hundreds, with all their stops) every second is wasted work.
        let feeds = scheduledFeeds
        if feeds.isEmpty { return liveTrips }
        if scheduledTrips?.feeds != feeds || now - (scheduledTrips?.at ?? -.infinity) >= 15 || now < scheduledTrips!.at {
            scheduledTrips = (feeds, now, schedule.trips(at: now, feeds: feeds, parkWindow: network.settings.parkWindowS))
        }
        return liveTrips + scheduledTrips!.trips
    }

    // ---- Each tick ----

    /// The map panels on screen, which get the trains (a hidden one gets none, and is filled when it is shown again,
    /// since every layout change recreates the dots).
    private var shownPanels: [MapPanel] {
        [fullPanel, zoomPanel].compactMap { $0 }.filter { !$0.root.isHidden }
    }

    /// Asks the planner (live) or the time-lapse what changed and passes the commands to both map panels.
    /// The time-lapse is a backup: it takes over when live data is unavailable (or when forced for testing),
    /// provided it has recorded enough history; otherwise the live trains keep moving on their last predictions.
    ///
    /// - Parameter animated: false for snapshots (dots are drawn where they are, without animations).
    private func updateTrains(now: Double, animated: Bool = true) {
        guard let planner, let timeLapse, let history else { return }
        let replay = wantsTimeLapse && timeLapse.recorded(history) >= timeLapse.minimumHistory
        var commands: [TrainCommand] = []
        var modeChanged = false
        if replay != showingTimeLapse {  // fade one set of dots out as the other fades in
            commands += replay ? planner.reset() : timeLapse.reset()
            showingTimeLapse = replay
            for panel in [fullPanel, zoomPanel].compactMap({ $0 }) { panel.simpleMotion = replay }
            modeChanged = true
            updateOfflineNote()
        }
        shownTrips = trains(now: now)
        commands += replay ? timeLapse.update(history: history, wall: now) : planner.update(trips: shownTrips, now: now)
        updateModeNote(now: now)
        for panel in shownPanels { panel.apply(commands, animated: animated) }
        let weather = settings.showsWeather ? weatherOverride ?? FeedHub.shared.weather : .dry
        for panel in [fullPanel, zoomPanel].compactMap({ $0 }) {  // a hidden panel has none
            panel.show(panel.root.isHidden ? .dry : weather, animated: animated)
        }
        if !nextTrains.isHidden, now - boardUpdatedAt >= 0.9 || !animated {
            updateBoards(now: now)
            boardUpdatedAt = now
        }
        if settings.appearance == .timeOfDay { applyTheme() }  // switches at 7 AM and 7 PM
        if animated, now - driftedAt >= Self.driftEvery { drift(now: now) }
        if showsStatus { updateStatus() }
        if modeChanged, tickTimer != nil { startTicking(updateNow: false) }  // the tick rate follows the mode
    }

    /// The note for a forced (testing) time-lapse: the moment being replayed, or how long until it can start.
    /// (When the time-lapse is a backup, the offline note says so instead.)
    private func updateModeNote(now: Double) {
        guard forceTimeLapse, let timeLapse, let history else {
            modeLayer.isHidden = true
            return
        }
        let text: String
        if showingTimeLapse, let moment = timeLapse.clock(wall: now) {
            let time = DateFormatter.localizedString(from: Date(timeIntervalSince1970: moment), dateStyle: .none,
                                                     timeStyle: .short)
            text = String(format: "Time-lapse %.0f× (testing)  ·  %@", timeLapse.speed, time)
        } else {
            text = String(format: "Time-lapse starts after %.0f min of data (%.0f so far)",
                          timeLapse.minimumHistory / 60, timeLapse.recorded(history) / 60)
        }
        if modeLayer.string as? String != text {
            modeLayer.string = text
            fitNote(modeLayer)
        }
        modeLayer.isHidden = false
    }

    private func updateBoards(now: Double) {
        guard let network else { return }
        nextTrains.time = Date(timeIntervalSince1970: now)
        let alerts = settings.showsAlerts ? alertsOverride ?? FeedHub.shared.alerts : []
        let boards = settings.homeStations.compactMap { station -> StationBoard? in
            var serving: Set<String>?
            if let schedule, !alerts.isEmpty {
                if scheduledRoutes[station].map({ abs(now - $0.at) >= 300 }) ?? true {
                    scheduledRoutes[station] = (now, schedule.routes(stoppingAt: station, from: now - 1800, to: now + 1800))
                }
                // The lines that serve it now, and any that did in the last 15 minutes: a line at the edge of its hours, or one
                // sent another way, comes and goes in the predictions, and its alert would blink on and off with it.
                let current = scheduledRoutes[station]!.routes
                    .union(StationBoard.comingRoutes(station: station, trips: shownTrips, network: network, now: now))
                for route in current { servedAt[station, default: [:]][route] = now }
                servedAt[station] = servedAt[station]?.filter { (0..<900).contains(now - $0.value) }
                serving = servedAt[station].map { Set($0.keys) } ?? []
            }
            return StationBoard.make(station: station, trips: shownTrips, network: network, now: now,
                                     perDirection: nextTrains.perDirection, alerts: alerts, serving: serving)
        }
        // New or cleared alerts change the board's height: lay it out again.
        let alertsChanged = boards.map(\.alerts) != nextTrains.boards.map(\.alerts)
        nextTrains.boards = boards
        if alertsChanged { refitBoard() }
    }

    // ---- Layout ----

    /// Screen pixels per point: 2 on Retina displays, 1 on most external monitors.
    private var backingScale: CGFloat {
        forcedScale ?? window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    /// The map region around the home stations (all their circles, plus some margin), at least
    /// `zoomMinWidth` wide. Falls back to Midtown when no home stations are chosen.
    private var homeRegion: CGRect? {
        guard let network else { return nil }
        var ids = settings.homeStations.filter { network.stations[$0] != nil }
        if ids.isEmpty { ids = network.focusViews["Midtown"] ?? [] }
        let boxes = ids.compactMap { network.stations[$0]?.extent }
        guard !boxes.isEmpty else { return nil }
        let pad: CGFloat = 30
        var rect = CGRect(x: boxes.map { $0[0] }.min()! - pad, y: boxes.map { $0[1] }.min()! - pad, width: 0, height: 0)
        rect.size = CGSize(width: boxes.map { $0[2] }.max()! + pad - rect.minX,
                           height: boxes.map { $0[3] }.max()! + pad - rect.minY)
        if rect.width < zoomMinWidth { rect = rect.insetBy(dx: (rect.width - zoomMinWidth) / 2, dy: 0) }
        return rect
    }

    /// Switches between the split layout and the close-up (saved in the settings).
    func setLayout(_ layout: SubwaySettings.Layout) {
        settings.layout = layout
        needsLayout = true
    }

    /// The magnification being shown (a multiple of the whole map fitted to the screen), set by layout().
    private(set) var shownMagnification: Double = 4

    /// Sets the magnification (nil = "Fit stations") and re-frames the magnified map.
    func setMagnification(_ magnification: Double?) {
        settings.magnification = magnification
        needsLayout = true
    }

    /// Steps to the next larger (+1) or smaller (-1) magnification choice from the one being shown.
    func stepMagnification(_ direction: Int) {
        let choices = SubwaySettings.magnifications
        let next = direction > 0 ? choices.first { $0 > shownMagnification + 0.01 } : choices.last { $0 < shownMagnification - 0.01 }
        setMagnification(next ?? (direction > 0 ? choices.last : choices.first))
    }

    /// The part of the map the magnified view shows in a panel of `size` points: `magnification` times the whole-map
    /// scale, or (automatic) framed on the home stations at a scale kept within `autoRange` (multiples); centered on
    /// the home stations and kept inside the map. Also records the magnification shown.
    private func magnifiedRegion(size: CGSize, document: MapDocument, autoRange: ClosedRange<Double>) -> CGRect {
        let map = document.bounds
        let base = Double(min(bounds.width / map.width, bounds.height / map.height))  // whole map fitted to the screen
        let home = homeRegion!
        let fitting = Double(min(size.width / home.width, size.height / home.height)) / base
        let multiple = settings.magnification ?? min(max(fitting, autoRange.lowerBound), autoRange.upperBound)
        shownMagnification = multiple
        let zoom = CGFloat(multiple * base)  // points per map unit
        let shown = CGSize(width: min(size.width / zoom, map.width), height: min(size.height / zoom, map.height))
        let x = min(max(home.midX - shown.width / 2, map.minX), map.maxX - shown.width)
        let y = min(max(home.midY - shown.height / 2, map.minY), map.maxY - shown.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: shown)
    }

    /// The next-train board's height for this width: as tall as its content, with 3 trains each way for one station and 2
    /// for more, and a line of service alerts at each station that has any. If that would be taller than `comfortable`
    /// (`maxHeight` unless given), it lists one train fewer each way. Sets the board's row count and whether it shows alerts.
    private func boardHeight(width: CGFloat, maxHeight: CGFloat, comfortable: CGFloat? = nil) -> CGFloat {
        let stations = settings.homeStations.filter { network?.stations[$0] != nil }.count
        let alerts = nextTrains.boards.filter { !$0.alerts.isEmpty }.count
        func needs(_ rows: Int, alerts: Int) -> CGFloat {
            NextTrainsView.height(stations: stations, perDirection: rows, width: width, alertLines: alerts)
        }
        for rows in stride(from: stations <= 1 ? 3 : 2, through: 1, by: -1) {
            // One train each way is the least it can list, so that may take all the room there is.
            let room = rows > 1 ? comfortable ?? maxHeight : maxHeight
            if needs(rows, alerts: alerts) <= room {
                nextTrains.perDirection = rows
                nextTrains.showsAlerts = true
                return needs(rows, alerts: alerts).rounded()
            }
        }
        // A very small window: the trains alone.
        nextTrains.perDirection = 1
        nextTrains.showsAlerts = false
        return min(needs(1, alerts: 0), maxHeight).rounded()
    }

    /// Gives a panel or the board the look of a card floating over the map (close-up), or none (split).
    private func styleAsCard(_ layer: CALayer?, _ on: Bool) {
        layer?.cornerRadius = on ? 8 : 0
        layer?.borderWidth = on ? 1 : 0
        layer?.borderColor = theme.cardBorder.cgColor
        layer?.masksToBounds = true
    }

    override func layout() {
        super.layout()
        if problemLayer.superlayer != nil {  // nothing to show but the explanation, in the middle
            let width = min(bounds.width - 80, 560)
            problemLayer.contentsScale = backingScale
            problemLayer.frame = CGRect(x: (bounds.width - width) / 2, y: bounds.height / 2 - 90, width: width, height: 180)
        }
        guard let document, let fullPanel, bounds.width > 0, bounds.height > 0 else { return }
        let w = bounds.width, h = bounds.height
        let mapAspect = document.bounds.width / document.bounds.height  // ≈ 0.84 (taller than wide)
        let scale = backingScale
        let closeUp = settings.layout == .closeUp && homeRegion != nil
        let split = !closeUp && w / h >= 1.2 && homeRegion != nil
        nextTrains.wantsLayer = true
        if nextTrains.scale != scale { nextTrains.scale = scale }  // its moving text is drawn as images
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        styleAsCard(fullPanel.root, closeUp)
        styleAsCard(nextTrains.layer, closeUp)
        // The full map is hidden in the close-up; in the split layout it sits underneath the magnified one.
        if let zoom = zoomPanel?.root {
            fullPanel.root.removeFromSuperlayer()
            if closeUp { layer?.insertSublayer(fullPanel.root, above: zoom) } else { layer?.insertSublayer(fullPanel.root, below: zoom) }
        }
        CATransaction.commit()

        if closeUp {
            // One section of the map fills the window at the chosen magnification (automatic: framed on the home
            // stations, between 2× and 4×), centered on them.
            fullPanel.root.isHidden = true
            zoomPanel?.root.isHidden = false
            // With burn-in protection the map is drawn a little larger than the screen, so moving the view never opens
            // a gap at an edge.
            let mapFrame = driftsAgainstBurnIn ? bounds.insetBy(dx: -Self.driftRadius, dy: -Self.driftRadius) : bounds
            zoomPanel?.layout(frame: mapFrame, showing: magnifiedRegion(size: mapFrame.size, document: document,
                                                                        autoRange: 2...4), scale: scale)

            let margin: CGFloat = 12

            // A narrow card that can grow tall: large symbols and minutes, readable from across a room.
            let boardWidth = min(max(w * 0.22, 250), 330)
            let boardBottom: CGFloat = showsStatus ? 32 : margin  // above the status line
            nextTrains.isHidden = false
            placeBoard(CGRect(x: margin, y: boardBottom, width: boardWidth,
                              height: boardHeight(width: boardWidth, maxHeight: boardMaxHeight)), closeUp: true)
        } else if split {
            fullPanel.root.isHidden = false
            let fullWidth = min(h * mapAspect, w * 0.6)
            let gap: CGFloat = 2  // thin black divider
            let rightX = fullWidth + gap, rightWidth = w - rightX
            // The board is as tall as its content; the magnified map gets the rest. It lists fewer trains to stay within
            // half the column, and takes more only when four stations or their alerts need it.
            let board = boardHeight(width: rightWidth, maxHeight: boardMaxHeight, comfortable: h * 0.5)
            fullPanel.dotRange = 6...10
            fullPanel.layout(frame: CGRect(x: 0, y: 0, width: fullWidth, height: h), showing: document.bounds, scale: scale)
            zoomPanel?.root.isHidden = false
            let zoomFrame = CGRect(x: rightX, y: board + gap, width: rightWidth, height: h - board - gap)
            // At the chosen magnification, or (automatic) framed on the home stations, up to 10×.
            zoomPanel?.layout(frame: zoomFrame, showing: magnifiedRegion(size: zoomFrame.size, document: document,
                                                                         autoRange: 1...10), scale: scale)
            fullPanel.setOutline(zoomPanel?.mapRect)
            nextTrains.isHidden = false
            placeBoard(CGRect(x: rightX, y: 0, width: rightWidth, height: board), closeUp: false)
        } else {
            fullPanel.root.isHidden = false
            fullPanel.dotRange = 6...10
            fullPanel.layout(frame: bounds, showing: document.bounds, scale: scale)
            fullPanel.setOutline(nil)
            zoomPanel?.root.isHidden = true
            nextTrains.isHidden = true
            boardGlass?.isHidden = true
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        statusLayer.contentsScale = scale
        statusLayer.frame = CGRect(x: 8, y: 8, width: 560, height: 16)
        // Notes go in the top-right corner.
        let noteTop = h - 8
        for (i, note) in [modeLayer, offlineLayer, expiryLayer].enumerated() {
            note.contentsScale = scale
            note.position = CGPoint(x: w - 12, y: noteTop - CGFloat(i) * 22)
        }
        CATransaction.commit()
        pickerButton?.frame = CGRect(x: w - 40, y: 8, width: 32, height: 32)
        // The panels' coordinates changed: recreate every dot and restart glides in the new coordinates.
        if let planner, tickTimer != nil {
            let now = Date().timeIntervalSince1970
            let commands = showingTimeLapse ? [] : planner.resync(now: now)
            for panel in [fullPanel, zoomPanel].compactMap({ $0 }) { panel.clearTrains() }
            // In place at once, without fading in: they were on screen a moment ago (a resize, or the split layout's
            // board growing for a service alert), so a fade would read as every train blinking.
            for panel in shownPanels { panel.apply(commands, fadeIn: false) }
            if showingTimeLapse {
                timeLapse?.redraw()
                updateTrains(now: now)
            }
        }
    }

    // ---- Home-station picker (preview app) ----

    private func addPickerButton() {
        let image = NSImage(systemSymbolName: "tram.fill", accessibilityDescription: "Choose home stations")
        let button = NSButton(image: image ?? NSImage(), target: self, action: #selector(showPicker(_:)))
        button.isBordered = false
        button.contentTintColor = .white
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor(white: 0.18, alpha: 0.9).cgColor
        button.layer?.cornerRadius = 16
        button.toolTip = "Choose home stations"
        addSubview(button)
        pickerButton = button
    }

    /// The settings panel (home stations, magnification), wired to this view: used by the picker popover in the
    /// preview app and by the screensaver's Options sheet.
    func makeSettingsController() -> StationPickerController? {
        guard let network else { return nil }
        return StationPickerController(network: network, selected: settings.homeStations,
                                       magnification: settings.magnification,
                                       onMagnification: { [weak self] in self?.setMagnification($0) }) { [weak self] ids in
            guard let self else { return }
            self.settings.homeStations = ids
            self.needsLayout = true  // re-frame the magnified map around the new stations
            self.updateBoards(now: Date().timeIntervalSince1970)
        }
    }

    @objc private func showPicker(_ sender: NSButton) {
        guard let picker = makeSettingsController() else { return }
        let popover = NSPopover()
        popover.contentViewController = picker
        popover.behavior = .transient  // closes when you click elsewhere
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    // ---- Status line ----

    private func updateStatus() {
        let now = CFAbsoluteTimeGetCurrent(), cpu = SubwayView.processCPUSeconds()
        let cpuPercent = (cpu - cpuSample.cpu) / max(now - cpuSample.wall, 1e-3) * 100
        cpuSample = (cpu, now)
        let (moving, atStations) = planner?.counts ?? (0, 0)
        let clock = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        let failed = feedCache?.failed ?? []
        let retrying = failed.isEmpty ? "" : String(format: "  ·  retrying %d feed%@", failed.count, failed.count == 1 ? "" : "s")
        statusLayer.string = String(format: "  %@  ·  %d moving, %d at stations  ·  data %.0f s old%@  ·  CPU %.1f%%  ",
                                    clock, moving, atStations, Date().timeIntervalSince1970 - fetchedAt, retrying, cpuPercent)
    }

    /// CPU time this process has used so far, in seconds (all threads).
    static func processCPUSeconds() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
    }

    // ---- Testing without a screen ----

    /// Renders exactly what the view shows (layout, trains, next-train panel) into a PNG,
    /// using `trips` placed at time `now`, without a window.
    func snapshotPNG(size: CGSize, scale: CGFloat, trips: [Trip], now: Double) -> Data? {
        forcedScale = scale
        frame = CGRect(origin: .zero, size: size)
        liveTrips = trips
        fetchedAt = now
        if simulatedOfflineStart {
            liveTrips = []
            receive([:], at: now)  // nothing ever downloaded: every line from the timetable
        } else if !simulatedOutage.isEmpty {
            // Show the outage handling: these trips were downloaded `simulatedOutageAge` seconds ago (2 minutes unless
            // set), and the latest round failed.
            receive(Dictionary(grouping: trips, by: \.feed), at: now - simulatedOutageAge)
            receive(Dictionary(grouping: trips, by: \.feed).filter {
                !simulatedOutage.contains($0.key) && !simulatedOutage.contains("all")
            }, at: now)
        }
        layout()
        updateTrains(now: now, animated: false)
        // Service alerts make the board taller, and the map above it shorter: on screen the next layout pass does that.
        if needsLayout {
            layout()
            for panel in [fullPanel, zoomPanel].compactMap({ $0 }) { panel.clearTrains() }  // in the old coordinates
            for panel in shownPanels { panel.apply(planner?.resync(now: now) ?? [], animated: false) }
            updateTrains(now: now, animated: false)
        }
        guard let layer,
              let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        layer.render(in: ctx)
        // AppKit-drawn views aren't captured by layer.render, so draw the next-train panel explicitly.
        if !nextTrains.isHidden {
            // Drawn straight onto the picture, so a see-through board shows the map under it. (On glass the board is
            // inside the glass view; the glass itself can't be captured off screen.)
            let frame = nextTrains.convert(nextTrains.bounds, to: self)
            ctx.saveGState()
            ctx.translateBy(x: frame.minX, y: frame.maxY)
            ctx.scaleBy(x: 1, y: -1)  // the board draws top to bottom
            ctx.clip(to: nextTrains.bounds)
            let previous = NSGraphicsContext.current
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            nextTrains.drawsMovingText = true
            nextTrains.draw(nextTrains.bounds)
            nextTrains.drawsMovingText = false
            NSGraphicsContext.current = previous
            ctx.restoreGState()
        }
        if !offlineLayer.isHidden {  // it sits above the panel on screen, so draw it again on top here
            ctx.saveGState()
            ctx.translateBy(x: offlineLayer.frame.minX, y: offlineLayer.frame.minY)
            offlineLayer.render(in: ctx)
            ctx.restoreGState()
        }
        guard let image = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    /// For tests: the loaded network and locator (nil if network.json is missing).
    var testHooks: (network: SubwayNetwork, locator: Locator)? {
        guard let network, let locator else { return nil }
        return (network, locator)
    }
}

extension NSColor {
    /// A color from "#RRGGBB".
    convenience init(hex: String) {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let value = UInt32(digits, radix: 16) ?? 0x888888
        self.init(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                  blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}
