import Foundation

/// The project's folder: where the tests, the code and their results are.
struct Project {
    let folder: URL

    /// Each run's reports, counts and pictures (written by tools/check.sh; never in the repository).
    var results: URL { folder.appendingPathComponent("data/check/latest") }
    /// The saved counts new ones are compared with.
    var reference: URL { folder.appendingPathComponent("data/check/reference") }
    /// How each test last went, so the window can show it when the app is opened again.
    var saved: URL { folder.appendingPathComponent("data/check/tests.json") }

    init?(_ folder: URL) {
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("tools/check.sh").path) else { return nil }
        self.folder = folder
    }

    /// Finds it: the folder chosen in the app, the one it was installed from (tools/install_apps.sh writes that into the
    /// app), any folder this copy is inside (the build folder is in the project), or ~/mta-screensaver.
    static func find() -> Project? {
        var places = [UserDefaults.standard.string(forKey: "project"), Bundle.main.object(forInfoDictionaryKey: "SubwayProject") as? String]
            .compactMap { $0.map { URL(fileURLWithPath: $0) } }
        var above = Bundle.main.bundleURL
        while above.path != "/" {
            above.deleteLastPathComponent()
            places.append(above)
        }
        places.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("mta-screensaver"))
        return places.lazy.compactMap(Project.init).first
    }

    /// What a test printed; nil if it hasn't been run (or a full check from Terminal has cleared the folder since).
    func report(_ id: String) -> String? {
        try? String(contentsOf: results.appendingPathComponent("\(id).txt"), encoding: .utf8)
    }

    /// The counts a compared check wrote, beside the saved ones.
    func counts(_ id: String) -> [Outcome.Count]? {
        func read(_ folder: URL) -> [String: Int]? {
            (try? Data(contentsOf: folder.appendingPathComponent("\(id).json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Int] }
        }
        guard let now = read(results) else { return nil }
        let before = read(reference)
        return now.sorted { $0.key < $1.key }.map { .init(kind: $0.key, now: $0.value, before: before?[$0.key]) }
    }

    /// The "Map and timetable" test: are the notebook's files here, and for how long is the timetable good?
    func checkData() -> Outcome {
        var findings: [Outcome.Finding] = []
        let files = ["export/map_black.pdf": "the dark map", "export/map_light.pdf": "the light map", "export/network.json": "the stations and lines",
                     "export/schedule.json": "the timetable", "data/subway_diagram.pdf": "the MTA's own map, to compare with"]
        let missing = files.filter { !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.key).path) }
        for (file, what) in missing.sorted(by: { $0.key < $1.key }) {
            findings.append(.init(verdict: .failed, text: "missing: \(what) (\(file)); zsh tools/setup.sh makes the project's files again"))
        }
        if missing.isEmpty { findings.append(.init(verdict: .passed, text: "the maps, the stations and the timetable are all here")) }

        // The timetable's last day: the latest end of its services ("20270515").
        struct Schedule: Decodable {
            struct Service: Decodable { let end: String }
            let services: [String: Service]
        }
        let reader = DateFormatter()
        reader.locale = Locale(identifier: "en_US_POSIX")
        reader.timeZone = TimeZone(identifier: "America/New_York")
        reader.dateFormat = "yyyyMMdd"
        if let data = try? Data(contentsOf: folder.appendingPathComponent("export/schedule.json")),
           let schedule = try? JSONDecoder().decode(Schedule.self, from: data),
           let end = schedule.services.values.map(\.end).max().flatMap(reader.date(from:)) {
            let days = Int(end.timeIntervalSinceNow / 86400)
            reader.dateFormat = "MMMM d, yyyy"
            let last = reader.string(from: end)
            findings.append(days < 0 ? .init(verdict: .failed, text: "the timetable ended on \(last); zsh tools/setup.sh gets the new one")
                            : .init(verdict: days < 14 ? .look : .passed, text: "the timetable is good until \(last)"))
        }
        return Outcome(findings: findings)
    }
}

extension Outcome {
    /// The outcome of a test that reports findings: as good as its worst one.
    init(findings: [Finding]) {
        let failed = findings.filter { $0.verdict == .failed }, look = findings.filter { $0.verdict == .look }
        let skipped = findings.filter { $0.verdict == .skipped }
        verdict = !failed.isEmpty ? .failed : !look.isEmpty ? .look : !skipped.isEmpty ? .skipped : .passed
        // The first bad one says it best; with none, the first good one.
        let main = (failed + look + skipped + findings).first?.text ?? "finished"
        headline = main.prefix(1).uppercased() + main.dropFirst()
        self.findings = findings
    }

    /// The outcome of a check compared with the saved results: it fails if any count of problems went up.
    init(counts: [Count]) {
        self.counts = counts
        let problems = counts.filter { !$0.isAmount && $0.now > 0 }, worse = counts.filter(\.isWorse)
        let list = { (some: [Count]) in some.map { "\($0.kind): \($0.now)" }.joined(separator: ", ") }
        if !worse.isEmpty {
            verdict = .failed
            headline = "Worse than before (" + worse.map { "\($0.kind): \($0.before ?? 0) → \($0.now)" }.joined(separator: ", ") + ")"
        } else if problems.isEmpty {
            verdict = .passed
            // How much was checked, in the most telling unit.
            let amount = ["runs", "stops", "glides", "line pixels"].lazy.compactMap { kind in counts.first { $0.kind == kind } }.first
            headline = "No problems" + (amount.map { " in \($0.now.formatted()) \($0.kind)" } ?? "")
        } else if problems.contains(where: { $0.before == nil }) {
            verdict = .look
            let found = list(problems)
            headline = found.prefix(1).uppercased() + found.dropFirst() + " (with no earlier results to compare with)"
        } else {
            verdict = .passed
            headline = "No worse than before (\(list(problems)))"
        }
    }
}
