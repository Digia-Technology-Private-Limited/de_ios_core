import AVFoundation
import SwiftUI
import Testing

@testable import DigiaEngage
@testable import DigiaVideoEngine

/// The reels inline entries through the real chain (reels plan I8; port of Android `ReelsInlineRealChainTest`): a real
/// `DigiaHost` with a real `DigiaSlot` in it, the reels surface and the player in the story layer, the real video pool over
/// the media suites' fake origin (which serves a real MP4, so the video plays). The handover is judged on the player itself:
/// the preview's or the tile's player must be the one the player's page plays, and it must never be paused on the way.
extension RenderedUITests {
@Suite(
    "Reels inline entries", .serialized, .tags(.integration, .media),
    .enabled(if: testkitAvailable, testkitSkipReason)
)
@MainActor
struct ReelsInlineChainTests {
    static let campaignKey = "reels_k"
    static let slotKey = "home_slot"

    /// A fixed network class for the preview's metered rule.
    private final class FixedNetwork: SlowNetworkSource, @unchecked Sendable {
        let isSlow = false
        let isMetered: Bool
        init(metered: Bool) { isMetered = metered }
    }

    /// Everything a test needs: the SDK harness with a slot mounted, the reels' real videos and the pool.
    @MainActor
    private struct Rig {
        let harness: SdkHarness
        let videos: [URL]
        var pool: VideoPlayerPool { MediaServices.current.videoPool }
        var surface: ReelsSurface { harness.sdk.reelsSurface }
        func key(_ index: Int) -> String { reelsPoolKey(namespace: ReelsInlineChainTests.campaignKey, index: index) }

        func end() {
            harness.tearDown()
            storyLayerContainerOverride = nil
            MediaOrigin.end()
        }
    }

    private static func campaign(style: String, videos: [URL], railOn: Bool = true, startMuted: Bool = true) -> [String: Any] {
        var template: [String: Any] = [
            "templateType": "reels",
            "slotKey": slotKey,
            "player": ["startMuted": startMuted],
            "entry": ["kind": "inline", "inlineStyle": style],
            "reels": videos.enumerated().map { ["id": "r\($0.offset)", "videoUrl": $0.element.absoluteString] },
        ]
        if style == "canvas" {
            template["card"] = [
                "designWidth": 360,
                "canvas": [
                    "version": 2, "canvasWidth": 360, "canvasHeight": 200,
                    "children": [
                        [
                            "kind": "widget", "id": "rail", "rect": ["x": 0, "y": 0, "width": 1, "height": 1],
                            "widget": [
                                "type": "digia/reelsRail",
                                "props": ["showRail": railOn, "cardAspectRatio": 0.5625, "cardSpacing": 12, "cardCornerRadius": 12],
                            ],
                        ]
                    ],
                ] as [String: Any],
            ] as [String: Any]
        }
        return [
            "id": "id-\(campaignKey)", "campaignKey": campaignKey, "campaignType": "reels", "status": "active",
            "templateConfig": template,
        ]
    }

    private func start(
        style: String, reels: Int = 3, metered: Bool = false, railOn: Bool = true, startMuted: Bool = true
    ) async throws -> (Rig, CampaignPresentation) {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        let movie = try testkitAsset("movie.mp4")
        let videos = (0..<reels).map { MediaOrigin.url("reel-\($0).mp4") }
        for video in videos { MediaOrigin.set(.status(200, movie), for: video) }
        let harness = try await SdkHarness.start(
            campaigns: [Self.campaign(style: style, videos: videos, railOn: railOn, startMuted: startMuted)])
        try harness.mount {
            DigiaSlot(Self.slotKey)
                .environment(\.storySlowNetwork, FixedNetwork(metered: metered))
        }
        storyLayerContainerOverride = harness.window.rootViewController
        let presentation = try harness.deliver(Self.campaignKey)
        return (Rig(harness: harness, videos: videos), presentation)
    }

    // Fails if the `inSlot` entry does not play its own player in its slot (`InlineReelsView` -> `ReelsInSlotPlayer`), plays
    // with sound although the campaign says `startMuted: false` (the forced `startMuted` in `ReelsInSlotPlayer`), or opens a
    // full-screen player (D16).
    @Test("an inSlot entry plays reel 0 in its slot at first draw, muted, and never opens a player")
    func inSlotPlaysInItsSlot() async throws {
        let (rig, _) = try await start(style: "inSlot", startMuted: false)
        defer { rig.end() }
        let key = rig.key(0)

        try await rig.harness.waitUntil("reel 0 plays in the slot", timeout: 10) {
            (rig.pool.heldPlayer(for: key)?.positionMs ?? 0) > 1_000
        }

        let player = try #require(rig.pool.heldPlayer(for: key))
        #expect(player.isPlaying)
        #expect(player.avPlayer.isMuted, "a slot starts muted whatever the campaign says")
        #expect(rig.surface.player == nil, "the slot is the player: no full-screen one is open")
        #expect(rig.harness.element(id: "ReelsInSlotPlayer") != nil)
    }

    // Fails if removing the slot leaves the player's hold behind (`ReelsPlayer`'s `onDisappear` stopping the plan). The
    // entry's snapshot is pinned by `ReelsEntryTests.clearingTheSlotEndsTheEntry`.
    @Test("removing the slot ends the inSlot player and the entry")
    func removingTheSlotEndsIt() async throws {
        let (rig, presentation) = try await start(style: "inSlot")
        defer { rig.end() }
        let key = rig.key(0)
        try await rig.harness.waitUntil("reel 0 plays in the slot", timeout: 10) {
            (rig.pool.heldPlayer(for: key)?.positionMs ?? 0) > 500
        }
        _ = presentation

        rig.harness.sdk.inlineController.dismissCampaign(Self.slotKey)

        try await rig.harness.waitUntil("the player's hold is given back", timeout: 5) { rig.pool.heldPlayer(for: key) == nil }
        #expect(rig.harness.sdk.inlineController.getCampaign(Self.slotKey) == nil, "the slot is empty")
        #expect(rig.surface.player == nil)
    }

    // Fails if a metered network still plays the slot (the `started` rule of `ReelsSlotState`, D6): the poster only, and
    // no player is borrowed for it.
    @Test("on a metered network the inSlot player borrows no player")
    func meteredNetworkBorrowsNoPlayer() async throws {
        let (rig, _) = try await start(style: "inSlot", metered: true)
        defer { rig.end() }

        try await rig.harness.settle(1.5)

        #expect(rig.pool.heldPlayer(for: rig.key(0)) == nil)
        #expect(rig.harness.element(id: "ReelsInSlotPlayer") != nil, "the slot itself is on screen")
        #expect(rig.surface.player == nil)
    }
}
}
