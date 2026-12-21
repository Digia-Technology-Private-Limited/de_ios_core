import SwiftUI
import Testing

@testable import DigiaEngage

/// An organic `direct` showing through `DigiaHost`, with a video that never draws a frame. The live-test watchdog is covered by YAML r13.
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

    // Fails if the real renderer stops being what shows an organic `direct` player (`Experience Viewed` with `reels_direct` goes
    // out when the layer first draws the player, once, whatever its video does), or the close stops ending the showing in order:
    // the visit's Step Dismissed and then the Experience Dismissed with the reason, both with the one `impression_id`.
    @Test("an organic direct showing through DigiaHost: Viewed when the player draws, Dismissed in order on a back")
    func organicShowingThroughTheHost() async throws {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("never-draws-organic.mp4")
        MediaOrigin.set(.status(200, Data()), for: video, held: true)
        let harness = try await SdkHarness.start(campaigns: [directReels(video: video)])
        defer { harness.tearDown() }
        try harness.mount { Color.clear }
        storyLayerContainerOverride = harness.window.rootViewController
        defer { storyLayerContainerOverride = nil }
        let sdk = harness.sdk

        _ = try harness.deliver("reels_k")
        let showing = try #require(sdk.reelsSurface.player)
        try await harness.waitUntil("the player draws and is reported shown") { showing.shownReported }
        try await harness.settle(0.3)
        let shown = try await harness.events().filter { $0["event_name"] as? String == "Digia Experience Viewed" }
        #expect(shown.count == 1)
        #expect((shown.first?["properties"] as? [String: Any])?["display_style"] as? String == "reels_direct")

        sdk.reelsSurface.closePlayer(token: showing.token, reason: .backGesture)
        try await harness.settle(0.3)
        let events = try await harness.events().filter { ($0["event_name"] as? String)?.hasPrefix("Digia ") == true }
        let names = events.compactMap { $0["event_name"] as? String }.filter { $0 != "Digia Experience Triggered" }
        #expect(names == ["Digia Experience Viewed", "Digia Step Dismissed", "Digia Experience Dismissed"])
        #expect(Set(events.compactMap { $0["impression_id"] as? String }).count == 1)
        let end = events.last?["properties"] as? [String: Any]
        #expect(end?["dismiss_reason"] as? String == "back_gesture")
        MediaOrigin.release(video)
    }
}
}
