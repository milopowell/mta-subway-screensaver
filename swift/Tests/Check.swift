import Foundation

/// One test the app can run. How each one runs is defined in tools/check.sh (`--only <id>`); this describes it in plain words.
struct Check: Identifiable, Hashable {
    /// Its name for tools/check.sh. ("data" is the only one the app does itself: Project.checkData.)
    let id: String
    let title: String
    /// What it checks, for its page in the window.
    let about: String
    let section: Section
    /// Compared with the saved results of an earlier run (data/check/reference), count by count.
    var isCompared = false
    /// Measures something as it happens (live trains, the processor), so it needs little else running and a Mac that stays
    /// awake: these go first, together.
    var isQuiet = false
    /// Pictures it leaves in the results folder: (caption, file name).
    var pictures: [Picture] = []

    struct Picture: Hashable {
        let caption: String, file: String
    }

    enum Section: String, CaseIterable {
        case setup = "Setup"
        case saver = "The Screensaver"
        case map = "The Map"
        case lines = "Every Line"
        case recorded = "Recorded Trains"
        case live = "Live Trains"
        /// Run one at a time, by their own button: "Run All" leaves them out.
        case long = "Longer Tests"
    }

    // ---- The tests, in the order they're listed ----

    static let setup = [
        Check(id: "data", title: "Map and timetable",
              about: "Are the map, the station data and the timetable in the project's folder, and is the timetable still current? They come from the notebook.",
              section: .setup),
        Check(id: "build", title: "The apps build",
              about: "Builds the screensaver, Subway Preview and Subway Sandbox from the code as it is now. Every run starts with this, so the tests never check an old copy.",
              section: .setup),
    ]

    static let saver = [
        Check(id: "saver", title: "The real screensaver",
              about: "Loads the built screensaver the way macOS does and runs it on live trains for about 45 seconds. Does it start, does it stay light on the processor, does it stop completely when macOS says so, and does its Options sheet open? It isn't installed, and nothing covers the screen.",
              section: .saver, isQuiet: true,
              pictures: [Picture(caption: "What it showed (the next-train board's glass can't be pictured)", file: "saver_screen.png"), Picture(caption: "Its Options sheet", file: "saver_options.png")]),
        Check(id: "offline", title: "Without internet",
              about: "Starts the view as if there were no internet connection. Trains should still run, from the MTA's timetable.",
              section: .saver, pictures: [Picture(caption: "The view with no connection", file: "offline.png")]),
        Check(id: "sandbox", title: "Sandbox trains",
              about: "Sends pretend trains on a simulated clock: one 1 train that must keep to its timetable, then ten random ones, with one delayed and one jumping ahead.",
              section: .saver),
    ]

    static let live = [
        Check(id: "live", title: "A minute of live trains",
              about: "Follows every real train for a minute, using the MTA's live data. Does each dot follow the drawn track, without jumping or sliding sideways? The results differ from run to run, because the trains do.",
              section: .live, isQuiet: true),
        Check(id: "notebook", title: "App and notebook agree",
              about: "Downloads the live trains once and places them twice: with the notebook's Python, and with the app's Swift. Both must put every train in the same spot.",
              section: .live),
    ]

    static let long = [
        Check(id: "timing", title: "Timing against real trains",
              about: "Takes 5 minutes. Watches the live trains and compares when each dot reaches a station with when the real train did.",
              section: .long, isQuiet: true),
        Check(id: "memory", title: "Memory over half an hour",
              about: "Takes about 32 minutes. Keeps the screensaver running and measures its memory and processor use every minute, to catch anything that slowly grows.",
              section: .long, isQuiet: true,
              pictures: [Picture(caption: "What it showed at the end", file: "memory_screen.png")]),
    ]

    /// The checks compared with the reference, for the names `tools/check.sh --list` gives. A name that isn't one of the
    /// map or line checks is a recording of real trains (data/recordings).
    static func compared(name: String) -> Check {
        switch name {
        case "drawing-dark", "drawing-light":
            let dark = name == "drawing-dark"
            return Check(id: name, title: dark ? "Dark map against the MTA's" : "Light map against the MTA's",
                         about: "Compares our \(dark ? "dark" : "light") map with the MTA's own, pixel by pixel: every line in its place, whole and in its color, with no stray marks.",
                         section: .map, isCompared: true)
        case "line-runs":
            return Check(id: name, title: "A train along every line",
                         about: "Sends one train along each of the stop patterns the timetable has, from its first station to its last. Every move of its dot is checked: in order, on the track, on time, no jumps, no fading, and over or under other lines as the map draws them.",
                         section: .lines, isCompared: true)
        case "stations":
            return Check(id: name, title: "Trains at every station",
                         about: "Where does a train of each line stand at each of its stops? It should be on that line's circle, or on its track where the map has no circle for it.",
                         section: .lines, isCompared: true)
        case "map-dark", "map-light":
            let dark = name == "map-dark"
            return Check(id: name, title: dark ? "Crossings on the dark map" : "Crossings on the light map",
                         about: "Follows every stretch of track over the finished \(dark ? "dark" : "light") map. A dot must be hidden exactly where another line is drawn over its own, and nowhere else.",
                         section: .lines, isCompared: true)
        case "drawn":
            return Check(id: name, title: "Crossings as macOS draws them",
                         about: "Has macOS draw the real moving dots along every crossing, then reads the pictures back to see that each one passes over or under as it should.",
                         section: .lines, isCompared: true)
        default:
            let lapse = name.hasSuffix(".time-lapse"), recording = lapse ? String(name.dropLast(11)) : name
            return Check(id: name, title: recordingTitle(recording) + (lapse ? ", time-lapse" : ""),
                         about: lapse
                             ? "Plays the same recording through the time-lapse, at 20 times the speed, and checks every move."
                             : "Replays a recording of real MTA data through the app and checks every train's every move. The feed sometimes contradicts itself, so a few fades and backward moves are normal: what matters is that there are no more than before.",
                         section: .recorded, isCompared: true)
        }
    }

    /// "2026-12-22_rush" → "Dec 22, 2026, rush"; "2026-12-22_1830" → "Dec 22, 2026, 18:30".
    static func recordingTitle(_ name: String) -> String {
        let parts = name.split(separator: "_", maxSplits: 1).map(String.init)
        let reader = DateFormatter()
        reader.locale = Locale(identifier: "en_US_POSIX")
        reader.dateFormat = "yyyy-MM-dd"
        guard let day = parts.first.flatMap(reader.date(from:)) else { return name }
        reader.dateFormat = "MMM d, yyyy"
        guard parts.count == 2 else { return reader.string(from: day) }
        let isTime = parts[1].count == 4 && parts[1].allSatisfy(\.isNumber)
        return reader.string(from: day) + ", " + (isTime ? "\(parts[1].prefix(2)):\(parts[1].suffix(2))" : parts[1])
    }
}

/// How a test went.
struct Outcome: Codable {
    enum Verdict: String, Codable {
        case passed
        /// Nothing broke, but something is worth a look.
        case look
        case failed
        /// It couldn't be run.
        case skipped
    }

    /// One thing a test checked, from a line of its report starting with PASS, WARN, FAIL or SKIP.
    struct Finding: Codable, Hashable {
        let verdict: Verdict
        let text: String
    }

    /// One count from a compared check, beside what it was in the saved results.
    struct Count: Codable, Hashable {
        let kind: String
        let now: Int
        let before: Int?
        /// How much was checked (glides, stops…), rather than a number of problems. The same list as in tools/check.sh.
        var isAmount: Bool { ["glides", "runs", "stops", "line pixels"].contains(kind) }
        var isWorse: Bool { !isAmount && now > (before ?? now) }
    }

    var verdict: Verdict
    /// The result in a few words.
    var headline: String
    var findings: [Finding] = []
    var counts: [Count] = []
    var date = Date()
    var seconds = 0.0
    /// The version of the code that was tested, e.g. "commit 8a2c681, with uncommitted changes".
    var version: String?
}
