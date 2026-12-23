import SwiftUI

/// The window: every test on the left, and on the right the summary or the chosen test's page.
struct TestsView: View {
    @EnvironmentObject private var runner: TestRunner
    /// The chosen test's id; "summary" for the first row.
    @State var selection: String? = "summary"

    var body: some View {
        if runner.project == nil {
            ContentUnavailableView {
                Label("Where's the project?", systemImage: "folder.badge.questionmark")
            } description: {
                Text("The tests are in the screensaver project's folder, and it isn't where this app looks for it.")
            } actions: {
                Button("Choose Folder…") { runner.chooseProject() }
            }
        } else {
            NavigationSplitView {
                List(selection: $selection) {
                    Label("Summary", systemImage: "list.bullet.clipboard").tag("summary")
                    ForEach(Check.Section.allCases, id: \.self) { section in
                        let checks = runner.checks.filter { $0.section == section }
                        if !checks.isEmpty {
                            Section(section.rawValue) {
                                ForEach(checks) { CheckRow(check: $0).tag($0.id) }
                            }
                        }
                    }
                }
                .navigationSplitViewColumnWidth(min: 270, ideal: 310)
            } detail: {
                if let check = runner.checks.first(where: { $0.id == selection }) {
                    CheckPage(check: check).id(check.id)
                } else {
                    SummaryPage(selection: $selection)
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) { RunButton() }
            }
        }
    }
}

/// "Run All Tests", or "Stop" during a run.
struct RunButton: View {
    @EnvironmentObject private var runner: TestRunner

    var body: some View {
        if runner.isRunning {
            Button { runner.stop() } label: { Label("Stop", systemImage: "stop.fill").labelStyle(.titleAndIcon) }
        } else {
            Button { runner.runAll() } label: { Label("Run All Tests", systemImage: "play.fill").labelStyle(.titleAndIcon) }
        }
    }
}

/// A test's state as a symbol: waiting, running, or how it last went.
struct StatusSymbol: View {
    let activity: TestRunner.Activity?, verdict: Outcome.Verdict?

    var body: some View {
        switch activity {
        case .running: ProgressView().controlSize(.small)
        case .waiting: Image(systemName: "clock").foregroundStyle(.secondary)
        case nil:
            switch verdict {
            case .passed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Passed")
            case .look: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Worth a look")
            case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).accessibilityLabel("Failed")
            case .skipped: Image(systemName: "minus.circle").foregroundStyle(.secondary).accessibilityLabel("Not run")
            case nil: Image(systemName: "circle.dotted").foregroundStyle(.tertiary).accessibilityLabel("Not run yet")
            }
        }
    }
}

struct CheckRow: View {
    @EnvironmentObject private var runner: TestRunner
    let check: Check

    var body: some View {
        let outcome = runner.outcomes[check.id], activity = runner.activity[check.id]
        HStack(spacing: 8) {
            StatusSymbol(activity: activity, verdict: outcome?.verdict).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(check.title).lineLimit(1)
                Group {
                    switch activity {
                    case .running(let since): Text("Running, ") + Text(since, style: .timer)
                    case .waiting: Text("Waiting")
                    case nil: Text(outcome?.headline ?? "Not run yet")
                    }
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

/// How everything went, and what needs attention.
struct SummaryPage: View {
    @EnvironmentObject private var runner: TestRunner
    @Binding var selection: String?

    var body: some View {
        let ran = runner.checks.filter { runner.outcomes[$0.id] != nil }
        let count = { (verdict: Outcome.Verdict) in ran.filter { runner.outcomes[$0.id]?.verdict == verdict }.count }
        let attention = ran.filter { runner.outcomes[$0.id]?.verdict != .passed }
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .center, spacing: 16) {
                    symbol(failed: count(.failed), look: count(.look), ran: ran.count).font(.system(size: 46)).frame(width: 56)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title(failed: count(.failed), look: count(.look), passed: count(.passed), ran: ran.count)).font(.title.bold())
                        Text(subtitle(ran)).foregroundStyle(.secondary)
                    }
                }
                if runner.runSize > 0 {
                    ProgressView(value: Double(runner.runSize - runner.activity.count), total: Double(runner.runSize))
                }
                if !attention.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Needs attention").font(.headline)
                        ForEach(attention) { check in
                            Button { selection = check.id } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    StatusSymbol(activity: nil, verdict: runner.outcomes[check.id]?.verdict)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(check.title)
                                        Text(runner.outcomes[check.id]?.headline ?? "").font(.callout).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if let project = runner.project, let picture = Check.saver[0].pictures.first,
                   let date = runner.outcomes["saver"]?.date {
                    ResultPicture(caption: "The screensaver when it was last tested, without its next-train board", file: project.results.appendingPathComponent(picture.file), date: date)
                }
                Text("A run takes about 3 minutes and leaves out the longer tests, which have their own buttons. The checks of the map, the lines and the recorded trains are compared with saved results, and fail if there are more problems than before.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(28)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Subway Tests")
    }

    private func title(failed: Int, look: Int, passed: Int, ran: Int) -> String {
        if runner.runSize > 0 { return "Testing: \(runner.runSize - runner.activity.count) of \(runner.runSize) done" }
        if ran == 0 { return "Nothing tested yet" }
        if failed > 0 { return failed == 1 ? "1 test failed" : "\(failed) tests failed" }
        if look > 0 { return look == 1 ? "1 result is worth a look" : "\(look) results are worth a look" }
        return missing > 0 ? "\(passed) passed, \(missing) not run" : "All \(passed) tests passed"
    }

    /// How many of the tests "Run All" runs have no result: never run, or not able to.
    private var missing: Int {
        runner.mainChecks.filter { (runner.outcomes[$0.id]?.verdict ?? .skipped) == .skipped }.count
    }

    private func subtitle(_ ran: [Check]) -> String {
        guard let latest = ran.compactMap({ runner.outcomes[$0.id] }).max(by: { $0.date < $1.date }) else {
            return "Press Run All Tests to see how well the screensaver works."
        }
        // Tests can be run one at a time, so some results may be from before the latest change.
        let older = ran.contains { runner.outcomes[$0.id]?.version != latest.version }
        return "Last tested \(latest.date.formatted(date: .abbreviated, time: .shortened))" + (latest.version.map { ", \($0)" } ?? "")
            + (older ? ". Some results are from an earlier version of the code." : "")
    }

    @ViewBuilder private func symbol(failed: Int, look: Int, ran: Int) -> some View {
        if runner.runSize > 0 {
            Image(systemName: "tram.fill").foregroundStyle(.secondary)
        } else if ran == 0 {
            Image(systemName: "tram").foregroundStyle(.secondary)
        } else {
            StatusSymbol(activity: nil, verdict: failed > 0 ? .failed : look > 0 ? .look : missing > 0 ? .skipped : .passed)
        }
    }
}

/// One test: what it checks, how it went, its numbers, pictures and full report.
struct CheckPage: View {
    @EnvironmentObject private var runner: TestRunner
    let check: Check
    @State private var report: String?

    var body: some View {
        let outcome = runner.outcomes[check.id], activity = runner.activity[check.id]
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    StatusSymbol(activity: activity, verdict: outcome?.verdict).font(.title2)
                    Text(outcome?.headline ?? "Not run yet").font(.title2.bold()).textSelection(.enabled)
                }
                Text(check.about).foregroundStyle(.secondary)
                HStack(spacing: 14) {
                    Button("Run This Test") { runner.runOne(check) }.disabled(runner.isRunning)
                    if let outcome {
                        Text("\(outcome.date.formatted(date: .abbreviated, time: .shortened)), took \(Self.duration(outcome.seconds))"
                             + (outcome.version.map { ", \($0)" } ?? ""))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let outcome, !outcome.findings.isEmpty { findings(outcome.findings) }
                if let outcome, !outcome.counts.isEmpty { counts(outcome.counts) }
                if let outcome, let project = runner.project {
                    ForEach(check.pictures, id: \.self) {
                        ResultPicture(caption: $0.caption, file: project.results.appendingPathComponent($0.file), date: outcome.date)
                    }
                }
                if let report, !report.isEmpty {
                    GroupBox("Full report") {
                        ScrollView(.horizontal) {
                            Text(report).font(.system(.caption, design: .monospaced)).textSelection(.enabled).padding(6)
                        }
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(check.title)
        // The report, read again every 2 seconds while the test runs, so a long one can be followed.
        .task(id: activity) {
            repeat {
                report = runner.project?.report(check.id)
                try? await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled && activity != nil
        }
    }

    private func findings(_ list: [Outcome.Finding]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(list, id: \.self) { finding in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    StatusSymbol(activity: nil, verdict: finding.verdict)
                    Text(finding.text.prefix(1).uppercased() + finding.text.dropFirst()).textSelection(.enabled)
                }
            }
        }
    }

    private func counts(_ list: [Outcome.Count]) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 28, verticalSpacing: 7) {
            GridRow {
                Text("What was counted").gridColumnAlignment(.leading)
                Text("Now")
                Text("Before")
            }
            .font(.callout).foregroundStyle(.secondary)
            Divider()
            // The problems first, then how much was checked.
            ForEach(list.filter { !$0.isAmount } + list.filter(\.isAmount), id: \.self) { count in
                GridRow {
                    Text(count.kind.prefix(1).uppercased() + count.kind.dropFirst())
                    Text(count.now.formatted()).monospacedDigit().foregroundStyle(count.isWorse ? .red : .primary).bold(count.isWorse)
                    Text(count.before?.formatted() ?? "none").monospacedDigit().foregroundStyle(.secondary)
                }
                .foregroundStyle(count.isAmount ? .secondary : .primary)
            }
        }
        .fixedSize()
    }

    static func duration(_ seconds: Double) -> String {
        seconds < 1 ? "under a second" : Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
    }
}

/// A picture a test made. `date` is the test's, so a new run shows its new picture.
struct ResultPicture: View {
    let caption: String, file: URL, date: Date
    @State private var image: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let image {
                Text(caption).font(.headline)
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(maxWidth: min(image.size.width, 800), maxHeight: 520, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .task(id: date) { image = (try? Data(contentsOf: file)).flatMap(NSImage.init(data:)) }
    }
}
