import SwiftUI
import Testing

@testable import DigiaEngage

/// The reels renderer in the real `DigiaHost` (reels plan I7): a `direct` live test is shown by its player when it
/// first draws, whatever its video does, so the live-test watchdog (5 s) never takes a loading player off the screen
/// (Q2/P3; the watchdog removing a player nobody drew is `ReelsEntryTests`). Real `DigiaHost`, real story layer, real
/// pool over the media suites' fake origin, whose one video never answers.
extension RenderedUITests {
@Suite(
    "Reels renderer", .serialized, .tags(.integration, .media),
    .enabled(if: testkitAvailable, testkitSkipReason)
)
@MainActor
struct ReelsRendererChainTests {
    private func directReels(video: URL) -> [String: Any] {
        [
            "id": "id-reels_k", "campaignKey": "reels_k", "campaignType": "reels", "status": "active",
            "templateConfig": [
                "templateType": "reels", "entry": ["kind": "direct"],
                "reels": [["id": "r0", "videoUrl": video.absoluteString]],
            ] as [String: Any],
        ]
    }

    // Fails if the renderer stops reporting the first draw (`markPlayerShown` from the layer's content), or the
    // surface stops treating it as the direct campaign's impression: the watchdog would then close a player that is
    // only loading, which is the owner's decided answer to Q2 (a reel that never draws keeps its spinner).
    @Test("a direct live test whose video never draws is shown, and stays open past the 5 s watchdog")
    func shownPlayerStaysOpenPastTheWatchdog() async throws {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("never-draws.mp4")
        MediaOrigin.set(.status(200, Data()), for: video, held: true)
        let harness = try await SdkHarness.start(campaigns: [])
        defer { harness.tearDown() }
        try harness.mount { Color.clear }
        storyLayerContainerOverride = harness.window.rootViewController
        defer { storyLayerContainerOverride = nil }
        let sdk = harness.sdk

        sdk.handleLiveTestCampaign(
            LiveTestInvocation(
                testInvocationId: "inv-1", campaignId: "id", campaign: directReels(video: video), variables: [:]))
        let showing = try #require(sdk.reelsSurface.player)
        try await harness.waitUntil("the player draws and is reported shown") { showing.shownReported }
        #expect(sdk.liveTestCampaigns[liveTestCepId("inv-1")] == nil, "the live test heard shown")
        #expect(StoryLayerPresence.shared.anyOpen, "the player is on screen in the story layer")

        try await Task.sleep(nanoseconds: 5_600_000_000)

        #expect(sdk.reelsSurface.player === showing, "the watchdog left the loading player alone")
        #expect(StoryLayerPresence.shared.anyOpen)
        MediaOrigin.release(video)
    }
}
}
