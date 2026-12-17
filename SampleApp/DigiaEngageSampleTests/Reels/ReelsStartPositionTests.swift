import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
@Suite("Reels start positions", .serialized, .tags(.component, .media))
@MainActor
struct ReelsStartPositionTests {
    private func positions(_ rig: ReelsInlineHostedRig, _ index: Int, for seconds: Double) async -> [Int64] {
        var out: [Int64] = []
        let start = Date()
        while Date().timeIntervalSince(start) < seconds {
            out.append(rig.player(index)?.positionMs ?? -1)
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return out
    }

    // Fails if a page borrows with no start of its own (`ReelsVideoPage` `startMs`): reel 0 would resume where its idle
    // tile's parked player stopped (~5 s) instead of 0 (P4i-r1-01).
    @Test("an idle tile that played earlier opens its reel from 0")
    func idleTileThatPlayedOpensFromZero() async throws {
        let rig = try await ReelsInlineHostedRig(style: "canvas")
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.wait("tile 0 plays") { (rig.player(0)?.positionMs ?? 0) > 500 }
        let first = try #require(rig.player(0).flatMap(rig.layerFrame(of:)))
        try await rig.wait("tile 1 has the turn", timeout: 15) { (rig.player(1)?.positionMs ?? 0) > 400 }
        try TouchSynthesizer.tap(at: CGPoint(x: first.midX, y: first.midY), in: rig.window)
        _ = try #require(rig.surface.player, "the tap opened the player")
        let trace = await positions(rig, 0, for: 1.5)
        let firstSeen = trace.first { $0 >= 0 } ?? -1
        #expect(firstSeen < 1_000, "reel 0 starts at 0: first position seen \(firstSeen)")
    }

    // Fails for the same reason on a reopen: the closed player's parked player keeps its playhead (P4i-r1-01).
    @Test("a reopen on the same reel starts it from 0")
    func reopenStartsFromZero() async throws {
        let rig = try await ReelsInlineHostedRig(style: "canvasButton")
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.harness.settle(1.0)
        try await rig.harness.tap(id: "watch_reel_3")
        let firstOpen = try #require(rig.surface.player)
        try await rig.wait("reel 3 plays", timeout: 10) { (rig.player(2)?.positionMs ?? 0) > 3_000 }
        rig.surface.closePlayer(token: firstOpen.token, reason: .userClose)
        try await rig.harness.settle(0.8)
        try await rig.harness.tap(id: "watch_reel_3")
        _ = try #require(rig.surface.player)
        let trace = await positions(rig, 2, for: 1.5)
        let firstSeen = trace.first { $0 >= 0 } ?? -1
        #expect(firstSeen < 1_000, "reel 3 starts at 0 on a reopen: first position seen \(firstSeen)")
    }

    // Fails if the tile that is handing its player over still acts on a window end: a one-reel rail repeats its window, and
    // tapped just before it ends the tile is still mounted while the handover is pending (join + 0.5 s fade), so its driver
    // would seek the shared player back to 0 under the open player (P4i-r1-02).
    @Test("a one-reel rail tapped near its window end keeps the page's playhead")
    func oneReelRailNearWindowEnd() async throws {
        let rig = try await ReelsInlineHostedRig(style: "canvas", count: 1)
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.wait("tile 0 plays") { (rig.player(0)?.positionMs ?? 0) > 500 }
        let first = try #require(rig.player(0).flatMap(rig.layerFrame(of:)))
        try await rig.wait("tile 0 near its window end", timeout: 10) {
            let p = rig.player(0)?.positionMs ?? 0
            return p >= 4_650 && p < 4_900
        }
        let before = rig.player(0)?.positionMs ?? -1
        try TouchSynthesizer.tap(at: CGPoint(x: first.midX, y: first.midY), in: rig.window)
        _ = try #require(rig.surface.player)
        let trace = await positions(rig, 0, for: 1.5)
        let drops = zip(trace, trace.dropFirst()).filter { $0.1 >= 0 && $0.0 - $0.1 > 1_000 }
        #expect(drops.isEmpty, "the page's playhead never jumps back: \(drops)")
    }
}
}
