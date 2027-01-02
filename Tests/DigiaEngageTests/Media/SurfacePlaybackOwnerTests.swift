import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension RenderedUITests {
/// AV-20b (Scenario 3B): the engine's LIFO `PlaybackOwner` across the SDK's video surfaces. The
/// latest Digia video to start playing pauses the earlier one, which plays on when the later one
/// closes or pauses. A collapsed PiP is no cover (`MediaCoverState`), so it is the owner, not
/// AV-17b, that pauses an inline canvas video under it. A story page that takes over a rail card's
/// player shares it, so the handover never pauses it.
///
/// One pool for every surface (the owner is per pool); every video is a local file.
@Suite("Surfaces share the LIFO playback owner (AV-20b)", .serialized,
       .tags(.integration, .pip, .floater, .media),
       .enabled(if: testkitAvailable, testkitSkipReason))
@MainActor
struct SurfacePlaybackOwnerTests {

    private static let size = CGSize(width: 390, height: 844)

    @MainActor
    final class Toggle: ObservableObject {
        @Published var on = false
    }

    private func movieURL() throws -> URL {
        let workspace = try #require(FixtureLoader.workspaceURL())
        return workspace.appendingPathComponent("testkit/mock-server/assets/movie.mp4")
    }

    private func installPool(_ cleanups: inout [() -> Void]) -> VideoPlayerPool {
        let pool = VideoPlayerPool(maxPlayers: 4, makeItem: { AVPlayerItem(url: $0) })
        MediaServices.override(videoPool: pool)
        cleanups.append { MediaServices.reset() }
        return pool
    }

    private func rate(_ pool: VideoPlayerPool, _ key: String) -> Float {
        pool.heldPlayer(for: key)?.avPlayer.rate ?? 0
    }

    private func mount<Content: View>(_ content: Content, _ cleanups: inout [() -> Void]) -> UIWindow {
        let window = ComponentTestHost.makeWindow(frame: CGRect(origin: .zero, size: Self.size))
        window.rootViewController = UIHostingController(rootView: content
            .environment(\.digiaCampaignKey, "av20")
            .frame(width: Self.size.width, height: Self.size.height))
        window.makeKeyAndVisible()
        ComponentTestHost.drainRunLoop(for: 0.05)
        cleanups.append { ComponentTestHost.unmount(window) }
        return window
    }

    /// Starts the Test Kit's looping `pip_mute_toggle` PiP (collapsed) over the given pool.
    private func startPip(_ cleanups: inout [() -> Void]) async throws -> FloaterOrchestrator {
        activeFloaterWindowGeometryOverride = (CGRect(origin: .zero, size: Self.size), EdgeInsets())
        cleanups.append { activeFloaterWindowGeometryOverride = nil }
        let json = try floaterFixture("pip/pip_mute_toggle", setting: [
            (["media", "loop"], true), (["behavior", "autoDismissAfterMs"], 86_400_000),
        ])
        let campaign = try #require(try CampaignModel.fromJson(json, designTokens: fixtureTokens(json)))
        let orchestrator = try #require(SDKInstance.shared.floaterOrchestrator)
        let started = orchestrator.start(
            campaign,
            payload: CEPTriggerPayload(cepCampaignId: "av20_pip", campaignKey: campaign.campaignKey, cepMetadata: [:]),
            screenName: nil)
        try #require(started, "refused: \(orchestrator.lastStartFailureReason ?? "unknown")")
        let window = ComponentTestHost.makeWindow(frame: CGRect(origin: .zero, size: Self.size))
        window.rootViewController = UIHostingController(rootView: FloaterOverlayView().ignoresSafeArea())
        window.makeKeyAndVisible()
        cleanups.append {
            orchestrator.dispose()
            ComponentTestHost.drainRunLoop(for: 0.2)
            window.rootViewController = nil
            window.isHidden = true
        }
        return orchestrator
    }

    private func pipRate(_ orchestrator: FloaterOrchestrator) -> Float {
        orchestrator.player?.avPlayer.rate ?? 0
    }

    // Fails if the PiP window's video stops going through `MediaVideo` (`VideoShowing`): a PiP
    // played straight on its player takes no playback, so the canvas video plays on under it.
    @Test("a collapsed PiP pauses the inline canvas video, which plays on when the PiP closes")
    func collapsedPipPausesCanvas() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let pool = installPool(&cleanups)
        _ = mount(MediaVideo(url: try movieURL().absoluteString, loop: true, pausesWhenHidden: true,
                             playerKey: "canvas"), &cleanups)
        #expect(await waitUntilMedia { rate(pool, "canvas") > 0 }, "the canvas video plays")

        let pip = try await startPip(&cleanups)
        #expect(await waitUntilMedia { !pip.awaitingMedia && pipRate(pip) > 0 }, "the PiP plays")
        #expect(pip.surface == .collapsed)
        #expect(MediaCoverState.shared.covers.isEmpty, "a collapsed PiP is no cover")
        #expect(await waitUntilMedia { rate(pool, "canvas") == 0 }, "the canvas video pauses under the PiP")
        let frozen = pool.heldPlayer(for: "canvas")?.avPlayer.currentTime().seconds ?? -1
        ComponentTestHost.drainRunLoop(for: 0.4)
        #expect(pool.heldPlayer(for: "canvas")?.avPlayer.currentTime().seconds == frozen, "its time is frozen")
        #expect(pipRate(pip) > 0, "and the PiP plays on")

        pip.dismiss(.userClose)
        #expect(await waitUntilMedia { pip.state == nil })
        #expect(await waitUntilMedia { rate(pool, "canvas") > 0 }, "the canvas video plays on after the PiP closes")
    }

    // Fails if `FloaterOrchestrator.togglePlayback` drives the player directly again: the user's
    // pause kept the playback, so the canvas video stayed paused under a paused PiP; the user's
    // play took none, so both played.
    @Test("pausing the PiP from its control lets the canvas video play; playing it pauses the canvas again")
    func pipControlHandsPlaybackBack() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let pool = installPool(&cleanups)
        _ = mount(MediaVideo(url: try movieURL().absoluteString, loop: true, pausesWhenHidden: true,
                             playerKey: "canvas"), &cleanups)
        #expect(await waitUntilMedia { rate(pool, "canvas") > 0 })
        let pip = try await startPip(&cleanups)
        #expect(await waitUntilMedia { !pip.awaitingMedia && pipRate(pip) > 0 })
        #expect(await waitUntilMedia { rate(pool, "canvas") == 0 })

        pip.togglePlayback()
        #expect(await waitUntilMedia { pipRate(pip) == 0 }, "the PiP pauses")
        #expect(await waitUntilMedia { rate(pool, "canvas") > 0 }, "the canvas video plays on")

        pip.togglePlayback()
        #expect(await waitUntilMedia { pipRate(pip) > 0 }, "the PiP plays again")
        #expect(await waitUntilMedia { rate(pool, "canvas") == 0 }, "and the canvas video pauses again")
    }

    @Test("a second inline canvas video pauses the first, which plays on when the second leaves")
    func twoCanvasVideos() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let pool = installPool(&cleanups)
        let url = try movieURL().absoluteString
        let second = Toggle()
        struct Stage: View {
            let url: String
            @ObservedObject var second: Toggle
            var body: some View {
                VStack {
                    MediaVideo(url: url, loop: true, pausesWhenHidden: true, playerKey: "canvas-a")
                        .frame(height: 300)
                    if second.on {
                        MediaVideo(url: url, loop: true, pausesWhenHidden: true, playerKey: "canvas-b")
                            .frame(height: 300)
                    }
                }
            }
        }
        _ = mount(Stage(url: url, second: second), &cleanups)
        #expect(await waitUntilMedia { rate(pool, "canvas-a") > 0 })

        second.on = true
        #expect(await waitUntilMedia { rate(pool, "canvas-b") > 0 }, "the second video plays")
        #expect(await waitUntilMedia { rate(pool, "canvas-a") == 0 }, "the first pauses")

        second.on = false
        #expect(await waitUntilMedia { rate(pool, "canvas-a") > 0 }, "the first plays on when the second leaves")
    }

    // Fails if the page's claim pauses the player it took over from the rail card (the owner's
    // same-player rule, or the page borrowing under another key).
    @Test("a story page taking over the rail card's player never pauses it")
    func railToViewerHandoverKeepsPlaying() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let pool = installPool(&cleanups)
        let item = StoryItemConfig(type: .video, url: try movieURL().absoluteString, duration: nil)
        let key = storyPoolKey(namespace: "av20", index: 0)
        let viewer = Toggle()
        struct Stage: View {
            let item: StoryItemConfig
            let key: String
            @ObservedObject var viewer: Toggle
            var body: some View {
                ZStack {
                    StoryRail(items: [item], cardWidth: 100, cardHeight: 110, cardCornerRadius: 8,
                              cardSpacing: 4, overlayOpen: viewer.on, onOpen: { _, _ in })
                    if viewer.on {
                        VideoStoryPage(
                            item: item, pageKey: key, muted: true, playing: true, startMs: nil,
                            onReady: { _ in }, onEnded: {}, onFailure: {}, onLost: {})
                    }
                }
            }
        }
        _ = mount(Stage(item: item, key: key, viewer: viewer), &cleanups)
        #expect(await waitUntilMedia { rate(pool, key) > 0 }, "the rail card plays")
        let railPlayer = pool.heldPlayer(for: key)

        viewer.on = true
        var paused = false
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if rate(pool, key) == 0 { paused = true }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(!paused, "the shared player never paused across the handover")
        #expect(pool.heldPlayer(for: key) === railPlayer, "the page plays the rail card's own player")
        #expect(pool.priority(of: key) == .viewerPage, "held by the page now")
    }
}
}
