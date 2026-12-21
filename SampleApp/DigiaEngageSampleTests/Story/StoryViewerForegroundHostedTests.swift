import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

extension HostedUITests {
/// What a rendered story viewer counts as the foreground time of a page (D19 item 6): a hold under a finger counts, the app in the
/// background and something covering the viewer (`playbackAllowed` false) do not. The session's arithmetic is
/// `StoryEngagementTimeTests`'; this is the viewer's wiring of `foreground` into it, on a fake monotonic clock.
@Suite("Story viewer foreground time", .serialized, .tags(.component, .media))
@MainActor
struct StoryViewerForegroundHostedTests {
    @MainActor private final class Clock { var now: TimeInterval = 0 }

    @MainActor private final class Cover: ObservableObject { @Published var allowed = true }

    @MainActor private final class Reporter: StoryViewerReporter {
        var watch: [Int64] = []
        func onDismissed(index: Int, watchMs: Int64) { watch.append(watchMs) }
    }

    @MainActor private final class Handle { var dismiss: (@MainActor () -> Void)? }

    private struct Viewer: View {
        @ObservedObject var cover: Cover
        let reporter: Reporter
        let handle: Handle

        var body: some View {
            let entry = StoryViewerEntry(
                stories: [StoryItemConfig(type: .image, url: "https://viewer.test/0.jpg", duration: 600_000)],
                startIndex: 0, handover: nil, restartOnCompleted: false, startMuted: true,
                defaultDurationMs: 600_000, reporter: reporter, onDismiss: {}, playbackAllowed: cover.allowed)
            let handle = handle
            return StoryViewer(entry: entry) { (context: StoryViewerContext) -> Color in
                handle.dismiss = context.dismiss
                return Color.clear
            }
        }
    }

    private func mount(_ view: some View) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }

    // Fails if the viewer stops handing `foreground` to its session (`.onChange(of: foreground)`), or counts a hold as time
    // away (`foreground` reading `running`), or counts the app in the background or a cover over the viewer: a page's `watch_ms`
    // is the time the viewer was in front of the person, the finger held on it included.
    @Test("a hold counts toward watch_ms; the app in the background and a cover over the viewer do not", arguments: ["hold", "background", "lock", "call", "shade", "cover"])
    func foregroundTime(how: String) async throws {
        let calls = HostedCallActivity()
        AudioInterruptionWatch.callActivityForTesting = calls
        defer { AudioInterruptionWatch.callActivityForTesting = nil }
        let clock = Clock()
        StoryPageTimer.uptimeForTesting = { clock.now }
        defer { StoryPageTimer.uptimeForTesting = nil }
        let cover = Cover()
        let reporter = Reporter()
        let handle = Handle()
        let window = try mount(Viewer(cover: cover, reporter: reporter, handle: handle))
        defer { window.isHidden = true; window.rootViewController = nil }
        TouchSynthesizer.drainRunLoop(for: 0.3)

        clock.now = 1
        switch how {
        case "hold":
            let centre = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
            try TouchSynthesizer.press(at: centre, in: window, for: 0.4, whileHeld: { clock.now = 4 })
        case "background":
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            TouchSynthesizer.drainRunLoop(for: 0.2)
            clock.now = 8
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        case "lock":
            // A lock: background, with an audio interruption that began because the app was suspended and never ends.
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                    AVAudioSessionInterruptionReasonKey: AVAudioSession.InterruptionReason.appWasSuspended.rawValue,
                ])
            TouchSynthesizer.drainRunLoop(for: 0.2)
            clock.now = 8
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await Task.sleep(nanoseconds: 500_000_000)
        case "call":
            // The call holds the viewer through a background return and a separate audio end.
            calls.hasLiveCall = true
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
            TouchSynthesizer.drainRunLoop(for: 0.2)
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
            try await Task.sleep(nanoseconds: 300_000_000)
            clock.now = 8
            calls.hasLiveCall = false
            // The page plays on a moment after the end (the viewer's sound goes back on its player first): a task, so suspend for it.
            try await Task.sleep(nanoseconds: 500_000_000)
        case "shade":
            // A shade or Control Center pull resigns active and never leaves: the story goes on (D24-3).
            NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
            TouchSynthesizer.drainRunLoop(for: 0.2)
            clock.now = 8
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        default:
            cover.allowed = false
            TouchSynthesizer.drainRunLoop(for: 0.2)
            clock.now = 8
            cover.allowed = true
        }
        TouchSynthesizer.drainRunLoop(for: 0.5)
        clock.now = how == "hold" ? 5 : 9
        let dismiss = try #require(handle.dismiss)
        dismiss()

        // The hold is 0..5 s in front of the person; the away stretches are 1..8 s of 0..9.
        #expect(reporter.watch == [how == "hold" ? 5_000 : how == "shade" ? 9_000 : 2_000], "\(how): \(reporter.watch)")
    }
}
}
