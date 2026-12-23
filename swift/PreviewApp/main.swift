import AppKit

// Entry point of the preview app: a normal Mac app showing SubwayView in a window, for development.
//
// Command-line options (handy for testing from Terminal):
//   --fullscreen                         start in full screen
//   --snapshot <file.png>                render the map (and trains, see below) to a PNG and quit; no window
//       [--width W --height H]           view size in points (default: a 14" MacBook Pro screen, 1512×982)
//       [--home ID,ID…]                  home stations for this snapshot only (the saved choice is unchanged)
//       [--layout split|closeUp]         layout for this snapshot only
//       [--magnification M]              magnification (2, 3, 4, 6, 8; omit = Fit stations) for this snapshot only
//       [--appearance dark|light|system|timeOfDay]  appearance for this snapshot only
//       [--board glass|clearGlass|solid]  train board style for this snapshot only (glass itself isn't captured
//                                        off screen: the board's own drawing, e.g. its text backdrops, is)
//       [--no-alerts]                    service alerts off for this snapshot only
//       [--weather NAME]                 rain or snow over the map: light-rain, rain, heavy-rain, light-snow, snow, heavy-snow,
//                                        sleet or dry (also without --snapshot, for the app's window)
//   --dump-placements <file.json>        write every trip's placement (feed, trip_id, x, y, how) and quit
//   Train data for --snapshot / --dump-placements:
//       --live                           download the feeds now
//       --feeds-dir <dir> --now <unix>   read saved feeds <dir>/<feed>.pb and place trains at time <unix>
//                                        (used to compare with the notebook on identical data)
//   --plan-report [--seconds S]          run the motion planner on live data and report how trains move
//   --handoff-report [--seconds S]       start on the timetable, switch to live data, report how the dots hand over
//   --timing-report [--seconds S]        compare the dots' station arrivals/departures with the real trains
//   --time-lapse-report [--record S --seconds S]  record live history, replay it, and check the replay is smooth
//   --path-report <file>                 check the track every hop is drawn along; writes <file>.png
//   --record-feeds DIR [--seconds S]     save the live feeds every 30 s for S seconds (3600), for --replay
//   --replay DIR [--time-lapse --json F --follow TRIP] replay a recording through the motion (or the time-lapse) and check every move
//   --drawing-audit <mta.pdf> [--light --map FILE --json F]  our drawing of the map against the MTA's own PDF, pixel by pixel:
//                                        every line in the same place and color, no cuts, no stray marks
//   --pixel-audit [--route R --light --png DIR --json F]  every line run's glides against the finished map picture:
//                                        hidden exactly where another line covers them, on a line, in its middle
//   --station-audit [--route R --light --png DIR --json F]  where every train stands: on a circle, its track or nothing;
//                                        DIR gets a sheet per route with every stop's bullet drawn on the map
//   --film-audit [--route R --json F]    every line run's glides filmed as Core Animation draws them: the dot whole on its
//                                        line, and gone under the lines that cover it
//   --line-runs [--route R --png DIR --trace --json F]  one train along every stop pattern, start to end, checking every move its dot
//                                        makes (order, jumps, track, over and under); DIR gets a map per route
//                                        and a close-up of each problem
//   --path-audit [--seconds S]           run live motion and report off-track glides, snaps, fades, slow glides
//   --overpasses ROUTE FROM TO           how many upper lines' bands a hop passes under
//   --picker-snapshot <file.png> [--home IDs --line ROUTE]  render the home-station picker
//   --time-lapse                         force the time-lapse (normally a backup when live data is unavailable)
//       [--time-lapse-after S]           start it after S seconds of history instead of 5 minutes
//   --simulate-outage FEED[,FEED…]|all   treat those feeds as failed after the first download
//                                        (in the window, or in --plan-report; in a snapshot, failed for
//                                        --outage-age S seconds, 120 unless given: over 300, their lines run
//                                        from the timetable)
//   --drift STEP                         a snapshot with burn-in protection on, at drift position STEP (0–7)
//   --offline                            no live data from the start: every line runs from the timetable
//                                        (in the window, or in a snapshot)

let arguments = CommandLine.arguments

func value(after flag: String) -> String? {
    guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

/// Trips + the time to place them at, from --live, --feeds-dir/--now or --offline (the timetable's trains now; nil if
/// none was given).
func commandLineTrips(network: SubwayNetwork) -> (trips: [Trip], now: Double)? {
    if arguments.contains("--offline") {
        guard let schedule = Schedule.loadBundled() else { fail("schedule.json isn't bundled: run the notebook's §8 export") }
        let now = value(after: "--now").flatMap(Double.init) ?? Date().timeIntervalSince1970
        return (schedule.trips(at: now, feeds: Set(network.settings.feeds), parkWindow: network.settings.parkWindowS), now)
    }
    if let dir = value(after: "--feeds-dir") {
        guard let now = value(after: "--now").flatMap(Double.init) else { fail("--feeds-dir needs --now <unix time>") }
        do {
            return (try FeedClient.load(fromDirectory: URL(fileURLWithPath: dir), settings: network.settings), now)
        } catch {
            fail("couldn't read feeds from \(dir): \(error.localizedDescription)")
        }
    }
    if arguments.contains("--live") {
        // Download on a background task and wait for it here (the main thread has nothing else to do).
        var result: (trips: [Trip], fetchedAt: Double)?
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            result = await FeedClient.fetchAll(settings: network.settings)
            done.signal()
        }
        done.wait()
        return (result!.trips, result!.fetchedAt)
    }
    return nil
}

if arguments.contains("--visibility-audit") {
    // Every hop of every route (or one route: --route R): walks the glide's path a map unit at a time and compares
    // where the app hides the train with where the map draws another line on top of it (Locator.visibilityCheck).
    // --png FILE marks the disagreements on the map: red = hidden but shouldn't be, cyan = shown but should be hidden.
    guard let hooks = SubwayView(frame: .zero).testHooks else { fail("network.json isn't bundled") }
    let only = value(after: "--route")
    let name = { (id: String) in hooks.network.stations[id]?.name ?? id }
    var perRoute: [String: (units: Int, falseHide: Int, missedHide: Int)] = [:]
    var worst: [(units: Int, text: String)] = []
    // Trains a day making each hop (from the stop patterns), so the list ranks what is actually seen on screen.
    var daily: [String: Int] = [:]
    for pattern in hooks.network.patterns {
        var stations: [String] = []
        for platform in pattern.stops {
            if let s = hooks.locator.stationOf(platform), stations.last != s { stations.append(s) }
        }
        for (a, b) in zip(stations, stations.dropFirst()) { daily["\(pattern.route)|\(a)|\(b)", default: 0] += pattern.trips }
    }
    var marks: [(point: CGPoint, falseHide: Bool)] = []
    for (key, points) in (hooks.network.hopPaths ?? [:]).sorted(by: { $0.key < $1.key }) {
        let parts = key.split(separator: "|").map(String.init)
        if let only, parts[0] != only { continue }
        let check = hooks.locator.visibilityCheck(route: parts[0], path: points.map(CGPoint.init))
        let falseHides = check.filter { $0.actual && !$0.expected }, missed = check.filter { !$0.actual && $0.expected }
        var t = perRoute[parts[0], default: (0, 0, 0)]
        t.units += check.count
        t.falseHide += falseHides.count
        t.missedHide += missed.count
        perRoute[parts[0]] = t
        marks += falseHides.map { ($0.point, true) } + missed.map { ($0.point, false) }
        let trips = daily[key] ?? 0
        if falseHides.count + missed.count >= 3, trips > 0 {
            let at = (falseHides + missed)[0].point
            worst.append(((falseHides.count + missed.count) * trips,
                          String(format: "%@ %@ → %@ (%d trains a day): hidden wrongly %d, shown wrongly %d units, near (%.0f, %.0f)",
                                 parts[0], name(parts[1]), name(parts[2]), trips, falseHides.count, missed.count, at.x, at.y)))
        }
    }
    print("route  units checked  hidden wrongly  shown wrongly")
    for (route, t) in perRoute.sorted(by: { $0.key.localizedStandardCompare($1.key) == .orderedAscending }) {
        print(String(format: "%-5@ %13d %15d %14d", route, t.units, t.falseHide, t.missedHide))
    }
    print("\(worst.count) scheduled hops with 3+ units wrong (most-run first, by trains a day × units wrong):")
    for w in worst.sorted(by: { $0.units > $1.units }) { print("  " + w.text) }
    if let json = value(after: "--json") {  // every disagreement: [x, y, 1 = hidden wrongly / 0 = shown wrongly]
        let rows = marks.map { [Double($0.point.x), Double($0.point.y), $0.falseHide ? 1 : 0] }
        try JSONSerialization.data(withJSONObject: rows).write(to: URL(fileURLWithPath: json))
    }
    if let png = value(after: "--png") {
        let size = 1656, height = 1978, scale = 1
        let ctx = CGContext(data: nil, width: size * scale, height: height * scale, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        if let url = SubwayView.resources.url(forResource: "map_black", withExtension: "pdf"), let doc = MapDocument(url: url),
           let image = doc.renderImage(mapRect: doc.bounds, pixelSize: CGSize(width: size, height: height)) {
            ctx.setAlpha(0.45); ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: height)); ctx.setAlpha(1)
        }
        for mark in marks {
            ctx.setFillColor(mark.falseHide ? CGColor(red: 1, green: 0.2, blue: 0.2, alpha: 1) : CGColor(red: 0, green: 0.9, blue: 1, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: mark.point.x - 2.5, y: mark.point.y - 2.5, width: 5, height: 5))
        }
        try NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: png))
        print("wrote \(png)")
    }
    exit(0)
}

if arguments.contains("--overpass-audit") {
    // Every hop of every route on the map: the lines its glide passes under, split into crossings (the path enters a
    // line's band on one side and leaves on the other) and grazes (it only runs alongside, inside the band's edge).
    guard let hooks = SubwayView(frame: .zero).testHooks else { fail("network.json isn't bundled") }
    let name = { (id: String) in hooks.network.stations[id]?.name ?? id }
    var perRoute: [String: (hops: Int, crossings: Int, grazes: Int)] = [:]
    var grazes: [(route: String, text: String)] = []
    for (key, points) in (hooks.network.hopPaths ?? [:]).sorted(by: { $0.key < $1.key }) {
        let parts = key.split(separator: "|").map(String.init)
        let path = points.map(CGPoint.init)
        let hits = hooks.locator.overpassHits(path: path)
        let kept = hooks.locator.overpasses(path: path).count  // the bands the app actually hides the dot under
        var tally = perRoute[parts[0], default: (0, 0, 0)]
        tally.hops += 1
        tally.crossings += kept
        tally.grazes += hits.count - kept
        perRoute[parts[0]] = tally
        for hit in hits where !hit.passesUnder
            && !hits.contains(where: { $0.crosses && $0.color == hit.color && hypot($0.at.x - hit.at.x, $0.at.y - hit.at.y) < 20 }) {
            grazes.append((parts[0], String(format: "%@ %@ → %@: alongside %@ near (%.0f, %.0f)", parts[0], name(parts[1]),
                                            name(parts[2]), hit.color, hit.at.x, hit.at.y)))
        }
    }
    print("route  hops  passes under  ignored (only alongside)")
    for (route, t) in perRoute.sorted(by: { $0.key.localizedStandardCompare($1.key) == .orderedAscending }) {
        print(String(format: "%-5@ %5d %10d %7d", route, t.hops, t.crossings, t.grazes))
    }
    print("\(grazes.count) ignored: lines the train only runs alongside (before this check they hid the train):")
    for g in grazes { print("  " + g.text) }
    exit(0)
}

if let i = arguments.firstIndex(of: "--overpasses"), i + 3 < arguments.count {
    // How many upper lines' bands a hop passes under: --overpasses ROUTE FROM_STATION TO_STATION (e.g. 1 125 126).
    guard let hooks = SubwayView(frame: .zero).testHooks else { fail("network.json isn't bundled") }
    let (route, a, b) = (arguments[i + 1], arguments[i + 2], arguments[i + 3])
    let (line, followed) = hooks.locator.hopLine(route: route, from: a, to: b)
    let bands = hooks.locator.overpasses(path: line.points)
    let name = { (id: String) in hooks.network.stations[id]?.name ?? id }
    print("\(route) \(name(a)) → \(name(b)): track \(followed ? "followed" : "straight"), passes under \(bands.count) band(s)")
    for band in bands { print("  band around (\(Int(band.boundingBox.midX)), \(Int(band.boundingBox.midY)))") }
    for hit in hooks.locator.overpassHits(path: line.points) {
        print(String(format: "  runs into %@ at (%.0f, %.0f): %@, own line %@", hit.color, hit.at.x, hit.at.y,
                     hit.crosses ? "crosses it" : "only alongside", hit.ownLineDrawn ? "drawn" : (hit.atStation ? "not reached (at a station)" : "missing")))
    }
    exit(0)
}

if arguments.contains("--path-audit") {
    // Runs the live motion (MotionPlanner, a download every 30 s like the app) for --seconds (default 180) and
    // reports anything that looks off: glides that don't follow the drawn track, dots that snap (move instantly)
    // or fade to another place, and the slowest glides.
    let view = SubwayView(frame: .zero)
    guard let hooks = view.testHooks else { fail("network.json isn't bundled") }
    let network = hooks.network
    let seconds = Double(value(after: "--seconds") ?? "180") ?? 180
    let planner = MotionPlanner(locator: hooks.locator)
    planner.glideLog = []
    var cache = FeedCache(feeds: network.settings.feeds, keepFor: network.settings.staleAfterS)
    func name(_ id: String) -> String { network.stations[id]?.name ?? id }
    var standReasons: [String: String] = [:]
    planner.standTrace = { key, why, before in standReasons[key] = "\(why) (was \(before))" }
    var position: [String: CGPoint] = [:]  // where each dot is (or is gliding to)
    var routeOf: [String: String] = [:]
    var snaps: [(distance: CGFloat, text: String)] = [], fades = 0, reappeared: [String: Double] = [:]
    // Short moves (over 3 units and up to 30, which TrainLayers slides in a straight line rather than fading):
    // what reads as a train going sideways.
    var sideways: [String: Int] = [:], tripOf: [String: Trip] = [:], sidewaysDetail: [String] = []
    func describe(_ key: String, at t: Double) -> String {
        guard let trip = tripOf[key] else { return "not in the latest download" }
        let next = trip.upcoming.prefix(2).map { "\(name(network.platforms[$0.stop] ?? $0.stop)) in \(Int($0.time - t)) s" }
        return "\(trip.tripID): \(trip.status ?? "no train") \(trip.vehicleStop.map { name(network.platforms[$0] ?? $0) } ?? "-"), "
            + "next \(next.joined(separator: ", ")); \(hooks.locator.locate(trip, now: t).how)"
    }
    func nearest(_ p: CGPoint) -> String {
        func d(_ c: [Double]) -> Double { hypot(c[0] - Double(p.x), c[1] - Double(p.y)) }
        let s = network.stations.min { d($0.value.center) < d($1.value.center) }
        return s.map { $0.value.name } ?? "?"
    }
    var downloads: [Double] = [], snapTimes: [Double] = [], fadeTimes: [Double] = []
    let start = Date().timeIntervalSince1970
    var tick = start, lastDownload = -1e9, trips: [Trip] = []
    while tick < start + seconds {
        Thread.sleep(forTimeInterval: max(0, tick - Date().timeIntervalSince1970))
        if tick - lastDownload >= 30 {
            var result: (feeds: [String: [Trip]], fetchedAt: Double)?
            let done = DispatchSemaphore(value: 0)
            Task.detached { result = await FeedClient.fetchEach(settings: network.settings); done.signal() }
            done.wait()
            cache.receive(result!.feeds, at: result!.fetchedAt)
            trips = cache.trips
            lastDownload = tick
            downloads.append(tick)
        }
        let commands = planner.update(trips: trips, now: tick)
        // Each train's route and trip, by the planner's key for it.
        for trip in trips {
            guard let key = planner.keyOfTrip[trip.tripID] else { continue }
            routeOf[key] = trip.routeID
            tripOf[key] = trip
        }
        for command in commands {
            switch command {
            case .place(let key, let point, _, _, _):
                if let p = position[key], hypot(p.x - point.x, p.y - point.y) > 3 {
                    let d = hypot(p.x - point.x, p.y - point.y)
                    if d <= 30 {
                        sideways["\(routeOf[key] ?? "?") standing: \(nearest(p)) → \(nearest(point))", default: 0] += 1
                        sidewaysDetail.append("\(routeOf[key] ?? "?") \(nearest(p)) → \(nearest(point)) at +\(Int(tick - start)) s: " + describe(key, at: tick)
                                              + "\n        planner: " + (standReasons[key] ?? "?"))
                    }
                    snaps.append((d, String(format: "%@ snapped %.0f units (%@ to %@, %.0f, %.0f) at +%.0f s", routeOf[key] ?? "?", d,
                                            nearest(p), nearest(point), point.x, point.y, tick - start)
                                     + "\n      " + describe(key, at: tick) + "\n      planner: " + (standReasons[key] ?? "?")))
                    snapTimes.append(tick)
                }
                position[key] = point
            case .travel(let key, let path, _):
                if let p = position[key], let first = path.first, hypot(p.x - first.x, p.y - first.y) > 3 {
                    let d = hypot(p.x - first.x, p.y - first.y)
                    if d <= 30 { sideways["\(routeOf[key] ?? "?") glide starts off its dot: \(nearest(p)) → \(nearest(first))", default: 0] += 1 }
                    snaps.append((d, String(format: "%@ started a glide %.0f units from its dot", routeOf[key] ?? "?", d)))
                }
                position[key] = path.last
            case .remove(let key):
                if position[key] != nil { fades += 1; reappeared[key] = tick; fadeTimes.append(tick) }
                position[key] = nil
            }
        }
        tick += 1
    }
    let glides = planner.glideLog ?? []
    print(String(format: "%.0f s of live motion: %d glides", seconds, glides.count))
    // What happens right after each download (within 3 s) compared with the rest of the time: sudden changes
    // bunched at downloads are what reads as "jumping every 30 seconds".
    func afterDownload(_ t: Double) -> Bool { downloads.contains { t >= $0 && t - $0 < 3 } }
    let windowSeconds = Double(downloads.count) * 3, otherSeconds = max(seconds - windowSeconds, 1)
    func rates(_ times: [Double]) -> String {
        let near = times.filter(afterDownload).count
        return String(format: "%.1f/s in the 3 s after a download, %.2f/s otherwise", Double(near) / max(windowSeconds, 1),
                      Double(times.count - near) / otherSeconds)
    }
    let fast = glides.filter { $0.length / max($0.end - $0.start, 0.01) > 2.5 }
    print("  catch-up glides: " + rates(glides.filter { $0.kind == .catchUp }.map(\.start)))
    print("  fast glides (over 2.5 units/s): " + rates(fast.map(\.start)))
    print("  fades (a dot leaving one place for another): " + rates(fadeTimes))
    print("  position changes (slides): " + rates(snapTimes))
    var byKind: [String: Int] = [:]
    for g in glides { byKind[g.kind.rawValue, default: 0] += 1 }
    print("  by kind: \(byKind.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
    let offTrack = glides.filter { !$0.followsTrack }
    print("\nGlides not following the drawn track: \(offTrack.count) (\(String(format: "%.1f", Double(offTrack.count) / Double(max(glides.count, 1)) * 100))%)")
    for g in offTrack.sorted(by: { $0.length > $1.length }).prefix(12) {
        print(String(format: "  %@ %@ → %@  (%@, %.0f units straight)", g.route, name(g.from), name(g.to), g.kind.rawValue, g.length))
    }
    print("\nSnaps (a dot moving instantly, or a glide starting away from its dot): \(snaps.count); fades out: \(fades)")
    for s in snaps.sorted(by: { $0.distance > $1.distance }).prefix(10) { print("  " + s.text) }
    print("  planner's reasons for fades: \(planner.stats.teleportReasons)")
    print("\nShort sideways moves (3 to 30 units, drawn as a straight slide): \(sideways.values.reduce(0, +))")
    for (text, n) in sideways.sorted(by: { $0.value > $1.value }).prefix(25) { print("  \(n)×  \(text)") }
    for line in sidewaysDetail.prefix(25) { print("    " + line) }
    // Line check: is each train on its own line? Off its own line is expected for a rerouted train (a hop its route
    // doesn't normally make) and suspicious otherwise.
    print("\nLine check (each glide's average distance from its own colored line; on line = within 3 map units):")
    var perRoute: [String: (total: Int, own: Int, rerouted: Int, odd: Int)] = [:]
    var odd: [(distance: Double, text: String)] = []
    var reroutes: [String: Int] = [:]  // hops a route doesn't normally make, on another line's track
    for g in glides where g.kind != .placeholder {
        let d = hooks.locator.distanceFromOwnLine(route: g.route, path: g.path)
        var row = perRoute[g.route] ?? (0, 0, 0, 0)
        row.total += 1
        if d <= 3 {
            row.own += 1
        } else if !hooks.locator.isPatternHop(route: g.route, from: g.from, to: g.to) {
            row.rerouted += 1
            reroutes["\(g.route) \(name(g.from)) → \(name(g.to))", default: 0] += 1
        } else {
            row.odd += 1
            odd.append((d, String(format: "%@ %@ → %@: %.0f units from its own line on average (%@)", g.route, name(g.from),
                                  name(g.to), d, g.kind.rawValue)))
        }
        perRoute[g.route] = row
    }
    print("  route  glides  on own line  rerouted  off own line on a normal hop")
    for (route, r) in perRoute.sorted(by: { $0.key < $1.key }) {
        print(String(format: "  %-5@  %6d  %11d  %8d  %6d", route, r.total, r.own, r.rerouted, r.odd))
    }
    for o in odd.sorted(by: { $0.distance > $1.distance }).prefix(15) { print("  " + o.text) }
    if !reroutes.isEmpty { print("  rerouted hops (on another line's track):") }
    for (hop, n) in reroutes.sorted(by: { $0.value > $1.value }).prefix(15) { print("    \(n)×  \(hop)") }

    let under = glides.filter { !hooks.locator.overpasses(path: $0.path).isEmpty }
    print("\nGlides passing under another line (the dot slips under the overpass): \(under.count)")
    for g in under.prefix(10) {
        print(String(format: "  %@ %@ → %@: under %d band(s)", g.route, name(g.from), name(g.to),
                     hooks.locator.overpasses(path: g.path).count))
    }

    print("\nSlowest glides (longest on screen):")
    for g in glides.sorted(by: { ($0.end - $0.start) > ($1.end - $1.start) }).prefix(10) {
        print(String(format: "  %@ %@ → %@  %.0f s for %.0f units (%.2f units/s, %@)", g.route, name(g.from), name(g.to),
                     g.end - g.start, g.length, g.length / max(g.end - g.start, 0.01), g.kind.rawValue))
    }

    // The verdict (for tools/check.sh and the Subway Tests app). A jump isn't always the app's fault: the feed sometimes
    // contradicts itself about where a train is, so it's worth a look rather than a failure.
    print("")
    print(glides.isEmpty ? "FAIL: no train moved (no internet, or the MTA's feeds are down)" : "PASS: \(glides.count) glides in \(Int(seconds)) seconds")
    print(offTrack.isEmpty ? "PASS: every glide follows the drawn track" : "FAIL: \(offTrack.count) glides leave the drawn track")
    print(snaps.isEmpty ? "PASS: no dot jumps or slides sideways" : "WARN: \(snaps.count) jumps or sideways slides")
    print(odd.isEmpty ? "PASS: every train keeps to its own line, unless it's rerouted" : "PASS: \(odd.count) glides share another line's track, as the map draws them")
    exit(glides.isEmpty || !offTrack.isEmpty ? 1 : 0)
}

if let output = value(after: "--picker-snapshot") {
    // Renders the home-station picker to a PNG (dark appearance), with --home stations chosen and, with --line,
    // that line's stations listed.
    _ = NSApplication.shared  // AppKit controls only draw once the application object exists
    NSApp.setActivationPolicy(.prohibited)  // no Dock icon: this mode never shows a window
    guard let network = SubwayView(frame: .zero).testHooks?.network else { fail("network.json isn't bundled") }
    let chosen = value(after: "--home")?.split(separator: ",").map(String.init) ?? SubwaySettings.defaultHomeStations
    let picker = StationPickerController(network: network, selected: chosen, magnification: nil, onMagnification: { _ in }) { _ in }
    picker.view.appearance = NSAppearance(named: .darkAqua)
    picker.view.wantsLayer = true
    picker.view.layer?.backgroundColor = NSColor(white: 0.16, alpha: 1).cgColor  // the popover's dark background
    picker.browseLine(value(after: "--line"))
    let size = picker.view.fittingSize
    picker.view.frame = CGRect(origin: .zero, size: size)
    picker.view.layoutSubtreeIfNeeded()
    guard let rep = picker.view.bitmapImageRepForCachingDisplay(in: picker.view.bounds) else { fail("no bitmap") }
    NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
        picker.view.cacheDisplay(in: picker.view.bounds, to: rep)
    }
    let backed = NSImage(size: size)
    backed.lockFocus()
    rep.draw(in: NSRect(origin: .zero, size: size))
    backed.unlockFocus()
    guard let tiff = backed.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
    else { fail("png failed") }
    try png.write(to: URL(fileURLWithPath: output))
    print("wrote \(output) (\(Int(size.width))×\(Int(size.height)) pt)")
    exit(0)
}

if let output = value(after: "--record-feeds") {
    // Records the live feeds for replaying (--replay): a download every 30 s, like the app, for --seconds (default
    // 3600), each saved as it came: <output>/<unix time>/<feed>.pb (a feed that failed has no file that round).
    guard let hooks = SubwayView(frame: .zero).testHooks else { fail("network.json isn't bundled") }
    let settings = hooks.network.settings
    let seconds = Double(value(after: "--seconds") ?? "3600") ?? 3600
    let start = Date().timeIntervalSince1970
    var round = 0
    while Date().timeIntervalSince1970 < start + seconds {
        // Download (on a background task, waited for here).
        let at = Date().timeIntervalSince1970
        var feeds: [String: Data] = [:]
        let done = DispatchSemaphore(value: 0)
        Task.detached { feeds = await FeedClient.fetchRaw(settings: settings); done.signal() }
        done.wait()
        // Save the round.
        let dir = URL(fileURLWithPath: output).appendingPathComponent(String(Int(at)))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (feed, data) in feeds { try data.write(to: dir.appendingPathComponent("\(feed).pb")) }
        round += 1
        print("\(round): \(feeds.count) of \(settings.feeds.count) feeds at \(Date(timeIntervalSince1970: at))")
        fflush(stdout)
        // Next round 30 s after this one started.
        Thread.sleep(forTimeInterval: max(0, at + 30 - Date().timeIntervalSince1970))
    }
    exit(0)
}

if let dir = value(after: "--replay") {
    // Replays a recording (--record-feeds) through the app's motion, a tick a second with each round of downloads at
    // the time it was made, and checks every train's moves (MotionAudit). Feeds with no data run from the timetable, as
    // in the app. --time-lapse: instead, records the history from the recording and plays the time-lapse over it.
    // --json FILE writes the counts (for tools/check.sh).
    guard let hooks = SubwayView(frame: .zero).testHooks else { fail("network.json isn't bundled") }
    let network = hooks.network, locator = hooks.locator
    // The rounds, in order: <dir>/<unix time>/<feed>.pb.
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
    let rounds = names.compactMap { name in Double(name).map { (time: $0, dir: URL(fileURLWithPath: dir).appendingPathComponent(name)) } }
        .sorted { $0.time < $1.time }
    guard let firstRound = rounds.first, let lastRound = rounds.last else { fail("no recorded rounds in \(dir)") }
    let audit = MotionAudit(locator: locator)
    var routeOf: [String: String] = [:], tripOf: [String: Trip] = [:]
    audit.routeOf = { routeOf[$0] }
    var cache = FeedCache(feeds: network.settings.feeds, keepFor: network.settings.staleAfterS)
    let schedule = Schedule.loadBundled()
    let timeLapse = arguments.contains("--time-lapse")

    if timeLapse {
        // Time-lapse: the history of the whole recording, then the time-lapse's loop over it (20 times speed, a tick
        // every 0.25 s) for as long as the recording lasted divided by 20, plus a margin.
        let history = TripHistory(platforms: network.platforms, keep: lastRound.time - firstRound.time + 600)
        for round in rounds {
            cache.receive(FeedClient.loadEach(fromDirectory: round.dir, settings: network.settings), at: round.time)
            history.observe(cache.trips, at: round.time)
        }
        for record in history.records { routeOf[record.key] = record.value.route }
        let lapse = TimeLapse(locator: locator)
        lapse.minimumHistory = min(lapse.minimumHistory, lastRound.time - firstRound.time - 30)
        let wallSeconds = (lastRound.time - firstRound.time) / 20 + 30
        var wall = lastRound.time, lastClock = -Double.infinity, loops = 0
        while wall < lastRound.time + wallSeconds {
            let commands = lapse.update(history: history, wall: wall)
            // A new loop (the replay's clock went back): the audit starts afresh too.
            if let clock = lapse.clock(wall: wall) {
                if clock < lastClock { audit.restart(); loops += 1 }
                lastClock = clock
            }
            audit.observe(commands, now: wall)
            wall += 0.25
        }
        print(String(format: "time-lapse over %d rounds (%.0f min of history), %.0f s of replay: %d glides",
                     rounds.count, (lastRound.time - firstRound.time) / 60, wallSeconds, audit.glides))
    } else {
        // Live motion: the planner every second; each round arrives at its own time.
        let planner = MotionPlanner(locator: locator)
        var reasons: [String: String] = [:], clock = firstRound.time
        planner.standTrace = { key, why, before in reasons[key] = "\(why) (was \(before))" }
        audit.explain = { key in
            guard let trip = tripOf[key] else { return nil }
            let next = trip.upcoming.prefix(2).map { locator.stationOf($0.stop).map(locator.stationName) ?? $0.stop }
            return "\(trip.tripID): \(trip.status ?? "no train") \(trip.vehicleStop.map { locator.stationOf($0).map(locator.stationName) ?? $0 } ?? "-"), "
                + "next \(next.joined(separator: ", ")); placed \(locator.locate(trip, now: clock).how); planner: \(reasons[key] ?? "-")"
        }
        var next = 0, trips: [Trip] = [], scheduled: (at: Double, trips: [Trip])?
        var planSeconds = 0.0, ticks = 0  // the planner's own time, per tick
        var t = firstRound.time
        while t <= lastRound.time + 30 {
            // A round due: take it in, as FeedHub would.
            if next < rounds.count, rounds[next].time <= t {
                cache.receive(FeedClient.loadEach(fromDirectory: rounds[next].dir, settings: network.settings), at: rounds[next].time)
                next += 1
            }
            // The trains: live, plus the timetable's on lines without data (rebuilt every 15 s, as SubwayView does).
            trips = cache.trips
            if let schedule, !cache.withoutData.isEmpty {
                if scheduled == nil || t - scheduled!.at >= 15 {
                    scheduled = (t, schedule.trips(at: t, feeds: cache.withoutData, parkWindow: network.settings.parkWindowS))
                }
                trips += scheduled!.trips
            } else {
                scheduled = nil
            }
            clock = t
            let started = CFAbsoluteTimeGetCurrent()
            let commands = planner.update(trips: trips, now: t)
            planSeconds += CFAbsoluteTimeGetCurrent() - started
            ticks += 1
            // Each train's route and trip, by the planner's key for it.
            for trip in trips {
                guard let key = planner.keyOfTrip[trip.tripID] else { continue }
                routeOf[key] = trip.routeID
                tripOf[key] = trip
            }
            // --follow TEXT: every trip whose ID contains TEXT, each round (what the feed said) and each command.
            if let follow = value(after: "--follow") {
                let name = { (stop: String) in locator.stationOf(stop).map(locator.stationName) ?? stop }
                if next > 0, rounds[next - 1].time == t {
                    for trip in trips where trip.tripID.contains(follow) {
                        print(String(format: "+%4.0f s  %@ %@: %@ %@, next %@", t - firstRound.time, trip.feed.isEmpty ? "(timetable)" : trip.feed,
                                     trip.tripID, trip.status ?? "no train", trip.vehicleStop.map(name) ?? "-",
                                     trip.upcoming.prefix(3).map { "\(name($0.stop)) \(Int($0.time - t)) s" }.joined(separator: ", ")))
                    }
                }
                // Every 10 s: where the notebook's rule places it, and its first hop.
                if Int(t - firstRound.time) % 10 == 5 || arguments.contains("--every-tick") {
                    for trip in trips where trip.tripID.contains(follow) {
                        let legs = locator.legs(for: trip, now: t)
                        print(String(format: "+%4.0f s      placed %@; hop %@", t - firstRound.time, locator.locate(trip, now: t).how,
                                     legs?.first.map { "\(locator.stationName($0.from)) to \(locator.stationName($0.to)), arrives in \(Int($0.arrive - t)) s" } ?? "none"))
                    }
                }
                for command in commands {
                    let key: String
                    switch command { case .place(let k, _, _, _, _), .travel(let k, _, _), .remove(let k): key = k }
                    if key.contains(follow) { print(String(format: "+%4.0f s      ", t - firstRound.time) + "\(command)".prefix(140)) }
                }
            }
            audit.observe(commands, now: t)
            t += 1
        }
        print(String(format: "replayed %d rounds (%.0f min): %d glides; planner's reasons for fades: %@", rounds.count,
                     (lastRound.time - firstRound.time) / 60, audit.glides, "\(planner.stats.teleportReasons)"))
        print(String(format: "planner: %.2f ms a tick on average (%d ticks; about %.0f trains)", planSeconds / Double(max(ticks, 1)) * 1000,
                     ticks, Double(trips.count)))
    }

    // Report: counts, then each problem (up to 15 of each kind).
    for kind in MotionAudit.Kind.allCases {
        let list = audit.problems.filter { $0.kind == kind }
        print("\(kind.rawValue): \(list.count)")
        for p in list.prefix(15) {
            print(String(format: "    %@ at +%.0f s: %@", p.route, p.time - firstRound.time, p.detail))
        }
    }
    if let json = value(after: "--json") {
        try JSONSerialization.data(withJSONObject: audit.summary, options: [.sortedKeys, .prettyPrinted])
            .write(to: URL(fileURLWithPath: json))
    }
    exit(0)
}

if let original = value(after: "--drawing-audit") {
    // Our map against the MTA's PDF it was drawn from (DrawingAudit): are all the lines in the same places and colors, whole,
    // and is there nothing on the dark map that shouldn't be there? --map FILE: check that PDF instead of the bundled one.
    let isLight = arguments.contains("--light"), resources = SubwayView.resources
    let bundled = { (name: String) in resources.url(forResource: name, withExtension: "pdf") }
    guard let hooks = SubwayView(frame: .zero).testHooks,
          let map = value(after: "--map").map({ URL(fileURLWithPath: $0) }) ?? bundled(isLight ? "map_light" : "map_black")
    else { fail("network.json or the map isn't bundled") }
    guard let audit = DrawingAudit(original: URL(fileURLWithPath: original), ours: map, light: isLight ? nil : bundled("map_light"), network: hooks.network)
    else { fail("couldn't read \(original) (the notebook downloads it to data/subway_diagram.pdf)") }
    let (linePixels, spots) = audit.run()
    for spot in spots.prefix(60) {
        print(String(format: "  %@: %.1f x %.1f units at %.1f, %.1f (%d pixels)", spot.kind.rawValue, spot.box.width, spot.box.height,
                     spot.box.midX, spot.box.midY, spot.pixels))
    }
    var counts = ["line pixels": linePixels]
    for kind in DrawingAudit.Kind.allCases { counts[kind.rawValue] = spots.filter { $0.kind == kind }.count }
    print(counts.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", "))
    if let json = value(after: "--json") {
        try JSONSerialization.data(withJSONObject: counts, options: [.sortedKeys, .prettyPrinted]).write(to: URL(fileURLWithPath: json))
    }
    exit(0)
}

if arguments.contains("--pixel-audit") {
    // Every glide of every line run (or one route: --route R) against the finished map picture (PixelAudit): is the dot
    // hidden exactly where another line is drawn over its own, always on a line, and in the middle of it?
    // --png DIR: a close-up of each problem. --json FILE: the counts (for tools/check.sh).
    guard let hooks = SubwayView(frame: .zero).testHooks,
          let url = SubwayView.resources.url(forResource: arguments.contains("--light") ? "map_light" : "map_black", withExtension: "pdf"),
          let document = MapDocument(url: url),
          let audit = PixelAudit(document: document, network: hooks.network, locator: hooks.locator)
    else { fail("network.json or the map isn't bundled") }
    let network = hooks.network, locator = hooks.locator, only = value(after: "--route")
    print("line colors as drawn: " + audit.learned.map { "\($0.color) \($0.drawn.joined(separator: "/"))" }.joined(separator: ", "))
    // Each hop's glide once (patterns share hops), with how many trains a day make it.
    var hops: [String: (route: String, glide: MotionPlanner.Glide, trips: Int)] = [:], order: [String] = []
    for run in LineRunner.runAll(network.patterns.filter { only == nil || $0.route == only }, network: network) {
        for glide in run.check.glides {
            let key = "\(run.pattern.route)|\(glide.from)|\(glide.to)"
            if hops[key] == nil { hops[key] = (run.pattern.route, glide, 0); order.append(key) }
            hops[key]!.trips += run.pattern.trips
        }
    }
    var problems: [(PixelAudit.Problem, Int, [CGPoint])] = [], judged: [String: (hops: Int, units: Double, covered: Double)] = [:]
    for key in order {
        let hop = hops[key]!
        let result = audit.check(route: hop.route, from: hop.glide.from, to: hop.glide.to, path: hop.glide.path)
        problems += result.problems.map { ($0, hop.trips, hop.glide.path) }
        let before = judged[hop.route] ?? (0, 0, 0)
        judged[hop.route] = (before.hops + 1, before.units + result.judged, before.covered + result.covered)
    }
    let kinds = PixelAudit.Kind.allCases
    print("route  hops  units judged  units under a line  " + kinds.map(\.rawValue).joined(separator: " | "))
    for (route, j) in judged.sorted(by: { $0.key.localizedStandardCompare($1.key) == .orderedAscending }) {
        print(String(format: "%-5@ %5d %13.0f %19.0f  ", route, j.hops, j.units, j.covered)
              + kinds.map { kind in String(problems.filter { $0.0.route == route && $0.0.kind == kind }.count) }.joined(separator: " | "))
    }
    // The problems, most visible first within each kind.
    var number = 0, numbered: [(Int, PixelAudit.Problem, [CGPoint])] = []
    for kind in kinds {
        let list = problems.filter { $0.0.kind == kind }.sorted { $0.0.length > $1.0.length }
        print("\(kind.rawValue): \(list.count)")
        for (p, trips, path) in list {
            number += 1
            numbered.append((number, p, path))
            print(String(format: "  %3d. %@ %@ to %@: %.1f units, %@ (%d trains a day; near %.0f, %.0f)", number, p.route,
                         locator.stationName(p.from), locator.stationName(p.to), p.length, p.detail, trips, p.at.x, p.at.y))
        }
    }
    if let json = value(after: "--json") {
        var summary = ["glides": order.count]
        for kind in kinds { summary[kind.rawValue] = problems.filter { $0.0.kind == kind }.count }
        try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys, .prettyPrinted]).write(to: URL(fileURLWithPath: json))
    }
    if let dir = value(after: "--png") {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for (n, p, path) in numbered.prefix(120) {
            // 60 map units square at 8 pixels a unit: the path, white where the dot shows and yellow where it's hidden.
            let area = CGRect(x: p.at.x - 30, y: p.at.y - 30, width: 60, height: 60)
            guard let map = document.renderImage(mapRect: area, pixelSize: CGSize(width: 480, height: 480)),
                  let ctx = CGContext(data: nil, width: 480, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { continue }
            ctx.draw(map, in: CGRect(x: 0, y: 0, width: 480, height: 480))
            ctx.scaleBy(x: 8, y: 8)
            ctx.translateBy(x: -area.minX, y: -area.minY)
            let line = Polyline(path), bands = locator.overpasses(path: path)
            for along in stride(from: CGFloat(0), through: line.length, by: 0.5) {
                let q = line.point(at: along)
                ctx.setFillColor(bands.contains { $0.contains(q) } ? CGColor(red: 1, green: 0.9, blue: 0, alpha: 1) : CGColor(gray: 1, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: q.x - 0.5, y: q.y - 0.5, width: 1, height: 1))
            }
            ctx.setStrokeColor(CGColor(red: 1, green: 0, blue: 1, alpha: 1))
            ctx.setLineWidth(0.4)
            ctx.strokeEllipse(in: CGRect(x: p.at.x - 5, y: p.at.y - 5, width: 10, height: 10))
            try NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: "\(dir)/pixel-\(n).png"))
        }
        print("wrote \(min(numbered.count, 120)) close-ups to \(dir)")
    }
    exit(0)
}

if arguments.contains("--station-audit") {
    // Every station of every route (or one: --route R) as the timetable stops there: is the train standing on a circle of the
    // map, or on its track, or on nothing? --png DIR: a sheet per route, every stop with the train's bullet drawn on it.
    guard let hooks = SubwayView(frame: .zero).testHooks,
          let url = SubwayView.resources.url(forResource: arguments.contains("--light") ? "map_light" : "map_black", withExtension: "pdf"),
          let document = MapDocument(url: url),
          let audit = PixelAudit(document: document, network: hooks.network, locator: hooks.locator)
    else { fail("network.json or the map isn't bundled") }
    let network = hooks.network, locator = hooks.locator, only = value(after: "--route")
    // Each route's stops, in the order of its patterns (busiest first), with the trains a day stopping there and the hop on.
    struct Stop { let station: String; var trips: Int; let next: String? }
    var stops: [String: [Stop]] = [:]
    for pattern in network.patterns where only == nil || pattern.route == only {
        let ids = pattern.stops.compactMap(locator.stationOf)
        for (i, s) in ids.enumerated() {
            if let k = stops[pattern.route, default: []].firstIndex(where: { $0.station == s }) {
                stops[pattern.route]![k].trips += pattern.trips
            } else {
                stops[pattern.route, default: []].append(Stop(station: s, trips: pattern.trips, next: i + 1 < ids.count ? ids[i + 1] : nil))
            }
        }
    }
    let routes = stops.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    var counts: [PixelAudit.Stand: Int] = [:]
    for route in routes {
        for stop in stops[route]! {
            let p = locator.standPoint(route: route, station: stop.station, to: stop.next), stand = audit.stand(at: p)
            counts[stand, default: 0] += 1
            if stand != .circle {
                print(String(format: "  %@ at %@: %@ (%d trains a day; %.0f, %.0f)", route, locator.stationName(stop.station), stand.rawValue,
                             stop.trips, p.x, p.y))
            }
        }
    }
    print(PixelAudit.Stand.allCases.map { "\($0.rawValue): \(counts[$0] ?? 0)" }.joined(separator: ", "))
    if let json = value(after: "--json") {
        try JSONSerialization.data(withJSONObject: ["stops": counts.values.reduce(0, +), "standing on nothing": counts[.nothing] ?? 0],
                                   options: [.sortedKeys, .prettyPrinted]).write(to: URL(fileURLWithPath: json))
    }
    if let dir = value(after: "--png"),
       let film = GlideFilm(document: document, locator: locator,
                            colors: network.routes.mapValues { (NSColor(hex: $0.color), NSColor(hex: $0.textColor)) }, units: 44) {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if arguments.contains("--light") { film.panel.theme = .light }  // the bullets as the light map has them
        let cell = 230, columns = 9, caption = 22
        for route in routes {
            let list = stops[route]!, rows = (list.count + columns - 1) / columns
            let sheet = CGContext(data: nil, width: cell * columns, height: (cell + caption) * rows, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            for (i, stop) in list.enumerated() {
                let p = locator.standPoint(route: route, station: stop.station, to: stop.next)
                film.look(at: p)
                film.panel.clearTrains()
                film.panel.apply([.place(key: "s", point: p, look: .stopped, route: route,
                                         heading: stop.next.flatMap { locator.departureHeading(route: route, from: stop.station, to: $0) })],
                                 animated: false, fadeIn: false)
                CATransaction.flush()
                let x = (i % columns) * cell, y = (rows - 1 - i / columns) * (cell + caption)
                if let image = film.image(film.frame(at: CACurrentMediaTime() + 5)) {
                    sheet.draw(image, in: CGRect(x: x + 1, y: y + 1, width: cell - 2, height: cell - 2))
                }
                let text = NSAttributedString(string: "\(i + 1) \(locator.stationName(stop.station))", attributes: [
                    .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.white])
                sheet.saveGState()
                sheet.clip(to: CGRect(x: x, y: y + cell, width: cell - 4, height: caption))
                sheet.textPosition = CGPoint(x: x + 4, y: y + cell + 6)
                CTLineDraw(CTLineCreateWithAttributedString(text), sheet)
                sheet.restoreGState()
            }
            try NSBitmapImageRep(cgImage: sheet.makeImage()!).representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: "\(dir)/stops-\(route).png"))
        }
        print("wrote \(routes.count) sheets to \(dir)")
    }
    exit(0)
}

if arguments.contains("--film-audit") {
    // Every glide of every line run (or one route: --route R), filmed as the screensaver draws it (GlideFilm): across each
    // crossing in fine steps, and here and there in between. Is the drawn dot whole on its line, and gone under the others?
    guard let hooks = SubwayView(frame: .zero).testHooks,
          let url = SubwayView.resources.url(forResource: "map_black", withExtension: "pdf"), let document = MapDocument(url: url),
          let film = GlideFilm(document: document, locator: hooks.locator, colors: [:])
    else { fail("network.json isn't bundled, or this Mac has no Metal") }
    let only = value(after: "--route"), clock = Date()
    var seen = Set<String>(), rows: [String: (glides: Int, crossings: Int, read: Int, wrong: Int)] = [:], notes: [String] = []
    for run in LineRunner.runAll(hooks.network.patterns.filter { only == nil || $0.route == only }, network: hooks.network) {
        for glide in run.check.glides where seen.insert("\(run.pattern.route)|\(glide.from)|\(glide.to)").inserted {
            let line = Polyline(glide.path), bands = hooks.locator.overpasses(path: glide.path)
            // Where the dot goes under and comes out: a frame every map unit and a half around each; elsewhere every 30.
            var edges: [CGFloat] = [], before = bands.contains { $0.contains(line.point(at: 0)) }
            for at in stride(from: CGFloat(0.5), through: line.length, by: 0.5) {
                let now = bands.contains { $0.contains(line.point(at: at)) }
                if now != before { edges.append(at) }
                before = now
            }
            let spots = Array(stride(from: CGFloat(3), to: line.length, by: 1.5)).filter { at in
                edges.contains { abs($0 - at) < 6 } || Int(at / 1.5) % 20 == 0 }
            let result = film.check(path: glide.path, at: spots)
            let row = rows[run.pattern.route] ?? (0, 0, 0, 0)
            rows[run.pattern.route] = (row.glides + 1, row.crossings + (edges.count + 1) / 2, row.read + result.read, row.wrong + result.wrong.count)
            if let first = result.wrong.first {
                notes.append(String(format: "%@ %@ to %@: %d of %d spots, %@ near (%.0f, %.0f)", run.pattern.route,
                                    hooks.locator.stationName(glide.from), hooks.locator.stationName(glide.to), result.wrong.count,
                                    result.read, first.what, first.at.x, first.at.y))
            }
        }
    }
    print("route  glides  crossings  spots read  wrong")
    for (route, r) in rows.sorted(by: { $0.key.localizedStandardCompare($1.key) == .orderedAscending }) {
        print(String(format: "%-5@ %7d %10d %11d %6d", route, r.glides, r.crossings, r.read, r.wrong))
    }
    print(String(format: "%d glides, %d crossings, %d spots read, %d wrong (%.0f s)", rows.values.map(\.glides).reduce(0, +),
                 rows.values.map(\.crossings).reduce(0, +), rows.values.map(\.read).reduce(0, +), rows.values.map(\.wrong).reduce(0, +),
                 -clock.timeIntervalSinceNow))
    for note in notes.prefix(40) { print("  " + note) }
    if let json = value(after: "--json") {
        try JSONSerialization.data(withJSONObject: ["glides": seen.count, "spots drawn wrongly": rows.values.map(\.wrong).reduce(0, +)],
                                   options: [.sortedKeys, .prettyPrinted]).write(to: URL(fileURLWithPath: json))
    }
    exit(0)
}

if let output = value(after: "--film-test") {
    // One glide filmed as the screensaver draws it: --film-test out.png --hop ROUTE FROM TO, 8 frames, for a look at the
    // drawing. --leaving: instead, its first second and a half, as the waiting bullet turns into the moving dot;
    // --arriving: the last of the glide, and the dot turning into the bullet.
    guard let hooks = SubwayView(frame: .zero).testHooks, let i = arguments.firstIndex(of: "--hop"), i + 3 < arguments.count,
          let url = SubwayView.resources.url(forResource: "map_black", withExtension: "pdf"), let document = MapDocument(url: url),
          let film = GlideFilm(document: document, locator: hooks.locator,
                               colors: hooks.network.routes.mapValues { (NSColor(hex: $0.color), NSColor(hex: $0.textColor)) })
    else { fail("needs --hop ROUTE FROM TO") }
    let path = hooks.locator.hopLine(route: arguments[i + 1], from: arguments[i + 2], to: arguments[i + 3]).line
    let route = arguments[i + 1], leaving = arguments.contains("--leaving"), arriving = arguments.contains("--arriving")
    let here = hooks.locator.standPoint(route: route, station: arguments[i + 2], to: arguments[i + 3])
    let there = hooks.locator.standPoint(route: route, station: arguments[i + 3], from: arguments[i + 2])
    let points = (hypot(here.x - path.points[0].x, here.y - path.points[0].y) > 0.5 ? [here] : []) + path.points
    let seconds = 20.0
    film.look(at: leaving ? here : arriving ? there : path.point(at: path.length / 2))
    if leaving || arriving {
        film.panel.apply([.place(key: "t", point: here, look: .stopped, route: route,
                                 heading: hooks.locator.departureHeading(route: route, from: arguments[i + 2], to: arguments[i + 3]))], fadeIn: false)
        CATransaction.flush()
        _ = film.frame(at: CACurrentMediaTime() + 1)
        Thread.sleep(forTimeInterval: 0.6)  // the bullet has settled
    }
    film.panel.apply([.travel(key: "t", path: points, duration: leaving || arriving ? seconds : 10)], fadeIn: false)
    CATransaction.flush()
    var start = CACurrentMediaTime()
    // The moments: evenly through the glide, or close together at its start or end.
    var times = (1...8).map { 10 * Double($0) / 9 }
    if leaving { times = [0.02, 0.1, 0.2, 0.3, 0.45, 1.5, 3, 4.5] }
    if arriving { times = [14, 17, 18.5, 19.8, 0.02, 0.12, 0.25, 0.6] }
    let sheet = CGContext(data: nil, width: film.size * 4, height: film.size * 2, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    for k in 0..<8 {
        if arriving, k == 4 {  // it arrives: the planner stands it at the station
            film.panel.clearTrains()
            film.panel.apply([.place(key: "t", point: there, look: .moving, route: route)], fadeIn: false)
            CATransaction.flush()
            _ = film.frame(at: CACurrentMediaTime())
            Thread.sleep(forTimeInterval: 0.1)
            film.panel.apply([.place(key: "t", point: there, look: .stopped, route: route)], fadeIn: false)
            CATransaction.flush()
            start = CACurrentMediaTime()
        }
        if let image = film.image(film.frame(at: start + times[k])) {
            sheet.draw(image, in: CGRect(x: (k % 4) * film.size, y: (1 - k / 4) * film.size, width: film.size, height: film.size))
        }
    }
    try NSBitmapImageRep(cgImage: sheet.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
    exit(0)
}

if arguments.contains("--line-runs") {
    // Line runs (LineRun.swift): one train at a time along every stop pattern of every route (or one route: --route R),
    // first station to last, moved by the app's own MotionPlanner on a simulated clock, with every move its dot makes
    // checked against the map. --png DIR also draws each route's runs on the map: DIR/line-<route>.png.
    guard let hooks = SubwayView(frame: .zero).testHooks else { fail("network.json isn't bundled") }
    let network = hooks.network, locator = hooks.locator
    let only = value(after: "--route")
    let name = { (id: String) in locator.stationName(id) }
    let routeOrder = { (a: String, b: String) in a.localizedStandardCompare(b) == .orderedAscending }

    // Run every pattern, route by route.
    var runs: [String: [LineRunner.Run]] = [:]
    let clock = Date()
    for run in LineRunner.runAll(network.patterns.filter { only == nil || $0.route == only }, network: network) {
        runs[run.pattern.route, default: []].append(run)
    }
    let allRuns = runs.values.flatMap { $0 }
    // --trace: for each run with problems, its stations and every glide (for tracking a problem down).
    if arguments.contains("--trace") {
        for run in allRuns.sorted(by: { routeOrder($0.pattern.route, $1.pattern.route) }) where !run.check.problems.isEmpty {
            print("\(run.pattern.route) (\(run.pattern.trips) trains a day): " + run.check.stations.map(name).joined(separator: ", "))
            for g in run.check.glides {
                print(String(format: "    %@ → %@  %@, %.0f units", name(g.from), name(g.to), g.kind.rawValue, g.length))
            }
            for p in run.check.problems { print("    PROBLEM \(p.kind.rawValue): \(p.detail)") }
        }
    }
    print(String(format: "%d runs (every stop pattern of %d routes) in %.0f s; %d glides", allRuns.count, runs.count,
                 -clock.timeIntervalSinceNow, allRuns.map(\.check.glides.count).reduce(0, +)))

    // Per route: how many of each problem (every occurrence, over all its patterns).
    let kinds = LineRunCheck.Kind.allCases
    print("\nroute  runs  glides  " + kinds.map(\.rawValue).joined(separator: " | "))
    for (route, list) in runs.sorted(by: { routeOrder($0.key, $1.key) }) {
        let problems = list.flatMap(\.check.problems)
        let counts = kinds.map { kind in problems.filter { $0.kind == kind }.count }
        print(String(format: "%-5@ %5d %7d  ", route, list.count, list.map(\.check.glides.count).reduce(0, +))
              + counts.map(String.init).joined(separator: " | "))
    }

    // Each distinct problem once (the same kind on the same hop), numbered, with how many patterns show it and how
    // many trains a day run those patterns.
    struct Distinct { let problem: LineRunCheck.Problem; var patterns: Int; var trips: Int }
    var distinct: [String: Distinct] = [:]
    var order: [String] = []
    for (_, list) in runs.sorted(by: { routeOrder($0.key, $1.key) }) {
        for run in list {
            var seenHere = Set<String>()
            for problem in run.check.problems {
                let key = "\(problem.kind.rawValue)|\(problem.route)|\(problem.from)|\(problem.to)"
                guard seenHere.insert(key).inserted else { continue }
                if distinct[key] == nil { order.append(key); distinct[key] = Distinct(problem: problem, patterns: 0, trips: 0) }
                distinct[key]!.patterns += 1
                distinct[key]!.trips += run.pattern.trips
            }
        }
    }
    // --json FILE: the counts (for tools/check.sh): every occurrence of each kind, and the distinct problems.
    if let json = value(after: "--json") {
        var summary: [String: Int] = ["runs": allRuns.count, "glides": allRuns.map(\.check.glides.count).reduce(0, +),
                                      "distinct problems": distinct.count]
        let problems = allRuns.flatMap(\.check.problems)
        for kind in kinds { summary[kind.rawValue] = problems.filter { $0.kind == kind }.count }
        try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys, .prettyPrinted]).write(to: URL(fileURLWithPath: json))
    }
    print("\n\(order.count) distinct problems (kind and hop), numbered as on the --png maps:")
    var numbers: [String: Int] = [:]
    for (n, key) in order.enumerated() {
        let d = distinct[key]!, p = d.problem
        numbers[key] = n + 1
        let hop = p.from == p.to ? "at \(name(p.from))" : "\(name(p.from)) → \(name(p.to))"
        print(String(format: "  %3d. %@ %@: %@, %@ (%d pattern%@, %d trains a day; near %.0f, %.0f)", n + 1, p.route, hop,
                     p.kind.rawValue, p.detail, d.patterns, d.patterns == 1 ? "" : "s", d.trips, p.at.x, p.at.y))
    }

    // Maps: each route's glides on the map, solid where the dot shows and dashed where it's hidden under another
    // line, with each problem as a red ring and its number (DIR/line-<route>.png); and a close-up of each problem
    // (DIR/problem-<number>.png), with only that hop's glide drawn.
    if let dir = value(after: "--png") {
        guard let url = SubwayView.resources.url(forResource: "map_black", withExtension: "pdf"), let document = MapDocument(url: url)
        else { fail("map_black.pdf isn't bundled") }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        /// Draws `area` of the map at `scale` pixels per map unit (dimmed by `dim`), the glides on it, and the rings
        /// of the problems `marked`; writes it to `file`.
        func draw(_ area: CGRect, scale: CGFloat, dim: CGFloat, glides: [MotionPlanner.Glide], marked: [String], to file: String) throws {
            let size = CGSize(width: (area.width * scale).rounded(), height: (area.height * scale).rounded())
            guard let map = document.renderImage(mapRect: area, pixelSize: size),
                  let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return }
            // The map, dimmed so the runs stand out.
            ctx.draw(map, in: CGRect(origin: .zero, size: size))
            ctx.setFillColor(CGColor(gray: 0, alpha: dim))
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -area.minX, y: -area.minY)
            let unit = 3 / scale  // line widths and text sized in pixels, whatever the scale
            // Each glide once (patterns share hops), split into shown and hidden pieces as the app hides the dot.
            var drawn = Set<String>()
            for glide in glides where drawn.insert("\(glide.from)|\(glide.to)").inserted {
                let line = Polyline(glide.path)
                guard line.length > 0 else { continue }
                let bands = locator.overpasses(path: glide.path)
                var along: CGFloat = 0, piece: [CGPoint] = [line.point(at: 0)]
                var hidden = bands.contains { $0.contains(piece[0]) }
                func stroke(_ pts: [CGPoint], hidden: Bool) {
                    ctx.setStrokeColor(hidden ? CGColor(red: 1, green: 0.85, blue: 0.2, alpha: 1) : CGColor(gray: 1, alpha: 1))
                    ctx.setLineWidth((hidden ? 1.2 : 1) * unit)
                    ctx.setLineDash(phase: 0, lengths: hidden ? [2.5 * unit, 2 * unit] : [])
                    ctx.addLines(between: pts)
                    ctx.strokePath()
                }
                while along < line.length {
                    along = min(along + 0.5, line.length)
                    let p = line.point(at: along), h = bands.contains { $0.contains(p) }
                    piece.append(p)
                    if h != hidden || along >= line.length {
                        stroke(piece, hidden: hidden)
                        piece = [p]
                        hidden = h
                    }
                }
            }
            ctx.setLineDash(phase: 0, lengths: [])
            // Problems: a red ring and the number from the printed list.
            for key in marked {
                let p = distinct[key]!.problem.at
                ctx.setStrokeColor(CGColor(red: 1, green: 0.15, blue: 0.15, alpha: 1))
                ctx.setLineWidth(1.2 * unit)
                ctx.strokeEllipse(in: CGRect(x: p.x - 5 * unit, y: p.y - 5 * unit, width: 10 * unit, height: 10 * unit))
                let label = NSAttributedString(string: "\(numbers[key]!)", attributes: [
                    .font: NSFont.boldSystemFont(ofSize: 7 * unit), .foregroundColor: NSColor(srgbRed: 1, green: 0.3, blue: 0.3, alpha: 1)])
                ctx.textPosition = CGPoint(x: p.x + 6 * unit, y: p.y + 3 * unit)
                CTLineDraw(CTLineCreateWithAttributedString(label), ctx)
            }
            guard let image = ctx.makeImage(),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
            try png.write(to: URL(fileURLWithPath: file))
        }

        // A map per route: all its glides and problems.
        for (route, list) in runs {
            let glides = list.flatMap(\.check.glides)
            let points = glides.flatMap(\.path)
            guard !points.isEmpty else { continue }
            let xs = points.map(\.x), ys = points.map(\.y)
            let area = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
                .insetBy(dx: -30, dy: -30).intersection(document.bounds)
            try draw(area, scale: 3, dim: 0.45, glides: glides, marked: order.filter { distinct[$0]!.problem.route == route },
                     to: "\(dir)/line-\(route).png")
        }
        // A close-up per problem: 60 map units square at 8 pixels per unit, with that hop's glide.
        for key in order {
            let p = distinct[key]!.problem
            let glides = (runs[p.route] ?? []).flatMap(\.check.glides).filter { $0.from == p.from && $0.to == p.to }
            let area = CGRect(x: p.at.x - 30, y: p.at.y - 30, width: 60, height: 60)
            try draw(area, scale: 8, dim: 0.2, glides: glides, marked: [key], to: "\(dir)/problem-\(numbers[key]!).png")
        }
        print("wrote \(runs.count) route maps and \(order.count) problem close-ups to \(dir)")
    }
    exit(0)
}

if let output = value(after: "--path-report") {
    // Checks the track every hop is drawn along (Locator.hopLine), for every pair of neighboring stations in every
    // stop pattern: hops that fall back to a straight line, and hops whose path is much longer than the direct
    // distance (wandering along the wrong stretch of line). Writes <output>.png: the map with straight hops in red
    // and long ones in yellow, and prints the worst, weighted by how many trips a day use them.
    let view = SubwayView(frame: .zero)
    guard let hooks = view.testHooks, let document = MapDocument(url: SubwayView.resources.url(forResource: "map_black",
                                                                                                 withExtension: "pdf")!)
    else { fail("network.json or map_black.pdf isn't bundled") }
    let network = hooks.network, locator = hooks.locator
    struct Hop { let route: String, from: String, to: String; var trips: Int; let line: Polyline; let followed: Bool; let ratio: CGFloat }
    var hops: [String: Hop] = [:]
    for pattern in network.patterns {
        var stations: [String] = []
        for stop in pattern.stops { if let s = locator.stationOf(stop), stations.last != s { stations.append(s) } }
        for (a, b) in zip(stations, stations.dropFirst()) {
            let key = "\(pattern.route)|\(a)|\(b)"
            if hops[key] != nil { hops[key]!.trips += pattern.trips; continue }
            let (line, followed) = locator.hopLine(route: pattern.route, from: a, to: b)
            let pa = locator.stationPoint(route: pattern.route, station: a), pb = locator.stationPoint(route: pattern.route, station: b)
            let direct = max(hypot(pb.x - pa.x, pb.y - pa.y), 1)
            hops[key] = Hop(route: pattern.route, from: a, to: b, trips: pattern.trips, line: line, followed: followed,
                            ratio: line.length / direct)
        }
    }
    let straight = hops.values.filter { !$0.followed }, long = hops.values.filter { $0.followed && $0.ratio > 1.5 }
    func name(_ id: String) -> String { network.stations[id]?.name ?? id }
    print("\(hops.count) hops: \(hops.count - straight.count - long.count) follow the track, \(straight.count) straight lines, \(long.count) more than 1.5× the direct distance")
    print("trips a day on straight hops: \(straight.map(\.trips).reduce(0, +)), on long hops: \(long.map(\.trips).reduce(0, +))")
    for hop in straight.sorted(by: { $0.trips > $1.trips }).prefix(12) {
        print(String(format: "  straight %@  %@ → %@  (%d trips/day, %.0f units)", hop.route, name(hop.from), name(hop.to), hop.trips, hop.line.length))
    }
    for hop in long.sorted(by: { $0.ratio * CGFloat($0.trips) > $1.ratio * CGFloat($1.trips) }).prefix(12) {
        print(String(format: "  long %.1f×  %@  %@ → %@  (%d trips/day)", hop.ratio, hop.route, name(hop.from), name(hop.to), hop.trips))
    }
    // The map at 2 pixels per unit with the problem hops drawn on top.
    let scale: CGFloat = 2
    let size = CGSize(width: document.bounds.width * scale, height: document.bounds.height * scale)
    guard let map = document.renderImage(mapRect: document.bounds, pixelSize: size),
          let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                  | CGBitmapInfo.byteOrder32Little.rawValue) else { fail("render failed") }
    ctx.draw(map, in: CGRect(origin: .zero, size: size))
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: -document.bounds.minX, y: -document.bounds.minY)
    for (hop, color) in straight.map({ ($0, CGColor(red: 1, green: 0.1, blue: 0.1, alpha: 0.9)) })
        + long.map({ ($0, CGColor(red: 1, green: 0.9, blue: 0, alpha: 0.9)) }) {
        ctx.setStrokeColor(color)
        ctx.setLineWidth(3)
        ctx.addLines(between: hop.line.points)
        ctx.strokePath()
    }
    guard let image = ctx.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else { fail("png failed") }
    try png.write(to: URL(fileURLWithPath: output + ".png"))
    print("wrote \(output).png")
    exit(0)
}

if arguments.contains("--time-lapse-report") {
    // Records live history like the app (a download every 30 s) for --record seconds (default 420), then runs the
    // time-lapse over it for --seconds of wall time (default 60) and checks the replay is smooth: every glide must
    // start where its dot already is, and dots should not vanish mid-loop.
    let view = SubwayView(frame: .zero)
    guard let hooks = view.testHooks else { fail("network.json isn't bundled") }
    let network = hooks.network
    let record = Double(value(after: "--record") ?? "420") ?? 420
    let seconds = Double(value(after: "--seconds") ?? "60") ?? 60
    let history = TripHistory(platforms: network.platforms, keep: 2000)
    var cache = FeedCache(feeds: network.settings.feeds, keepFor: network.settings.staleAfterS)
    let recordStart = Date().timeIntervalSince1970
    var next = recordStart
    while next <= recordStart + record {
        Thread.sleep(forTimeInterval: max(0, next - Date().timeIntervalSince1970))
        var result: (feeds: [String: [Trip]], fetchedAt: Double)?
        let done = DispatchSemaphore(value: 0)
        Task.detached { result = await FeedClient.fetchEach(settings: network.settings); done.signal() }
        done.wait()
        cache.receive(result!.feeds, at: result!.fetchedAt)
        history.observe(cache.trips, at: result!.fetchedAt)
        next += 30
    }
    let visits = history.records.values.map(\.visits.count)
    print(String(format: "recorded %.0f s: %d trips, %d station visits (%d from 'stopped at', %d from predictions)",
                 record, history.records.count, visits.reduce(0, +), history.arrivalsFromStopped, history.arrivalsFromPrediction))

    let lapse = TimeLapse(locator: hooks.locator)
    lapse.minimumHistory = min(lapse.minimumHistory, record - 30)
    var position: [String: CGPoint] = [:]  // where each dot is (or is heading)
    var shownCounts: [Int] = [], glideSeconds: [Double] = []
    var glides = 0, places = 0, removes = 0, loops = 0, jumps = 0
    var worstJump: CGFloat = 0
    var jumpExamples: [(distance: CGFloat, text: String)] = []
    func noteJump(_ key: String, _ kind: String, from p: CGPoint, to q: CGPoint, clock: Double?) {
        let d = hypot(p.x - q.x, p.y - q.y)
        jumps += 1
        worstJump = max(worstJump, d)
        let visits = history.records[key]?.visits.map { v in
            String(format: "%@ %.0f–%.0f", v.station, v.arrive - (clock ?? 0), v.depart - (clock ?? 0)) } ?? []
        jumpExamples.append((d, String(format: "%@ %@ by %.0f units; visits (s from now): %@", key, kind, d,
                                       visits.joined(separator: ", "))))
    }
    let start = Date().timeIntervalSince1970
    var wall = start
    var lastClock: Double?
    // CPU cost of the main-thread work each glide causes in the app: the time-lapse's own update, and the overpass
    // bands TrainLayers looks up and combines into a mask (once per map panel).
    var updateSeconds = 0.0, overpassSeconds = 0.0, maskSeconds = 0.0, masked = 0
    while wall < start + seconds {
        let t0 = CFAbsoluteTimeGetCurrent()
        let commands = lapse.update(history: history, wall: wall)
        updateSeconds += CFAbsoluteTimeGetCurrent() - t0
        for case .travel(_, let path, _) in commands {
            let t1 = CFAbsoluteTimeGetCurrent()
            let bands = hooks.locator.overpasses(path: path)
            let t2 = CFAbsoluteTimeGetCurrent()
            if let first = bands.first {
                masked += 1
                _ = CGPath(rect: CGRect(x: -2000, y: -2000, width: 6000, height: 6000), transform: nil)
                    .subtracting(bands.dropFirst().reduce(first) { $0.union($1) })
            }
            overpassSeconds += t2 - t1
            maskSeconds += CFAbsoluteTimeGetCurrent() - t2
        }
        if let clock = lapse.clock(wall: wall), let previous = lastClock, clock < previous { loops += 1 }
        lastClock = lapse.clock(wall: wall)
        for command in commands {
            switch command {
            case .place(let key, let point, _, _, _):
                if let p = position[key], hypot(p.x - point.x, p.y - point.y) > 2 {
                    noteJump(key, "stop", from: p, to: point, clock: lapse.clock(wall: wall))
                }
                position[key] = point; places += 1
            case .travel(let key, let path, let duration):
                if let p = position[key], let first = path.first, hypot(p.x - first.x, p.y - first.y) > 2 {
                    noteJump(key, "glide", from: p, to: first, clock: lapse.clock(wall: wall))
                }
                position[key] = path.last; glides += 1; glideSeconds.append(duration)
            case .remove(let key):
                position[key] = nil; removes += 1
            }
        }
        shownCounts.append(position.count)
        wall += 0.25
    }
    print(String(format: "main-thread work per second of replay: update %.1f ms, overpass lookup %.1f ms, mask shapes %.1f ms "
                 + "(%d of %d glides pass under a line)", updateSeconds / seconds * 1000, overpassSeconds / seconds * 1000,
                 maskSeconds / seconds * 1000, masked, glides))
    let sorted = glideSeconds.sorted()
    print(String(format: "replayed %.0f s of wall time at %.0f× (%.0f min of history per %.0f s loop), %d loop restart(s)",
                 seconds, lapse.speed, min(record, lapse.window) / 60, min(record, lapse.window) / lapse.speed, loops))
    print(String(format: "trains on screen: mean %.0f, max %d;  glides %d (median %.1f s on screen), stops %d, fades out %d",
                 Double(shownCounts.reduce(0, +)) / Double(max(shownCounts.count, 1)), shownCounts.max() ?? 0, glides,
                 sorted.isEmpty ? 0 : sorted[sorted.count / 2], places, removes))
    print(String(format: "jumps (a dot told to start somewhere other than where it is): %d, worst %.1f map units", jumps, worstJump))
    let sizes = jumpExamples.map(\.distance)
    print("jump sizes: under 10 units \(sizes.filter { $0 < 10 }.count), 10–50 \(sizes.filter { $0 >= 10 && $0 < 50 }.count), 50+ \(sizes.filter { $0 >= 50 }.count)")
    for example in jumpExamples.sorted(by: { $0.distance > $1.distance }).prefix(4) { print("  " + example.text) }
    for example in jumpExamples.filter({ $0.distance < 10 }).prefix(2) { print("  " + example.text) }
    exit(0)
}

if arguments.contains("--timing-report") {
    // How close is the animation to the real trains? Runs the app's motion (MotionPlanner, fed every 30 s like the
    // app) for --seconds (default 180), and compares each dot's arrival at, and departure from, a station with
    // when the real train got there.
    //
    // "Actual" times come from the feeds themselves, downloaded every 15 s, as worked out by TripHistory (the same
    // record the time-lapse replays): the first "stopped at" report for arrivals, the last report for departures.
    let view = SubwayView(frame: .zero)
    guard let hooks = view.testHooks else { fail("network.json isn't bundled") }
    let network = hooks.network
    let seconds = Double(value(after: "--seconds") ?? "180") ?? 180
    let tail = 120.0  // keep watching the feeds afterwards, to see the last trains reach their stations
    let planner = MotionPlanner(locator: hooks.locator)
    planner.glideLog = []
    var cache = FeedCache(feeds: network.settings.feeds, keepFor: network.settings.staleAfterS)

    let history = TripHistory(platforms: network.platforms, keep: seconds + tail + 600)

    let start = Date().timeIntervalSince1970
    var downloads = 0, tick = start, trips: [Trip] = []
    while tick < start + seconds + tail {
        Thread.sleep(forTimeInterval: max(0, tick - Date().timeIntervalSince1970))
        if Int(tick - start) % 15 == 0 {
            var result: (feeds: [String: [Trip]], fetchedAt: Double)?
            let done = DispatchSemaphore(value: 0)
            Task.detached { result = await FeedClient.fetchEach(settings: network.settings); done.signal() }
            done.wait()
            history.observe(network.settings.feeds.flatMap { result!.feeds[$0] ?? [] }, at: result!.fetchedAt)
            if downloads % 2 == 0 {  // the app downloads every 30 s
                cache.receive(result!.feeds, at: result!.fetchedAt)
                trips = cache.trips
            }
            downloads += 1
        }
        if tick < start + seconds { _ = planner.update(trips: trips, now: tick) }
        tick += 1
    }

    // Match glides with actual times. Positive = the dot is late (after the real train).
    var arrivalError: [Double] = [], catchUpArrivalError: [Double] = [], departureError: [Double] = []
    var predictionError: [Double] = [], aimError: [Double] = []
    var matchedArrivals = Set<String>(), matchedDepartures = Set<String>()
    for glide in planner.glideLog ?? [] where glide.end <= start + seconds {
        if glide.from != glide.to, let real = history.visit(trip: glide.key, station: glide.from), matchedDepartures.insert("\(glide.key)|\(glide.from)").inserted {
            departureError.append(glide.start - real.depart)
        }
        guard let real = history.visit(trip: glide.key, station: glide.to), matchedArrivals.insert("\(glide.key)|\(glide.to)").inserted else { continue }
        if glide.catchUp {
            catchUpArrivalError.append(glide.end - real.arrive)
        } else {
            arrivalError.append(glide.end - real.arrive)
            predictionError.append(glide.predictedArrival - real.arrive)
            aimError.append(glide.end - glide.predictedArrival)
        }
    }
    func summary(_ name: String, _ v: [Double]) {
        guard !v.isEmpty else { print("\(name): no data"); return }
        let sorted = v.sorted(), n = Double(v.count)
        func q(_ f: Double) -> Double { sorted[min(v.count - 1, Int(f * n))] }
        let within = { (s: Double) in Double(v.filter { abs($0) <= s }.count) / n * 100 }
        print(String(format: "%@ (n=%d)\n    median %+.0f s, middle 80%% %+.0f to %+.0f s, worst %+.0f / %+.0f s;"
                     + "  within 15 s: %.0f%%, 30 s: %.0f%%, 60 s: %.0f%%",
                     name, v.count, q(0.5), q(0.1), q(0.9), sorted.first!, sorted.last!, within(15), within(30), within(60)))
    }
    let glides = planner.glideLog ?? []
    print(String(format: "%.0f s of motion, %d glides, %d feed downloads (every 15 s for the actual times; every 30 s for the app)",
                 seconds, glides.count, downloads))
    print("Actual arrivals: \(history.arrivalsFromStopped) from the first 'stopped at' report, \(history.arrivalsFromPrediction) from the last prediction before arriving")
    print("Positive = the dot is later than the real train; negative = earlier.\n")
    summary("Arrival at a station: dot vs real train", arrivalError)
    summary("Arrival after a catch-up glide: dot vs real train", catchUpArrivalError)
    summary("Departure from a station: dot vs real train", departureError)
    print("\nWhere the arrival difference comes from:")
    summary("  MTA prediction (when the glide started) vs actual", predictionError)
    summary("  Dot vs the prediction it aimed for", aimError)

    // The verdict (for tools/check.sh and the Subway Tests app).
    print("")
    let all = arrivalError + catchUpArrivalError, sorted = all.sorted()
    guard !all.isEmpty else { print("FAIL: no arrivals to compare (no internet, or the MTA's feeds are down)"); exit(1) }
    let median = sorted[all.count / 2], near = all.filter { abs($0) <= 30 }.count * 100 / all.count
    let good = abs(median) <= 30
    print(String(format: "%@: the typical dot arrives %.0f s %@ the real train (%d arrivals; the limit is 30 s)", good ? "PASS" : "WARN",
                 abs(median), median < 0 ? "before" : "after", all.count))
    print("\(near >= 50 ? "PASS" : "WARN"): \(near)% arrive within 30 s of the real train")
    exit(0)
}

if arguments.contains("--handoff-report") {
    // Starts the motion planner on the timetable's trains (as when starting without internet), then hands it live data,
    // and reports what each scheduled dot does over the next --seconds (default 90): continues as its live twin (keeps
    // moving, or catches up or waits), fades across to where the live train really is, or fades out (no live twin).
    // Time runs simulated, from a minute ago (the live predictions are about now).
    guard let network = try? SubwayNetwork.loadBundled(), let schedule = Schedule.loadBundled() else {
        fail("network.json or schedule.json isn't bundled: run the notebook's §8 export")
    }
    let locator = Locator(network: network), planner = MotionPlanner(locator: locator)
    var result: (trips: [Trip], fetchedAt: Double)?
    let done = DispatchSemaphore(value: 0)
    Task.detached { result = await FeedClient.fetchAll(settings: network.settings); done.signal() }
    done.wait()
    let live = result!.trips, switchAt = result!.fetchedAt
    let seconds = Double(value(after: "--seconds") ?? "90") ?? 90
    let feeds = Set(network.settings.feeds), park = network.settings.parkWindowS
    var scheduledKeys = Set<String>()
    for t in stride(from: switchAt - 60, to: switchAt, by: 1) {
        for command in planner.update(trips: schedule.trips(at: t, feeds: feeds, parkWindow: park), now: t) {
            if case .travel(let key, _, _) = command { scheduledKeys.insert(key) }
            if case .place(let key, _, _, _, _) = command { scheduledKeys.insert(key) }
        }
    }
    let before = planner.stats
    var removed = Set<String>(), added = Set<String>()
    for t in stride(from: switchAt, to: switchAt + seconds, by: 1) {
        for command in planner.update(trips: live, now: t) {
            switch command {
            case .remove(let key): removed.insert(key)
            case .place(let key, _, _, _, _), .travel(let key, _, _):
                if !scheduledKeys.contains(key) { added.insert(key) }
            }
        }
    }
    let liveKeys = Set(live.map { "\($0.feed)|\($0.identity)" })
    let twins = scheduledKeys.intersection(liveKeys)
    let faded = twins.intersection(removed)  // a twin removed and re-added: too far off, faded across
    print(String(format: "%d scheduled dots before the switch; %d live trips", scheduledKeys.count, liveKeys.count))
    print(String(format: "  %d have a live twin: %d continued as it (glide, catch-up or wait), %d faded across to it",
                 twins.count, twins.count - faded.count, faded.count))
    print(String(format: "  %d had no live twin and faded out; %d live trains appeared without a scheduled twin",
                 scheduledKeys.subtracting(liveKeys).count, added.count))
    print(String(format: "  planner after the switch: %d catch-ups, %d fades across", planner.stats.catchUps - before.catchUps,
                 planner.stats.teleports - before.teleports))
    for (reason, n) in planner.stats.teleportReasons.sorted(by: { $0.value > $1.value }) { print("    \(n)  \(reason)") }
    exit(0)
}

if arguments.contains("--plan-report") {
    // Runs MotionPlanner on live data for --seconds (default 90), once a second, across real feed refreshes
    // (every 30 s, like the app), and reports how trains move: glide speeds, how many move at once, and how
    // often the planner had to catch up or (worst case) fade a train to a new place.
    // With --simulate-outage FEED[,FEED…] (or "all"), those feeds count as failed in every download after the
    // first, to check that FeedCache keeps their trains on screen.
    let view = SubwayView(frame: .zero)
    guard let hooks = view.testHooks else { fail("network.json isn't bundled") }
    let outage = Set((value(after: "--simulate-outage") ?? "").split(separator: ",").map(String.init))
    var cache = FeedCache(feeds: hooks.network.settings.feeds, keepFor: hooks.network.settings.staleAfterS)
    var downloads = 0
    func download() -> [Trip] {
        var result: (feeds: [String: [Trip]], fetchedAt: Double)?
        let done = DispatchSemaphore(value: 0)
        Task.detached { result = await FeedClient.fetchEach(settings: hooks.network.settings); done.signal() }
        done.wait()
        var fresh = result!.feeds
        if downloads > 0 { fresh = fresh.filter { !outage.contains($0.key) && !outage.contains("all") } }
        downloads += 1
        cache.receive(fresh, at: result!.fetchedAt)
        return cache.trips
    }
    let planner = MotionPlanner(locator: hooks.locator)
    let seconds = Double(value(after: "--seconds") ?? "90") ?? 90
    let start = Date().timeIntervalSince1970
    var trips = download(), lastDownload = start
    var speeds: [Double] = [], durations: [Double] = [], movingCounts: [Int] = []
    var removed = 0
    var tick = start
    while tick < start + seconds {
        Thread.sleep(forTimeInterval: max(0, tick - Date().timeIntervalSince1970))
        if tick - lastDownload >= 30 { trips = download(); lastDownload = tick }
        for command in planner.update(trips: trips, now: tick) {
            if case .travel(_, let path, let duration) = command {
                durations.append(duration)
                speeds.append(Double(Polyline(path).length) / duration)
            }
            if case .remove = command { removed += 1 }
        }
        movingCounts.append(planner.counts.moving)
        tick += 1
    }
    func pct(_ v: [Double], _ q: Double) -> Double { v.isEmpty ? 0 : v.sorted()[min(v.count - 1, Int(q * Double(v.count)))] }
    let s = planner.stats
    print(String(format: "%.0f s, %d feed downloads: %d glides started", seconds, Int(seconds / 30) + 1, s.travels))
    print(String(format: "glide speed (map units/s): median %.2f, 10%% %.2f, 90%% %.2f, max %.2f   (real trains ≈ 0.38)",
                 pct(speeds, 0.5), pct(speeds, 0.1), pct(speeds, 0.9), speeds.max() ?? 0))
    print(String(format: "glide duration (s): median %.1f, 10%% %.1f, 90%% %.1f", pct(durations, 0.5), pct(durations, 0.1), pct(durations, 0.9)))
    print(String(format: "trains gliding at once: mean %.0f, min %d, max %d", Double(movingCounts.reduce(0, +)) / Double(max(movingCounts.count, 1)),
                 movingCounts.min() ?? 0, movingCounts.max() ?? 0))
    print("catch-ups: \(s.catchUps), waits because ahead: \(s.waitsAhead), fades to a new place (jumps): \(s.teleports)")
    print("jump reasons: \(s.teleportReasons)")
    print("dots removed (trip ended, left the feed, or a jump): \(removed)")
    if !outage.isEmpty { print("simulated outage of \(outage.sorted()) after the first download; failed in last round: \(cache.failed)") }
    exit(0)
}

let wantsSnapshot = value(after: "--snapshot"), wantsDump = value(after: "--dump-placements")
if wantsSnapshot != nil || wantsDump != nil {
    let size = CGSize(width: value(after: "--width").flatMap(Double.init) ?? 1512,
                      height: value(after: "--height").flatMap(Double.init) ?? 982)
    // --home ID[,ID…]: snapshot with these home stations, without changing the saved choice.
    // --layout split|closeUp: snapshot in that layout (also without changing the saved choice).
    let settings = SubwaySettings(
        homeStations: value(after: "--home")?.split(separator: ",").map(String.init) ?? SubwaySettings().homeStations,
        layout: value(after: "--layout").flatMap(SubwaySettings.Layout.init) ?? .split)
    settings.magnification = value(after: "--magnification").flatMap(Double.init)  // --magnification 3 (omit = Fit stations)
    if let look = value(after: "--appearance").flatMap(SubwaySettings.Appearance.init) { settings.appearance = look }
    if let board = value(after: "--board").flatMap(SubwaySettings.BoardStyle.init) { settings.boardStyle = board }
    if arguments.contains("--no-alerts") { settings.showsAlerts = false }
    let view = SubwayView(frame: CGRect(origin: .zero, size: size), settings: settings)
    guard let hooks = view.testHooks else { fail("network.json isn't bundled: run the notebook's §8 export and rebuild") }
    if let feeds = value(after: "--simulate-outage") {
        view.simulatedOutage = Set(feeds.split(separator: ",").map(String.init))  // snapshot as if those just failed
        if let age = value(after: "--outage-age").flatMap(Double.init) { view.simulatedOutageAge = age }
    }
    view.simulatedOfflineStart = arguments.contains("--offline")
    if let name = value(after: "--weather") {
        guard let sample = Weather.samples.first(where: { $0.name == name })
        else { fail("unknown weather \(name); choose from \(Weather.samples.map(\.name).joined(separator: ", "))") }
        view.weatherOverride = sample.weather
    }
    if arguments.contains("--live") {  // the board's service alerts too, as the app's download loop would fetch them
        var alerts: [ServiceAlert]?
        let fetched = DispatchSemaphore(value: 0)
        Task.detached { alerts = await FeedClient.fetchAlerts(); fetched.signal() }
        fetched.wait()
        view.alertsOverride = alerts ?? []
    }
    if let step = value(after: "--drift").flatMap(Int.init) {  // burn-in protection at drift position 0–7
        view.driftsAgainstBurnIn = true
        view.setDriftPosition(step)
    }

    let data = commandLineTrips(network: hooks.network)  // nil = no trains (map only)
    var placements: [(trip: Trip, placement: Placement)] = []
    let start = CFAbsoluteTimeGetCurrent()
    if let (trips, now) = data {
        placements = trips.map { ($0, hooks.locator.locate($0, now: now)) }
    }
    let placeSeconds = CFAbsoluteTimeGetCurrent() - start

    if let path = wantsDump {
        let rows: [[String: Any]] = placements.map { trip, p in
            ["feed": trip.feed, "trip_id": trip.tripID, "how": p.how,
             "x": p.point.map { Double($0.x) } ?? NSNull(), "y": p.point.map { Double($0.y) } ?? NSNull()]
        }
        let data = try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
        try data.write(to: URL(fileURLWithPath: path))
        print("wrote \(placements.count) placements to \(path)")
    }
    if let path = wantsSnapshot {
        let snapStart = CFAbsoluteTimeGetCurrent()
        guard let png = view.snapshotPNG(size: size, scale: 2, trips: data?.trips ?? [],
                                         now: data?.now ?? Date().timeIntervalSince1970)
        else { fail("snapshot failed: is map_black.pdf in the app bundle?") }
        try png.write(to: URL(fileURLWithPath: path))
        print(String(format: "wrote %@ (%.0f×%.0f px, %d trains) in %.0f ms", path, size.width * 2, size.height * 2,
                     placements.filter { $0.placement.point != nil }.count, (CFAbsoluteTimeGetCurrent() - snapStart) * 1000))
        if arguments.contains("--offline") {  // the verdict (for tools/check.sh and the Subway Tests app): trains run at every hour
            let trains = placements.filter { $0.placement.point != nil }.count
            print(trains > 0 ? "PASS: \(trains) trains run from the timetable" : "FAIL: no trains from the timetable")
            if trains == 0 { exit(1) }
        }
    }
    if !placements.isEmpty {
        print(String(format: "placed %d trips in %.1f ms", placements.count, placeSeconds * 1000))
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = PreviewAppDelegate(startFullScreen: arguments.contains("--fullscreen"))
app.delegate = delegate
app.setActivationPolicy(.regular)  // a normal app: Dock icon, menu bar, can be frontmost
app.run()
