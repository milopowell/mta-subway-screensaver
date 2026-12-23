import AppKit
import SwiftUI

/// Runs the tests and keeps how they went. Each one is a program of its own, started through tools/check.sh, so a crash in
/// one is just that test failing, and what's tested is the same as from Terminal.
@MainActor final class TestRunner: ObservableObject {
    enum Activity: Equatable {
        case waiting
        case running(since: Date)
    }

    @Published private(set) var project: Project?
    /// Every test there is, in the window's order.
    @Published private(set) var checks: [Check] = []
    /// How each one last went, by its id.
    @Published private(set) var outcomes: [String: Outcome] = [:]
    /// The tests of the run under way that haven't finished, by id.
    @Published private(set) var activity: [String: Activity] = [:]
    /// How many tests the run under way has (0 when there's none).
    @Published private(set) var runSize = 0

    private var run: Task<Void, Never>?
    private var processes: [String: Process] = [:]
    /// The version of the code being tested, for the outcomes.
    private var version: String?

    var isRunning: Bool { run != nil }
    /// What "Run All" runs.
    var mainChecks: [Check] { checks.filter { $0.section != .long } }

    init() {
        open(Project.find())
    }

    // ---- The project ----

    private func open(_ project: Project?) {
        self.project = project
        outcomes = [:]
        guard let project else { return }
        if let data = try? Data(contentsOf: project.saved), let saved = try? JSONDecoder().decode([String: Outcome].self, from: data) {
            outcomes = saved
        }
        checks = Check.setup + Check.saver + Check.live + Check.long
        Task { await listChecks() }
    }

    /// Asks the user for the project's folder, when it isn't where the app looks.
    func chooseProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose the screensaver project's folder (the one with README.md in it)."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        guard let project = Project(folder) else {
            let alert = NSAlert()
            alert.messageText = "That isn't the screensaver project."
            alert.informativeText = "\(folder.lastPathComponent) has no tools/check.sh in it."
            alert.runModal()
            return
        }
        UserDefaults.standard.set(folder.path, forKey: "project")
        open(project)
    }

    /// Fills in the compared checks. There are two for each recording, and recordings come and go, so the script is asked.
    private func listChecks() async {
        guard let project else { return }
        let names = await output("/bin/zsh", ["tools/check.sh", "--list"], in: project).split(separator: "\n").map(String.init)
        let all = Check.setup + Check.saver + names.map(Check.compared(name:)) + Check.live + Check.long
        checks = Check.Section.allCases.flatMap { section in all.filter { $0.section == section } }
    }

    // ---- Running ----

    func runAll() {
        start { self.mainChecks }
    }

    func runOne(_ check: Check) {
        start { [check] }
    }

    /// Stops the run. The tests that hadn't finished keep the outcome they had before it.
    func stop() {
        run?.cancel()
        processes.values.forEach { $0.terminate() }
    }

    private func start(_ list: @escaping () -> [Check]) {
        guard run == nil, let project else { return }
        run = Task {
            // Awake, display included: with the display asleep the screensaver rightly stops itself, and there'd be nothing to measure.
            let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Testing the subway screensaver")
            await listChecks()
            await perform(list(), in: project)
            ProcessInfo.processInfo.endActivity(awake)
            activity = [:]
            runSize = 0
            run = nil
        }
    }

    private func perform(_ wanted: [Check], in project: Project) async {
        // Every run builds first, so it tests the code as it is now. (Quick when nothing has changed.)
        let build = Check.setup.last!
        let others = wanted.filter { $0.id != build.id && $0.id != "data" }
        let list = wanted.filter { $0.id == "data" } + (others.isEmpty && !wanted.contains(build) ? [] : [build]) + others
        runSize = list.count
        activity = Dictionary(uniqueKeysWithValues: list.map { ($0.id, .waiting) })
        version = await codeVersion(project)

        if list.contains(where: { $0.id == "data" }) { finish("data", project.checkData(), seconds: 0) }
        guard list.contains(build) else { return }
        await perform(build, in: project)
        guard !Task.isCancelled else { return }
        guard outcomes[build.id]?.verdict == .passed else {
            for check in others { finish(check.id, .init(verdict: .skipped, headline: "Not run, because the apps didn't build"), seconds: 0) }
            return
        }
        // The quiet ones first, on their own, so their measurements are fair; then the rest, a few at a time.
        await perform(others.filter(\.isQuiet), atOnce: 2, in: project)
        await perform(others.filter { !$0.isQuiet }, atOnce: max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 2)), in: project)
    }

    private func perform(_ list: [Check], atOnce limit: Int, in project: Project) async {
        await withTaskGroup(of: Void.self) { group in
            for (i, check) in list.enumerated() {
                if i >= limit { await group.next() }  // one done: room for another
                guard !Task.isCancelled else { break }
                group.addTask { await self.perform(check, in: project) }
            }
        }
    }

    private func perform(_ check: Check, in project: Project) async {
        guard !Task.isCancelled else { return }
        // Two clocks: one goes on while the Mac sleeps, the other stops with it.
        let began = ContinuousClock.now, beganAwake = SuspendingClock.now
        activity[check.id] = .running(since: Date())
        let end = await launch(check.id, check.id == "build" ? ["--build"] : ["--only", check.id], in: project)
        guard !Task.isCancelled else { return }
        var outcome = judge(check, end, in: project)
        let awake = SuspendingClock.now - beganAwake, asleep = (ContinuousClock.now - began) - awake
        // Closing the lid stops a test in the middle, while the real trains go on: what it then measures means nothing, and a
        // failure may only be the lost connection. (A test that only computes is as good as ever.)
        if asleep > .seconds(5), check.isQuiet || outcome.verdict != .passed {
            outcome = .init(verdict: .skipped, headline: "The Mac slept during this test, so it doesn't count: run it again")
        }
        finish(check.id, outcome, seconds: Double(awake.components.seconds))
    }

    private func finish(_ id: String, _ outcome: Outcome, seconds: Double) {
        var outcome = outcome
        outcome.seconds = seconds
        outcome.version = version
        outcomes[id] = outcome
        activity[id] = nil
        guard let project, let data = try? JSONEncoder().encode(outcomes) else { return }
        try? FileManager.default.createDirectory(at: project.saved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: project.saved, options: .atomic)
    }

    // ---- Judging ----

    /// How a test's program ended: its exit code, and whether it crashed.
    private struct Ending {
        let status: Int32, crashed: Bool
    }

    /// How a finished test went, from its exit code, its counts and its report.
    private func judge(_ check: Check, _ end: Ending, in project: Project) -> Outcome {
        let lines = (project.report(check.id) ?? "").split(separator: "\n").map(String.init)
        if check.id == "build" {
            if end.status == 0 { return .init(verdict: .passed, headline: "The screensaver and both apps build") }
            let errors = lines.filter { $0.contains("error:") }.prefix(10).map { Outcome.Finding(verdict: .failed, text: $0) }
            return .init(verdict: .failed, headline: "The code doesn't build", findings: Array(errors))
        }
        if check.isCompared {
            guard end.status == 0, let counts = project.counts(check.id) else { return broken(end, lines) }
            return .init(counts: counts)
        }
        let marks: [(String, Outcome.Verdict)] = [("PASS: ", .passed), ("WARN: ", .look), ("FAIL: ", .failed), ("SKIP: ", .skipped)]
        let findings = lines.compactMap { line in
            marks.first { line.hasPrefix($0.0) }.map { Outcome.Finding(verdict: $0.1, text: String(line.dropFirst($0.0.count))) }
        }
        // An error code with nothing marked FAIL: it broke before it got that far.
        if findings.isEmpty || (end.status != 0 && !findings.contains { $0.verdict == .failed }) { return broken(end, lines) }
        return .init(findings: findings)
    }

    /// The outcome of a test that never got to its result, with the last thing it printed.
    private func broken(_ end: Ending, _ lines: [String]) -> Outcome {
        .init(verdict: .failed, headline: end.crashed ? "It crashed" : end.status == 0 ? "It ended without a result" : "It stopped with an error (code \(end.status))",
              findings: lines.suffix(1).map { .init(verdict: .failed, text: $0) })
    }

    // ---- Programs ----

    /// Runs tools/check.sh with `arguments` and waits for it. It writes its own report, so there's nothing to collect here.
    private func launch(_ id: String, _ arguments: [String], in project: Project) async -> Ending {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["tools/check.sh"] + arguments
        process.currentDirectoryURL = project.folder
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        processes[id] = process
        defer { processes[id] = nil }
        return await withCheckedContinuation { done in
            process.terminationHandler = { done.resume(returning: Ending(status: $0.terminationStatus, crashed: $0.terminationReason == .uncaughtSignal)) }
            do { try process.run() } catch { done.resume(returning: Ending(status: -1, crashed: false)) }
        }
    }

    /// What a short command prints.
    private nonisolated func output(_ program: String, _ arguments: [String], in project: Project) async -> String {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                let process = Process(), pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: program)
                process.arguments = arguments
                process.currentDirectoryURL = project.folder
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return done.resume(returning: "") }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                done.resume(returning: String(decoding: data, as: UTF8.self))
            }
        }
    }

    /// "commit 8a2c681", and whether anything has changed since; nil for a copy downloaded without its Git history.
    private func codeVersion(_ project: Project) async -> String? {
        let commit = await output("/usr/bin/git", ["rev-parse", "--short", "HEAD"], in: project).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !commit.isEmpty else { return nil }
        let changes = await output("/usr/bin/git", ["status", "--porcelain"], in: project)
        return "commit \(commit)" + (changes.isEmpty ? "" : ", with uncommitted changes")
    }
}
