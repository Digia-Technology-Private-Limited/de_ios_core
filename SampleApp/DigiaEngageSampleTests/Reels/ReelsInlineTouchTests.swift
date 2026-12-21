import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// The reels inline entries under real touches (reels plan I8): a synthesized touch through `UIApplication.sendEvent` on the
/// real `DigiaSlot`, the real surface, rail and player, over a local movie. A tap on a tile is a SwiftUI tap gesture: only a
/// real touch reaches it (the package bundle has no `UIApplication`).
@Suite("Reels inline touches", .serialized, .tags(.component, .media))
@MainActor
struct ReelsInlineTouchTests {
    /// The centre of tile `index`, from the video layer of tile 0 (the playing one): tile k is k pitches to its right, a
    /// pitch being a tile and the spacing, which scales with the card as the tile does (12 of the card's 200 design points).
    private func tileCentre(_ rig: ReelsInlineHostedRig, _ index: Int) throws -> CGPoint {
        let first = try #require(rig.player(0).flatMap(rig.layerFrame(of:)), "tile 0 has a video layer")
        let pitch = first.width + 12 * first.height / 200
        return CGPoint(x: first.midX + CGFloat(index) * pitch, y: first.midY)
    }

    // Fails if a tap on the playing tile does not hand its player over (`storyRailHandover` in the rail, the handover through
    // `openReelsFromEntry`): the open would carry none, which only the `handedOverIndex` line sees. The other lines state the
    // outcome (the tile's own player, still playing, the playhead kept, the handover let go after the join) and also hold
    // without the handover in this host; the hold itself is pinned by the `HeldPreview` tests in `ReelsEntryTests`.
    @Test("a tap on the rail's playing tile opens its reel on the same player, never paused, playhead kept")
    func tapOnThePlayingTile() async throws {
        let rig = try await ReelsInlineHostedRig(style: "canvas")
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.wait("tile 0 plays") { (rig.player(0)?.positionMs ?? 0) > 1_500 }
        let player = try #require(rig.player(0))
        let before = player.positionMs
        let watch = ReelsPauseWatch(player)

        try TouchSynthesizer.tap(at: try tileCentre(rig, 0), in: rig.window)

        let showing = try #require(rig.surface.player, "the tap opened the player")
        #expect(showing.startIndex == 0)
        #expect(showing.handedOverIndex == 0, "the open carries the tile's handover")
        try await rig.wait("the page joined the handover") { !rig.surface.handoverPending }
        try await rig.harness.settle(0.5)
        #expect(rig.pool.heldPlayer(for: rig.key(0)) === player, "the page plays the tile's own player")
        #expect(!watch.paused, "never paused on the way")
        #expect(player.positionMs >= before, "playhead kept: \(before) -> \(player.positionMs)")
        #expect(player.isPlaying)
    }

    // Fails if a tap on a tile that is not playing hands anything over, or opens another reel than the tile's own (the
    // index the tile reports): tile 1 is the idle one (the tiles take turns), so the open is reel 1 with no handover.
    @Test("a tap on a tile that is not playing opens its own reel with no handover")
    func tapOnAnIdleTile() async throws {
        let rig = try await ReelsInlineHostedRig(style: "canvas")
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.wait("tile 0 plays") { (rig.player(0)?.positionMs ?? 0) > 800 }
        try #require(rig.player(1) == nil, "tile 1 is idle")

        try TouchSynthesizer.tap(at: try tileCentre(rig, 1), in: rig.window)

        let showing = try #require(rig.surface.player, "the tap opened the player")
        #expect(showing.startIndex == 1)
        #expect(showing.handedOverIndex == nil)
        #expect(!rig.surface.handoverPending)
    }

    // Fails if an image reel becomes a video tile (before D17 it read as a video with an empty link: a blank tile and a player
    // borrowed for nothing), or its tile takes a hand-over: it plays nothing, so there is nothing to hand over.
    @Test("a rail with an image reel draws its picture as a tile, and a tap on it opens its reel with no handover")
    func imageTile() async throws {
        let rig = try await ReelsInlineHostedRig(style: "canvas", imageAt: [1])
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.wait("tile 0 plays") { (rig.player(0)?.positionMs ?? 0) > 800 }
        let centre = try tileCentre(rig, 1)
        try await rig.wait("tile 1 shows the picture") {
            let pixel = ReelsPageLayoutTests.pixel(rig.snapshot(), at: centre)
            // Not the dark ground (26, 26, 26) of an empty tile: the picture is there.
            return abs(pixel.r - 26) + abs(pixel.g - 26) + abs(pixel.b - 26) > 90
        }
        #expect(rig.player(1) == nil, "an image tile borrows no player")

        try TouchSynthesizer.tap(at: centre, in: rig.window)

        let showing = try #require(rig.surface.player, "the tap opened the player")
        #expect(showing.startIndex == 1)
        #expect(showing.handedOverIndex == nil)
        #expect(!rig.surface.handoverPending)
    }

    // Fails if a card with the rail off draws the rail anyway (`showRail`), or its `Action.openReels` button does not reach the
    // surface through the card's own tap path: the button opens reel 3 (index 2) with no handover, and nothing was playing.
    @Test("with the rail off, an openReels button on the card opens its reel and no tile plays")
    func buttonOnACardWithTheRailOff() async throws {
        let rig = try await ReelsInlineHostedRig(style: "canvasButton")
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.harness.settle(1.0)
        #expect(rig.player(0) == nil && rig.player(1) == nil, "no rail: no tile plays")

        try await rig.harness.tap(id: "watch_reel_3")

        let showing = try #require(rig.surface.player, "the button opened the player")
        #expect(showing.startIndex == 2)
        #expect(showing.handedOverIndex == nil)
    }
}
}
