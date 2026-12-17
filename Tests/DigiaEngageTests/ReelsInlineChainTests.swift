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

    private static func campaign(style: String, videos: [URL], railOn: Bool = true) -> [String: Any] {
        var template: [String: Any] = [
            "templateType": "reels",
            "slotKey": slotKey,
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
        style: String, reels: Int = 3, metered: Bool = false, railOn: Bool = true
    ) async throws -> (Rig, CampaignPresentation) {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        let movie = try testkitAsset("movie.mp4")
        let videos = (0..<reels).map { MediaOrigin.url("reel-\($0).mp4") }
        for video in videos { MediaOrigin.set(.status(200, movie), for: video) }
        let harness = try await SdkHarness.start(
            campaigns: [Self.campaign(style: style, videos: videos, railOn: railOn)])
        try harness.mount {
            DigiaSlot(Self.slotKey)
                .environment(\.storySlowNetwork, FixedNetwork(metered: metered))
        }
        storyLayerContainerOverride = harness.window.rootViewController
        let presentation = try harness.deliver(Self.campaignKey)
        return (Rig(harness: harness, videos: videos), presentation)
    }

    /// Every `timeControlStatus` the player goes through from now on.
    @MainActor
    private final class StatusLog {
        var statuses: [AVPlayer.TimeControlStatus] = []
        private var observation: NSKeyValueObservation?
        init(_ player: DigiaVideoPlayer) {
            observation = player.avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] _, change in
                if let status = change.newValue { self?.statuses.append(status) }
            }
        }
        var everPaused: Bool { statuses.contains(.paused) }
    }

    // Fails if a tap on the playing preview does not hand its player over (the `storyRailHandover` in `open`), through the
    // `handedOverIndex` line only: in this host the page borrows before the preview lets go, so "same player, never paused,
    // playhead kept" holds without the handover too. Those lines state the outcome; the hold itself is pinned by the
    // `HeldPreview` tests in `ReelsEntryTests`.
    @Test("a tap on the playing inSlot preview opens reel 0 on the same player, never paused, playhead kept")
    func inSlotHandover() async throws {
        let (rig, _) = try await start(style: "inSlot")
        defer { rig.end() }
        let key = rig.key(0)
        try await rig.harness.waitUntil("the preview plays", timeout: 10) {
            (rig.pool.heldPlayer(for: key)?.positionMs ?? 0) > 1_500
        }
        let player = try #require(rig.pool.heldPlayer(for: key))
        let before = player.positionMs
        let log = StatusLog(player)

        try await rig.harness.activate(id: "ReelsInSlotPreview")
        let showing = try #require(rig.surface.player)
        #expect(showing.handedOverIndex == 0, "the open carries the preview's handover")
        try await rig.harness.waitUntil("the player's page joined the handover", timeout: 10) {
            !rig.surface.handoverPending
        }
        try await rig.harness.settle(0.5)

        #expect(rig.pool.heldPlayer(for: key) === player, "the page plays the player the preview held")
        #expect(!log.everPaused, "the player was never paused on the way: \(log.statuses)")
        #expect(player.positionMs >= before, "the playhead was kept: \(before) -> \(player.positionMs)")
        #expect(player.isPlaying)
    }

    // Fails if a metered network still plays the preview (the `metered` arm of the preview's rule, D6): the poster only, and
    // no player is borrowed for it.
    @Test("on a metered network the inSlot preview borrows no player")
    func meteredNetworkBorrowsNoPlayer() async throws {
        let (rig, _) = try await start(style: "inSlot", metered: true)
        defer { rig.end() }

        try await rig.harness.settle(1.5)

        #expect(rig.pool.heldPlayer(for: rig.key(0)) == nil)
        #expect(rig.harness.element(id: "ReelsInSlotPreview") != nil, "the preview itself is on screen")
    }
}
}
