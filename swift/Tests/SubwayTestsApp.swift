import SwiftUI

/// Subway Tests: runs the project's tests (tools/check.sh) from a window and shows how well the screensaver works.
///
/// It only starts the tests and reads what they write; it shares no code with the screensaver, so it can't hide a fault in it.
///
/// Options, for checking this app itself:
/// - `--run`: starts Run All at once. (Give it last: AppKit reads the word after an option as its value.)
/// - `--show NAME`: opens that test's page.
/// - `--snapshot out.png`: once any run is over, saves a picture of the window and quits.
@main
struct SubwayTestsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Subway Tests", id: "main") {
            TestsView(selection: Self.option("--show") ?? "summary")
                .environmentObject(delegate.runner)
                .frame(minWidth: 820, minHeight: 520)
        }
        .defaultSize(width: 1080, height: 760)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Subway Tests") { NSApp.showAboutWithBuild(nil) }
            }
            CommandMenu("Tests") {
                TestCommands(runner: delegate.runner)
            }
        }
    }

    /// The value after `flag` on the command line.
    static func option(_ flag: String) -> String? {
        let arguments = CommandLine.arguments
        return arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
    }
}

/// The Tests menu.
struct TestCommands: View {
    @ObservedObject var runner: TestRunner

    var body: some View {
        Button("Run All Tests") { runner.runAll() }.keyboardShortcut("r").disabled(runner.isRunning || runner.project == nil)
        Button("Stop") { runner.stop() }.keyboardShortcut(".").disabled(!runner.isRunning)
        Divider()
        Button("Choose Project Folder…") { runner.chooseProject() }.disabled(runner.isRunning)
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let runner = TestRunner()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let picture = SubwayTestsApp.option("--snapshot")
        if picture == nil { NSApp.activate(ignoringOtherApps: true) }  // come to the front even when launched from Terminal
        if CommandLine.arguments.contains("--run") { runner.runAll() }
        guard let picture else { return }
        Task {
            // SwiftUI makes the window a moment after launch.
            repeat { try? await Task.sleep(for: .seconds(2)) } while runner.isRunning
            if let window = NSApp.windows.first(where: { !$0.title.isEmpty && $0.isVisible }), let image = Self.picture(of: window) {
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: picture))
            }
            NSApp.terminate(nil)
        }
    }

    /// One of this app's own windows as macOS shows it. (AppKit's way of drawing a view into a picture leaves SwiftUI's sidebar
    /// and toolbar blank. The function is no longer in the SDK, but it's still in macOS, and an app's own windows need no permission.)
    private static func picture(of window: NSWindow) -> CGImage? {
        typealias Function = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let onlyThisWindow: UInt32 = 1 << 3, withoutShadow: UInt32 = 1 << 0
        return unsafeBitCast(symbol, to: Function.self)(.null, onlyThisWindow, UInt32(window.windowNumber), withoutShadow)?.takeRetainedValue()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Quitting stops the tests that are running too.
    func applicationWillTerminate(_ notification: Notification) {
        runner.stop()
    }
}
