import Foundation
import SwiftProtobuf

/// Downloads and decodes the MTA's GTFS-Realtime feeds: the Swift twin of the notebook's fetch_all() (§5).
enum FeedClient {
    /// GTFS-Realtime vehicle status codes, with the names the notebook uses.
    private static func statusName(_ status: TransitRealtime_VehiclePosition.VehicleStopStatus) -> String {
        switch status {
        case .incomingAt: return "INCOMING_AT"
        case .stoppedAt: return "STOPPED_AT"
        case .inTransitTo: return "IN_TRANSIT_TO"
        }
    }

    /// Turns one decoded feed into trips, exactly like the loop in fetch_all():
    /// every trip_update becomes a Trip; its vehicle record (if any) supplies status and stop.
    static func trips(from message: TransitRealtime_FeedMessage, feed: String) -> [Trip] {
        var updates: [(id: String, update: TransitRealtime_TripUpdate)] = []
        var updateIndex: [String: Int] = [:]  // later duplicates replace earlier ones, keeping first position
        var vehicles: [String: TransitRealtime_VehiclePosition] = [:]
        for entity in message.entity {
            if entity.hasTripUpdate {
                let id = entity.tripUpdate.trip.tripID
                if let k = updateIndex[id] {
                    updates[k].update = entity.tripUpdate
                } else {
                    updateIndex[id] = updates.count
                    updates.append((id, entity.tripUpdate))
                }
            }
            if entity.hasVehicle {
                vehicles[entity.vehicle.trip.tripID] = entity.vehicle
            }
        }
        // When the feed made this report (a few seconds before the download).
        let reported = message.header.timestamp > 0 ? Double(message.header.timestamp) : nil
        return updates.map { id, update in
            let vehicle = vehicles[id]
            let upcoming = update.stopTimeUpdate.map { stu in
                // `time`: the arrival time, or the departure time at a trip's first stop (which has no arrival),
                // exactly as the notebook. `departure` is kept separately for smooth motion.
                StopTime(stop: stu.stopID, time: Double(stu.hasArrival ? stu.arrival.time : stu.departure.time),
                         departure: stu.hasDeparture ? Double(stu.departure.time) : nil)
            }
            return Trip(feed: feed, tripID: id, routeID: update.trip.routeID,
                        status: vehicle.map { statusName($0.currentStatus) },
                        vehicleStop: vehicle?.stopID, upcoming: upcoming, reported: reported)
        }
    }

    /// How every download identifies itself.
    static let userAgent = "SubwayScreensaver/1.0 (+https://github.com/milopowell/mta-subway-screensaver)"

    /// The connection used for feed downloads: no caching (every download must be fresh, and a screensaver
    /// shouldn't fill a cache) and a 15 s timeout, so one slow feed can't hold up a round for long.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        // Every request names the app, so the MTA can tell where the traffic comes from (and reach the project).
        config.httpAdditionalHeaders = ["User-Agent": FeedClient.userAgent]
        return URLSession(configuration: config)
    }()

    /// Downloads all feeds at the same time. Returns the trips of each feed that succeeded, keyed by feed,
    /// plus the time just before downloading (used as "now" for placement, like `fetched_at` in the notebook).
    ///
    /// A feed counts as failed (and is left out) on a network error, an HTTP error, unreadable data, or when
    /// it contains no trips at all. The MTA occasionally serves an empty feed for a moment; treating it as a
    /// failure lets `FeedCache` keep that line's trains on screen.
    static func fetchEach(settings: SubwayNetwork.Settings) async -> (feeds: [String: [Trip]], fetchedAt: Double) {
        let fetchedAt = Date().timeIntervalSince1970
        let feeds = await withTaskGroup(of: (String, [Trip]?).self) { group in
            for feed in settings.feeds {
                group.addTask {
                    let url = URL(string: settings.feedURL.replacingOccurrences(of: "{}", with: feed))!
                    do {
                        let (data, response) = try await session.data(from: url)
                        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                        guard status == 200 else { throw URLError(.badServerResponse) }
                        let found = trips(from: try TransitRealtime_FeedMessage(serializedBytes: data), feed: feed)
                        guard !found.isEmpty else { throw URLError(.zeroByteResource) }
                        return (feed, found)
                    } catch {
                        NSLog("FeedClient: %@ failed: %@", feed, error.localizedDescription)
                        return (feed, nil)
                    }
                }
            }
            var collected: [String: [Trip]] = [:]
            for await (feed, trips) in group { collected[feed] = trips }
            return collected
        }
        return (feeds, fetchedAt)
    }

    /// The MTA's subway service alerts (GTFS-Realtime alerts: delays, suspensions, reroutes, skipped stops).
    static let alertsURL = URL(string: "https://api-endpoint.mta.info/Dataservice/mtagtfsfeeds/camsys%2Fsubway-alerts")!

    /// Downloads the service alerts; nil if the download fails. (About 400 KB, mostly planned work for later dates, so
    /// FeedHub fetches it only every few minutes.)
    static func fetchAlerts() async -> [ServiceAlert]? {
        do {
            let (data, response) = try await session.data(from: alertsURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            return ServiceAlert.alerts(from: try TransitRealtime_FeedMessage(serializedBytes: data))
        } catch {
            NSLog("FeedClient: alerts failed: %@", error.localizedDescription)
            return nil
        }
    }

    /// What's falling in New York now; nil if no station has a usable report. (About 5 KB. Weather
    /// changes slowly, so FeedHub fetches it only every few minutes.)
    static func fetchWeather() async -> Weather? {
        for station in Weather.stations {
            var request = URLRequest(url: Weather.url(station: station))
            request.setValue("SubwayScreensaver/1.0", forHTTPHeaderField: "User-Agent")  // the service asks for a name
            do {
                let (data, response) = try await session.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                if let weather = Weather.read(data, now: Date().timeIntervalSince1970) { return weather }
                NSLog("FeedClient: no usable weather report from %@", station)
            } catch {
                NSLog("FeedClient: weather from %@ failed: %@", station, error.localizedDescription)
            }
        }
        return nil
    }

    /// Downloads all feeds and returns every trip in the notebook's feed order. Failed feeds contribute nothing.
    static func fetchAll(settings: SubwayNetwork.Settings) async -> (trips: [Trip], fetchedAt: Double) {
        let (feeds, fetchedAt) = await fetchEach(settings: settings)
        return (settings.feeds.flatMap { feeds[$0] ?? [] }, fetchedAt)
    }

    /// Reads feeds saved as <dir>/<feed>.pb (for testing against the notebook on identical data).
    /// For recording (the preview app's --record-feeds): downloads every feed at once, as `fetchEach` does, and returns
    /// the raw data of each one that succeeded (same rules: HTTP 200, readable, with trips), keyed by feed.
    static func fetchRaw(settings: SubwayNetwork.Settings) async -> [String: Data] {
        await withTaskGroup(of: (String, Data?).self) { group in
            for feed in settings.feeds {
                group.addTask {
                    let url = URL(string: settings.feedURL.replacingOccurrences(of: "{}", with: feed))!
                    // Download, then check it reads and has trips (a failed feed is left out, as in the app).
                    guard let (data, response) = try? await session.data(from: url),
                          (response as? HTTPURLResponse)?.statusCode == 200,
                          let message = try? TransitRealtime_FeedMessage(serializedBytes: data),
                          !trips(from: message, feed: feed).isEmpty else { return (feed, nil) }
                    return (feed, data)
                }
            }
            var collected: [String: Data] = [:]
            for await (feed, data) in group { collected[feed] = data }
            return collected
        }
    }

    /// The trips of the feeds saved in `dir` (one `<feed>.pb` each); a feed with no file is left out (it failed when
    /// recorded). For replaying recordings.
    static func loadEach(fromDirectory dir: URL, settings: SubwayNetwork.Settings) -> [String: [Trip]] {
        var out: [String: [Trip]] = [:]
        for feed in settings.feeds {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("\(feed).pb")),
                  let message = try? TransitRealtime_FeedMessage(serializedBytes: data) else { continue }
            out[feed] = trips(from: message, feed: feed)
        }
        return out
    }

    static func load(fromDirectory dir: URL, settings: SubwayNetwork.Settings) throws -> [Trip] {
        try settings.feeds.flatMap { feed in
            let data = try Data(contentsOf: dir.appendingPathComponent("\(feed).pb"))
            return trips(from: try TransitRealtime_FeedMessage(serializedBytes: data), feed: feed)
        }
    }
}

/// Keeps the last good download of each feed, so a feed that fails for a moment (a timeout, a brief network
/// drop, an empty response) doesn't make its trains vanish and fade back in somewhere else 30 s later.
/// Trains from a held feed keep following their predicted timetable. A held feed is dropped once it is
/// `keepFor` seconds old (the stale limit), because by then its predictions are out of date anyway.
struct FeedCache {
    /// Every feed, in the notebook's order.
    let feeds: [String]
    let keepFor: Double
    private var latest: [String: (trips: [Trip], at: Double)] = [:]
    /// Feeds that failed in the latest round.
    private(set) var failed: [String] = []
    /// When the latest round started.
    private(set) var lastRound: Double?
    /// When any feed last downloaded successfully.
    private(set) var lastSuccess: Double?

    init(feeds: [String], keepFor: Double) {
        self.feeds = feeds
        self.keepFor = keepFor
    }

    /// Takes in one download round. `fresh` holds only the feeds that succeeded; the others keep their
    /// previous download until it is too old.
    mutating func receive(_ fresh: [String: [Trip]], at: Double) {
        for (feed, trips) in fresh { latest[feed] = (trips, at) }
        latest = latest.filter { at - $0.value.at <= keepFor }
        failed = feeds.filter { fresh[$0] == nil }
        lastRound = at
        if !fresh.isEmpty { lastSuccess = at }
    }

    /// Every trip currently held, in feed order.
    var trips: [Trip] { feeds.flatMap { latest[$0]?.trips ?? [] } }

    /// True when every feed failed in the latest round: no connection, or the MTA's servers are down.
    var isOffline: Bool { lastRound != nil && failed.count == feeds.count }

    /// Feeds with no data at all: failed, and nothing held from earlier (or held too long). Their lines run from the
    /// timetable (Schedule). Empty until the first round has been tried.
    var withoutData: Set<String> {
        lastRound == nil ? [] : Set(feeds.filter { latest[$0] == nil })
    }
}

/// One download loop shared by every SubwayView in the process. The screensaver gets a view per display (plus a small
/// one for the thumbnail in System Settings); they all share these downloads instead of each fetching the feeds.
/// The loop runs while at least one view is subscribed.
@MainActor
final class FeedHub {
    static let shared = FeedHub()
    typealias Handler = @MainActor (_ fresh: [String: [Trip]], _ fetchedAt: Double) -> Void

    /// Seconds between downloads (the MTA updates the feeds about every 30 s).
    var pollInterval: TimeInterval = 30
    /// Seconds before trying again after a download in which any feed failed. Repeated failures wait longer each time
    /// (twice as long, up to `pollInterval` when some feeds still work, or `maxRetryInterval` when none do), so a Mac
    /// without internet, or many Macs during an MTA outage, don't keep asking every few seconds. Lines without data
    /// run from the timetable meanwhile.
    var retryInterval: TimeInterval = 10
    var maxRetryInterval: TimeInterval = 120
    /// Rounds in a row in which some feed failed.
    private var failedRounds = 0
    /// The latest service alerts (see `alertsEvery`), for the next-train board.
    private(set) var alerts: [ServiceAlert] = []
    /// Seconds between alert downloads (alerts change slowly, and the feed is large), and how long the last good one is
    /// kept when downloads fail.
    var alertsEvery: TimeInterval = 300
    var alertsRetry: TimeInterval = 60
    var alertsKeepFor: TimeInterval = 1800
    /// False when the board doesn't show alerts (SubwaySettings.showsAlerts): the alerts feed isn't downloaded.
    var fetchesAlerts = true
    private var alertsFetchedAt = -Double.infinity, alertsTriedAt = -Double.infinity
    /// What's falling in New York (see `weatherEvery`), drawn over the map.
    private(set) var weather = Weather.dry
    /// Seconds between weather downloads, and how long the last good one is kept when downloads fail.
    var weatherEvery: TimeInterval = 600
    var weatherRetry: TimeInterval = 120
    var weatherKeepFor: TimeInterval = 3600
    /// False when the map doesn't show the weather (SubwaySettings.showsWeather): it isn't downloaded.
    var fetchesWeather = true
    private var weatherFetchedAt = -Double.infinity, weatherTriedAt = -Double.infinity
    private var weatherTask: Task<Void, Never>?

    private var handlers: [UUID: Handler] = [:]
    private var task: Task<Void, Never>?
    /// The latest download, handed straight to views that subscribe while the loop is running.
    private var latest: (fresh: [String: [Trip]], at: Double)?

    /// Starts receiving downloads (the first right away, or the latest one if the loop is already running).
    func subscribe(settings: SubwayNetwork.Settings, handler: @escaping Handler) -> UUID {
        let id = UUID()
        handlers[id] = handler
        if let latest { handler(latest.fresh, latest.at) }
        if task == nil { run(settings) }
        return id
    }

    /// Stops receiving downloads; the loop stops when nobody is subscribed.
    func unsubscribe(_ id: UUID) {
        handlers[id] = nil
        if handlers.isEmpty {
            task?.cancel()
            task = nil
            latest = nil  // stale by the time anyone subscribes again
            alertsTriedAt = -.infinity  // fetch alerts again on the next start (kept meanwhile, until too old)
            weatherTask?.cancel()
            weatherTask = nil
            weatherTriedAt = -.infinity  // the same for the weather
        }
    }

    /// Seconds until the next download (see `retryInterval`).
    func wait(succeeded: Int, of total: Int) -> TimeInterval {
        guard succeeded < total else {
            failedRounds = 0
            return pollInterval
        }
        failedRounds += 1
        let backoff = retryInterval * pow(2, Double(min(failedRounds - 1, 10)))
        return min(backoff, succeeded == 0 ? maxRetryInterval : pollInterval)
    }

    /// Downloads the weather when it's due: every `weatherEvery` seconds, or sooner after a failed try. On its own, so a
    /// slow weather service never holds up the trains.
    private func updateWeather(at: Double) {
        if at - weatherFetchedAt > weatherKeepFor { weather = .dry }  // too old to trust
        let failed = weatherTriedAt > weatherFetchedAt
        guard fetchesWeather, weatherTask == nil, at - weatherTriedAt >= (failed ? weatherRetry : weatherEvery) else { return }
        weatherTriedAt = at
        weatherTask = Task { [weak self] in
            let fetched = await FeedClient.fetchWeather()
            guard let self, !Task.isCancelled else { return }
            self.weatherTask = nil
            if let fetched {
                self.weather = fetched
                self.weatherFetchedAt = at
            }
        }
    }

    private func run(_ settings: SubwayNetwork.Settings) {
        task = Task { [weak self] in
            while !Task.isCancelled {
                let (fresh, at) = await FeedClient.fetchEach(settings: settings)
                guard let self, !Task.isCancelled else { return }
                self.latest = (fresh, at)
                for handler in self.handlers.values { handler(fresh, at) }  // trains first: alerts can wait
                self.updateWeather(at: at)
                // Alerts every `alertsEvery` seconds; after a failed try, again a minute later.
                let alertsFailed = self.alertsTriedAt > self.alertsFetchedAt
                if self.fetchesAlerts, at - self.alertsTriedAt >= (alertsFailed ? self.alertsRetry : self.alertsEvery) {
                    self.alertsTriedAt = at
                    if let alerts = await FeedClient.fetchAlerts(), !Task.isCancelled {
                        self.alerts = alerts
                        self.alertsFetchedAt = at
                    }
                }
                if at - self.alertsFetchedAt > self.alertsKeepFor { self.alerts = [] }  // too old to trust
                let wait = self.wait(succeeded: fresh.count, of: settings.feeds.count)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }
}
