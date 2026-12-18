import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// A reel resumes where the person left it (D21b): real pager, plan, pool and players over a local movie (12.6 s). A swipe back
/// lands at the playhead the reel was left at, whether its player stayed in the pool (a neighbour) or the pool took it and a new
/// one is borrowed; a reel that ended under `advance` starts again; a `loop` reel keeps its place. A new showing starting at 0 is
/// `ReelsStartPositionTests.reopenStartsFromZero`.
@Suite("Reels resume", .serialized, .tags(.component, .media))
@MainActor
struct ReelsResumeHostedTests {
    private func swipe(_ rig: ReelsHostedRig, up: Bool) throws {
        try TouchSynthesizer.drag(
            from: CGPoint(x: rig.size.width / 2, y: rig.size.height * (up ? 0.7 : 0.3)),
            by: CGVector(dx: 0, dy: (up ? -1 : 1) * rig.size.height * 0.5), in: rig.window, duration: 0.3)
    }

    private func settled(_ rig: ReelsHostedRig, at page: Int) async -> Bool {
        await rig.wait(10) {
            guard let pager = rig.pager, pager.bounds.height > 0, !rig.pagerIsMoving else { return false }
            return Int((pager.contentOffset.y / pager.bounds.height).rounded()) == page
        }
    }

    private func go(_ rig: ReelsHostedRig, to page: Int, up: Bool) async throws {
        try swipe(rig, up: up)
        try #require(await settled(rig, at: page), "rests on reel \(page)")
    }

    private func poster() throws -> String {
        let workspace = try #require(FixtureLoader.workspaceURL())
        return workspace.appendingPathComponent("testkit/mock-server/assets/strawberry.jpg").absoluteString
    }

    /// Reel 0 has played past 3 s on screen.
    private func playPastThreeSeconds(_ rig: ReelsHostedRig) async throws {
        try #require(await rig.waitPlaying())
        try #require(await rig.wait(12) { (rig.player(0)?.positionMs ?? 0) > 3_000 }, "reel 0 plays past 3 s")
    }

    // Fails if the page seeks its held player back to 0 when it stops being the settled one (`ReelsVideoPage` `onChange(of:
    // isSettled)`, the old restart-at-0 rule), or lets it play on while away: the swipe back would land at 0, or the reel
    // would have moved on while off screen. Also fails if the reel loses its first frame on the way (a first-frame loss event
    // for it, or its layer no longer ready for display): the poster would come back over a reel that already drew.
    @Test("a swipe away and back resumes the reel the pool still holds where it was, paused while away, with its frame kept")
    func pooledReelResumes() async throws {
        let rig = try ReelsHostedRig(count: 3, posterUrl: try poster(), recordsPage: true)
        defer { rig.tearDown() }
        try await playPastThreeSeconds(rig)
        try #require(await rig.wait { rig.player(1) != nil }, "reel 1's player is held as the neighbour")
        let held = try #require(rig.player(0))
        let lossesBefore = rig.pageEvents.filter { $0.page == 0 && !$0.shown }.count

        try await go(rig, to: 1, up: true)
        let away = held.positionMs
        try #require(rig.player(0) === held, "reel 0 keeps its player as the neighbour")
        await rig.pause(1.0)
        #expect(held.isPlaying == false, "reel 0 is paused while away")
        #expect(abs(held.positionMs - away) < 150, "and stays where it was: \(away) then \(held.positionMs)")
        #expect(away > 2_800, "it was left past 3 s, not at 0: \(away)")

        try swipe(rig, up: false)
        var lowest = Int64.max
        var layerLost = false
        let end = Date().addingTimeInterval(2.5)
        while Date() < end {
            if let position = rig.player(0)?.positionMs { lowest = min(lowest, position) }
            if rig.layer(of: 0)?.isReadyForDisplay == false { layerLost = true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(lowest >= away - 300, "the reel never went back toward 0: the lowest position seen was \(lowest), it was left at \(away)")
        #expect(!layerLost, "its layer stayed ready for display: nothing to cover with the poster")
        #expect(rig.pageEvents.filter { $0.page == 0 && !$0.shown }.count == lossesBefore, "reel 0 never reported its frame lost")
        #expect(held.isPlaying, "and it plays on")
        #expect(held.positionMs > away, "from where it was")
    }

    // Fails if the position of a reel the pool took is not remembered per reel index (`ReelsSession.positions`,
    // `ReelsVideoPage` `onLeaving`) or the new player is not given it (`startMs` from `rememberedMs`): reel 0 would come back
    // at 0, as it did when every borrow started there. Reel 0 is three pages away, so only the poster stood in for it.
    @Test("a reel whose player the pool took resumes at its remembered position when it is swiped back to")
    func evictedReelResumes() async throws {
        let rig = try ReelsHostedRig(count: 6, posterUrl: try poster(), recordsPage: true)
        defer { rig.tearDown() }
        try await playPastThreeSeconds(rig)
        let before = try #require(rig.player(0))
        let leftAt = before.positionMs

        for page in 1 ... 3 {
            try #require(await rig.wait { rig.player(page) != nil }, "reel \(page)'s player is held before the swipe")
            try await go(rig, to: page, up: true)
            await rig.pause(0.6)
        }
        try #require(await rig.wait(10) { rig.player(0) == nil }, "the pool took reel 0's player")
        for page in stride(from: 2, through: 0, by: -1) { try await go(rig, to: page, up: false) }

        try #require(await rig.wait(12) { (rig.player(0)?.positionMs ?? 0) > 500 }, "reel 0 plays again")
        let now = try #require(rig.player(0)?.positionMs)
        #expect(now >= leftAt - 300, "it resumes about where it was left (\(leftAt)), not at 0: \(now)")
        #expect(now < leftAt + 5_000)
    }

    // Fails if a reel that ended under `advance` resumes at its end instead of starting again (`reelsResumeMs`, the
    // session's `reelEnded`, the page's seek of a held player that ended): a swipe back would show the last frame, or end again at once.
    @Test("a reel that ended under advance starts again at 0 on a swipe back")
    func endedAdvanceReelStartsAgain() async throws {
        var config = ReelsPlayerConfig()
        config.endBehavior = .advance
        let rig = try ReelsHostedRig(count: 3, config: config, recordsPage: true)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        try #require(await rig.wait { rig.player(1) != nil })
        let held = try #require(rig.player(0))
        let duration = try #require(held.durationMs)
        held.seek(toMillis: duration - 800)
        try #require(await settled(rig, at: 1), "the ended reel moved on by itself")
        await rig.pause(0.5)

        try swipe(rig, up: false)
        try #require(await settled(rig, at: 0))
        let end = Date().addingTimeInterval(1.5)
        var highest = Int64.min
        while Date() < end {
            if let position = rig.player(0)?.positionMs { highest = max(highest, position) }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(highest < 2_500, "it starts again from 0, not at the end: \(highest)")
    }

    // Fails if a `loop` reel left at its very end is sent back to 0 (`reelsLeave` with `loops: input.loop`, K9): a reel with no loop
    // that was left 100 ms before its end starts again, one that loops keeps the place the loop had reached. The reel is paused, so
    // the leave finds it inside the end tolerance (250 ms); the swipe back would wrap it within 100 ms of playing, so the place is
    // read while it is away.
    @Test("a reel under loop left just before its end keeps its place")
    func loopReelKeepsItsPlace() async throws {
        let rig = try ReelsHostedRig(count: 3, recordsPage: true)
        defer { rig.tearDown() }
        try await playPastThreeSeconds(rig)
        try #require(await rig.wait { rig.player(1) != nil })
        let held = try #require(rig.player(0))
        let duration = try #require(held.durationMs)
        try TouchSynthesizer.tap(at: CGPoint(x: rig.size.width / 2, y: rig.size.height / 2), in: rig.window)
        try #require(await rig.wait { !held.isPlaying }, "the tap paused reel 0")
        held.seek(toMillis: duration - 100)
        await rig.pause(0.4)
        try #require(held.positionMs >= duration - 250, "reel 0 is paused inside the end tolerance: \(held.positionMs) of \(duration)")

        try await go(rig, to: 1, up: true)
        await rig.pause(0.5)
        #expect(held.positionMs >= duration - 400, "it is where the loop left it, not at 0: \(held.positionMs) of \(duration)")
    }
}
}
