import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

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

    // The real engine mutes before the viewer can classify the callback. Lifecycle order determines
    // whether the viewer saves that mute or restores the sound choice on return.
    @Test("story sound distinguishes interruptions from suspension across both lifecycle orders",
          arguments: ["beganFirst", "backgroundFirst", "foreground", "genuineBeforeBackground", "suspensionAfterReturn"])
    func interruptionMute(order: String) async throws {
        let reporter = Reporter()
        let harness = try await SdkHarness.start(campaigns: [])
        defer { harness.tearDown(); MediaServices.reset() }
        MediaServices.override(videoSession: YamlTestkitURLProtocol.mediaSession())
        let entry = StoryViewerEntry(
            stories: [StoryItemConfig(type: .video, url: "https://testkit.local/assets/movie.mp4", duration: nil)],
            startIndex: 0, handover: nil, restartOnCompleted: true, startMuted: false,
            defaultDurationMs: 60_000, reporter: reporter, onDismiss: {})
        try harness.mount {
            StoryViewer(entry: entry) { context in
                Button(context.muted ? "Story muted" : "Story audible", action: context.toggleMute)
            }
        }
        func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: nil) }
        func interruption(_ type: AVAudioSession.InterruptionType, genuine: Bool = false, suspended: Bool = false) {
            var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
            if genuine { info[AVAudioSessionInterruptionReasonKey] = AVAudioSession.InterruptionReason.default.rawValue }
            if suspended { info[AVAudioSessionInterruptionWasSuspendedKey] = true }
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: info)
        }
        let pool = MediaServices.current.videoPool
        let key = storyPoolKey(namespace: nil, index: 0)
        try await harness.waitUntil("the story plays with sound", timeout: 5) {
            pool.heldPlayer(for: key)?.isPlaying == true && pool.sound.hasOwner && harness.isShowing("Story audible")
        }
        let player = try #require(pool.heldPlayer(for: key))

        let genuineBeforeBackground = order == "genuineBeforeBackground"
        if order == "backgroundFirst" || order == "suspensionAfterReturn" {
            post(UIApplication.didEnterBackgroundNotification)
        }
        interruption(.began, genuine: genuineBeforeBackground)
        #expect(player.avPlayer.isMuted, "the engine mutes synchronously")
        if genuineBeforeBackground { post(UIApplication.didEnterBackgroundNotification) }
        if order == "beganFirst" {
            try await Task.sleep(nanoseconds: 50_000_000)
            post(UIApplication.didEnterBackgroundNotification)
        }

        if order == "foreground" {
            let before = player.positionMs
            try await harness.waitUntil("the muted story keeps playing") {
                player.positionMs > before + 200 && harness.isShowing("Story muted")
            }
            interruption(.ended)
            try await harness.settle(0.4)
            #expect(player.isPlaying && player.avPlayer.isMuted && harness.isShowing("Story muted"))
            try await harness.tap(label: "Story muted")
            try await harness.waitUntil("the tap restores sound") {
                player.isPlaying && !player.avPlayer.isMuted && harness.isShowing("Story audible")
            }
        } else {
            try await harness.waitUntil("the background pauses the story") { !player.isPlaying }
            try await harness.settle(0.4)
            let expectedLabel = genuineBeforeBackground ? "Story muted" : "Story audible"
            #expect(harness.isShowing(expectedLabel))
            post(UIApplication.willEnterForegroundNotification)
            post(UIApplication.didBecomeActiveNotification)
            try await harness.waitUntil("the story resumes with the choice intact") {
                player.isPlaying && player.avPlayer.isMuted == genuineBeforeBackground && harness.isShowing(expectedLabel)
            }
            if order == "suspensionAfterReturn" {
                interruption(.began, suspended: true)
                #expect(player.avPlayer.isMuted, "the delayed suspension mutes the engine synchronously")
                try await harness.waitUntil("the already-foreground story recovers its sound") {
                    player.isPlaying && !player.avPlayer.isMuted && harness.isShowing("Story audible")
                }
                interruption(.began)
                try await harness.waitUntil("the old suspension cannot suppress the next interruption") {
                    player.isPlaying && player.avPlayer.isMuted && harness.isShowing("Story muted")
                }
            }
        }
    }

    // Fails if the viewer stops handing `foreground` to its session (`.onChange(of: foreground)`), or counts a hold as time
    // away (`foreground` reading `running`), or counts the app in the background or a cover over the viewer: a page's `watch_ms`
    // is the time the viewer was in front of the person, the finger held on it included.
    @Test("a hold counts toward watch_ms; the app in the background and a cover over the viewer do not", arguments: ["hold", "background", "lock", "shade", "cover"])
    func foregroundTime(how: String) async throws {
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
