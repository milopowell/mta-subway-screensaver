// Loads the built screensaver the way macOS does and checks it works, without installing it or touching the
// screen: it runs the saver on live data, renders what it shows to a PNG, measures its CPU use, checks it stops
// when macOS announces the screensaver is ending, and renders its Options sheet.
//
// Build and run (from the project's folder):
//   swiftc -O tools/test_saver.swift -o /tmp/test_saver
//   /tmp/test_saver swift/build/DerivedData/Build/Products/Release/SubwaySaver.saver /tmp/saver_test
// Writes <out>_screen.png and <out>_options.png. It ends with PASS, WARN (worth a look), FAIL or SKIP (couldn't tell) for
// each thing it checked, and exit code 1 if any failed.
//
// Long run: add --soak SECONDS to keep the saver running that long, printing its memory footprint (as Activity
// Monitor shows it), the memory it has in use and its CPU use every minute, then a summary; the other checks run
// afterwards. It takes at least 20 minutes to tell whether memory keeps growing.

import AppKit
import ScreenSaver

func cpuSeconds() -> Double {
    var ts = timespec()
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts)
    return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
}

/// This process's memory footprint in MB (what Activity Monitor shows as "Memory").
func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

/// The memory this process has asked for and not given back, in MB. The footprint also counts memory it has given back
/// but macOS hasn't collected yet, which comes and goes by several MB; this doesn't, so a leak shows in it much sooner.
/// (It leaves out pictures macOS keeps for the process, which only the footprint counts.)
func inUseMB() -> Double {
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil, &stats)  // nil: every zone together
    return Double(stats.size_in_use) / 1_048_576
}

/// How fast the memory in use grows, in MB per hour, or nil if the run was too short to tell.
func growthPerHour(_ samples: [(minute: Double, mb: Double, inUse: Double)]) -> Double? {
    // 1. Leave out the first five minutes, when the map, the trains and the first downloads fill it up.
    let settled = samples.filter { $0.minute > 5.5 }
    guard settled.count >= 14 else { return nil }
    // 2. Take the middle value of the first third and of the last third, so a single minute that happened to fall in
    //    the middle of a download doesn't count.
    let third = settled.count / 3
    func middle(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
    let first = settled.prefix(third), last = settled.suffix(third)
    let grown = middle(last.map(\.inUse)) - middle(first.map(\.inUse))
    // 3. Divide by the time between the two.
    return grown / ((middle(last.map(\.minute)) - middle(first.map(\.minute))) / 60)
}

/// Runs the main loop for `seconds` and returns the CPU used meanwhile, as a percentage of one core.
func run(_ seconds: Double) -> Double {
    let start = cpuSeconds()
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    return (cpuSeconds() - start) / seconds * 100
}

func writePNG(_ image: CGImage, _ path: String) {
    let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
    try! png.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
}

let arguments = CommandLine.arguments
guard arguments.count >= 3, let bundle = Bundle(path: arguments[1]) else {
    print("usage: test_saver <SubwaySaver.saver> <output prefix> [--soak SECONDS]")
    exit(1)
}
setvbuf(stdout, nil, _IOLBF, 0)  // each line as it's printed, even into a file, so a long run can be followed
let soakSeconds = arguments.firstIndex(of: "--soak").flatMap { $0 + 1 < arguments.count ? Double(arguments[$0 + 1]) : nil }
let out = arguments[2]
_ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)

guard bundle.load(), let saverClass = bundle.principalClass as? ScreenSaverView.Type else {
    print("FAIL: the bundle didn't load, or its principal class isn't a ScreenSaverView")
    exit(1)
}
print("loaded \(bundle.bundleIdentifier ?? "?"), principal class \(saverClass)")

let size = NSSize(width: 1512, height: 982)
guard let saver = saverClass.init(frame: NSRect(origin: .zero, size: size), isPreview: false) else {
    print("FAIL: init(frame:isPreview:) returned nil")
    exit(1)
}
// macOS puts the view in a full-screen window, which lays it out; do the same without a window.
saver.subviews.first?.frame = saver.bounds
saver.layoutSubtreeIfNeeded()
saver.subviews.first?.layoutSubtreeIfNeeded()
saver.startAnimation()
print("started; waiting for the first downloads...")
_ = run(15)
let cpuRunning = run(30)
print(String(format: "CPU while running: %.1f%% of one core", cpuRunning))
/// What was checked, in order: PASS, WARN, FAIL or SKIP, and what it found in words.
var verdicts: [(mark: String, text: String)] = []
func check(_ ok: Bool, _ good: String, else bad: String, _ figures: String = "") {
    verdicts.append((ok ? "PASS" : "FAIL", (ok ? good : bad) + figures))
}
// About 1% on an M-series Mac. Exactly 0 would mean it never started (or the display is asleep, when it pauses itself).
check(cpuRunning > 0.05 && cpuRunning < 5, "runs lightly", else: cpuRunning < 5 ? "doesn't seem to be running" : "works the processor too hard",
      String(format: " (%.1f%% of one core; the limit is 5%%)", cpuRunning))

if let soakSeconds {
    // Sample once a minute: elapsed minutes, memory footprint, memory in use, CPU over that minute.
    print("minute  memory MB  in use MB  CPU %")
    var samples: [(minute: Double, mb: Double, inUse: Double)] = []
    let start = Date()
    while Date().timeIntervalSince(start) < soakSeconds {
        // The real screensaver ending (macOS's "will stop" message reaches every Subway screensaver, this one
        // included) stops this copy too: start it again, as macOS does with the next screensaver session.
        saver.startAnimation()
        let cpu = run(60)
        samples.append((Date().timeIntervalSince(start) / 60, footprintMB(), inUseMB()))
        let now = samples.last!
        print(String(format: "%6.0f  %9.1f  %9.1f  %5.1f", now.minute, now.mb, now.inUse, cpu))
        fflush(stdout)
    }
    let peak = samples.map(\.mb).max()!, growth = growthPerHour(samples)
    print(String(format: "soak: %.0f minutes; memory first %.1f MB, peak %.1f MB, last %.1f MB; in use at the end %.1f MB",
                 samples.last!.minute, samples.first!.mb, peak, samples.last!.mb, samples.last!.inUse)
          + (growth.map { String(format: ", trend %+.1f MB per hour", $0) } ?? ""))
    // 1. The size: the footprint moves between about 50 and 70 MB.
    check(peak < 120, "memory stays small", else: "uses too much memory", String(format: " (%.0f MB at most; the limit is 120 MB)", peak))
    // 2. The trend: the memory in use rises by up to 1 MB an hour while the half hour of train history fills, and with
    //    the number of trains. Faster than 5 MB an hour is more than either explains.
    if let growth {
        let figures = String(format: " (%+.1f MB an hour in use; the limit is +5 MB)", growth)
        verdicts.append(growth < 5 ? ("PASS", "memory stays level" + figures)
                                   : ("WARN", "memory keeps growing" + figures + ": run it for longer to see whether it stops"))
    } else {
        verdicts.append(("SKIP", "whether memory keeps growing: that takes a run of at least 20 minutes"))
    }
}

// What it shows: the layer tree (map, trains), then the AppKit-drawn views (next-train board) on top.
let scale: CGFloat = 2
let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
ctx.scaleBy(x: scale, y: scale)
let content = saver.subviews.first!
content.layer?.render(in: ctx)
for view in content.subviews where !view.isHidden {
    if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        view.cacheDisplay(in: view.bounds, to: rep)
        if let image = rep.cgImage { ctx.draw(image, in: view.frame) }
    }
}
writePNG(ctx.makeImage()!, out + "_screen.png")

// macOS announces the end of the screensaver; everything should stop.
DistributedNotificationCenter.default().postNotificationName(.init("com.apple.screensaver.willstop"), object: nil,
                                                             userInfo: nil, deliverImmediately: true)
_ = run(2)
let cpuStopped = run(20)
print(String(format: "CPU after 'will stop': %.2f%% of one core", cpuStopped))

// The Options sheet.
if saver.hasConfigureSheet, let sheet = saver.configureSheet, let view = sheet.contentView {
    _ = run(0.5)  // let the sheet finish filling its station list
    view.appearance = NSAppearance(named: .darkAqua)
    view.wantsLayer = true
    view.layer?.backgroundColor = NSColor(white: 0.16, alpha: 1).cgColor
    view.frame = NSRect(origin: .zero, size: view.fittingSize)
    view.layoutSubtreeIfNeeded()
    if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
        writePNG(rep.cgImage!, out + "_options.png")
    }
    print("Options sheet: \(Int(view.fittingSize.width))×\(Int(view.fittingSize.height)) pt")
    check(true, "has an Options sheet", else: "")
} else {
    check(false, "", else: "has no Options sheet")
}
check(cpuStopped < 0.5, "stops when the screensaver ends", else: "keeps working after the screensaver ends",
      String(format: " (%.2f%% of one core afterwards)", cpuStopped))
for verdict in verdicts { print("\(verdict.mark): \(verdict.text)") }
exit(verdicts.contains { $0.mark == "FAIL" } ? 1 : 0)
