#if DEBUG
import AppKit

/// Debug-build integration probe. Never included in a distributable release.
enum ServiceLaunchProbe {
    static let configuration = Bundle.main.object(forInfoDictionaryKey: "ZunoLaunchProbe") as? [String: String]
        ?? ProcessInfo.processInfo.environment
    static var kind: String? { configuration["PEAZIP_TEST_LAUNCH_KIND"] }
    static let launchTime = ProcessInfo.processInfo.systemUptime
    private static var firstWindowMS: Int?
    static var maximumVisibleWindows = 0
    private static var observer: NSObjectProtocol?

    static func started(provider: AppDelegate) {
        guard kind != nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: nil, queue: .main
        ) { _ in sample() }
        sample()
        if let input = configuration["PEAZIP_TEST_ARCHIVE"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + (kind == "service" ? 0.15 : 1.5)) {
                let board = NSPasteboard.withUniqueName()
                board.writeObjects([URL(fileURLWithPath: input) as NSURL])
                var error: NSString = ""
                if configuration["PEAZIP_TEST_EXTRACT_HERE"] == "1" {
                    provider.peaExtractHere(board, userData: "", error: &error)
                } else {
                    provider.peaExtractDesktop(board, userData: "", error: &error)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            finishWhenIdle()
        }
    }

    // A slow first engine launch must not be mistaken for a completed service.
    @MainActor
    private static func finishWhenIdle() {
        if FinderExtractionService.shared.pendingCount > 0,
           ProcessInfo.processInfo.systemUptime - launchTime < 20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { finishWhenIdle() }
            return
        }
        finished()
        NSApp.terminate(nil)
    }

    static func sample() {
        let count = NSApp.windows.filter { $0.isVisible && $0.frame.height > 100 }.count
        if count > 0, firstWindowMS == nil {
            firstWindowMS = Int((ProcessInfo.processInfo.systemUptime - launchTime) * 1000)
        }
        maximumVisibleWindows = max(maximumVisibleWindows, count)
    }

    @MainActor
    static func finished() {
        guard let kind,
              let path = configuration["PEAZIP_TEST_REPORT"] else { return }
        sample()
        let result: [String: Any] = ["firstWindowMS": firstWindowMS ?? -1, "kind": kind,
                                    "pendingExtractions": FinderExtractionService.shared.pendingCount,
                                    "maxVisibleWindows": maximumVisibleWindows,
                                    "backgroundOnly": AppDelegate.backgroundOnly]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: .sortedKeys) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
}
#endif
