import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// A reel restarts at 0 on every return within a showing (D24-1, reverses D21b), like a story: real pager, plan, pool and players over a
/// local movie (12.6 s). A swipe back lands at 0 whether the reel's player stayed in the pool (a neighbour) or the pool took it and a
/// new one is borrowed, and no frame of the place it was left at shows on the way. A new showing starting at 0 is
/// `ReelsStartPositionTests.reopenStartsFromZero`.
@Suite("Reels return restarts", .serialized, .tags(.component, .media))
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

    // Fails if the page stops seeking its held player back to 0 when it stops being the settled one (`ReelsVideoPage` `onChange(of:
    // isSettled)`): the neighbour hold keeps the playhead, so the swipe back would show the frame of the place the reel was left at
    // (the player's position says it: it stays near 3 s while away) and play on from there. Also fails if the reel loses its first
    // frame on the way (a loss event, or its layer no longer ready for display): the poster would come back over a reel that drew.
    @Test("a swipe away and back restarts the reel the pool still holds at 0: it is at 0 while away and no old position shows on the return")
    func pooledReelRestarts() async throws {
        let rig = try ReelsHostedRig(count: 3, posterUrl: try poster(), recordsPage: true)
        defer { rig.tearDown() }
        try await playPastThreeSeconds(rig)
        try #require(await rig.wait { rig.player(1) != nil }, "reel 1's player is held as the neighbour")
        let held = try #require(rig.player(0))
        let lossesBefore = rig.pageEvents.filter { $0.page == 0 && !$0.shown }.count

        try await go(rig, to: 1, up: true)
        try #require(rig.player(0) === held, "reel 0 keeps its player as the neighbour")
        try #require(await rig.wait(3) { held.positionMs < 200 }, "reel 0 went back to 0 once it stopped being the page: \(held.positionMs)")
        await rig.pause(1.0)
        #expect(held.isPlaying == false, "reel 0 is paused while away")
        #expect(held.positionMs < 200, "and stays at 0, with nothing of its old place to show: \(held.positionMs)")

        try swipe(rig, up: false)
        var highest: Int64 = 0
        var layerLost = false
        let swipeBack = Date().addingTimeInterval(1.0)
        while Date() < swipeBack {
            highest = max(highest, rig.player(0)?.positionMs ?? 0)
            if rig.layer(of: 0)?.isReadyForDisplay == false { layerLost = true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try #require(await settled(rig, at: 0))
        #expect(highest < 1_500, "the reel never showed its old place (3 s+) on the way back: the highest position seen was \(highest)")
        #expect(!layerLost, "its layer stayed ready for display: nothing to cover with the poster")
        #expect(rig.pageEvents.filter { $0.page == 0 && !$0.shown }.count == lossesBefore, "reel 0 never reported its frame lost")
        #expect(held.isPlaying, "and it plays on, from the start")
    }

    // Fails if the reel a pool took comes back anywhere but 0 (`ReelsVideoPage` `startMs` 0 for a page that borrows anew, the engine's
    // first-frame hold for that seek): the new player is given a parked one that still carries the place it was left at, so a
    // missing seek, or a poster dropped before it landed, shows the old frame. Reel 0 is three pages away, so only the poster stood in.
    @Test("a reel whose player the pool took restarts at 0 when it is swiped back to, with no old position shown")
    func evictedReelRestarts() async throws {
        let rig = try ReelsHostedRig(count: 6, posterUrl: try poster(), recordsPage: true)
        defer { rig.tearDown() }
        try await playPastThreeSeconds(rig)
        let before = try #require(rig.player(0))
        let leftAt = before.positionMs
        try #require(leftAt > 2_800)

        for page in 1 ... 3 {
            try #require(await rig.wait { rig.player(page) != nil }, "reel \(page)'s player is held before the swipe")
            try await go(rig, to: page, up: true)
            await rig.pause(0.6)
        }
        try #require(await rig.wait(10) { rig.player(0) == nil }, "the pool took reel 0's player")
        for page in stride(from: 2, through: 1, by: -1) { try await go(rig, to: page, up: false) }
        try swipe(rig, up: false)
        // From the swipe until half a second after the reel rests on screen: every position its player shows in that time.
        var highest: Int64 = 0
        var restedAt: Date?
        let end = Date().addingTimeInterval(8)
        while Date() < end {
            highest = max(highest, rig.player(0)?.positionMs ?? 0)
            if restedAt == nil, !rig.pagerIsMoving, rig.pager.map({ Int(($0.contentOffset.y / $0.bounds.height).rounded()) }) == 0 { restedAt = Date() }
            if let restedAt, Date().timeIntervalSince(restedAt) > 0.5 { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try #require(restedAt != nil, "it came to rest on reel 0")
        try #require(await rig.wait(12) { (rig.player(0)?.positionMs ?? 0) > 300 }, "reel 0 plays again")
        #expect(highest < 1_200, "it starts again from 0 and never showed the place it was left at (\(leftAt)): the highest was \(highest)")
    }

    // Fails if a reel that ended under `advance` is not sent back to 0 on its leave (`ReelsVideoPage` seek of the held player): a swipe back
    // would show the last frame, or end again at once.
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

    /// The pool takes every player back (memory pressure, a decoder reclaimed): the settled page is told, shows its poster and holds no player.
    private func losePlayers(_ rig: ReelsHostedRig, page: Int = 0) async throws {
        MediaServices.current.videoPool.debugEvictAll()
        try #require(await rig.wait { rig.player(page) == nil }, "reel \(page) lost its player")
    }

    /// The playhead page 0's poll last reported.
    private func lastPolled(_ rig: ReelsHostedRig) -> Int64 { rig.progress.last { $0.page == 0 }?.position ?? 0 }

    // Fails if the settled page stops starting its new player where its last poll saw the old one (`ReelsVideoPage` `lostAtMs` into
    // `reelsPageStartMs`): a reel that lost its player while the person watched it would restart at 0 when it plays again (D24
    // decision a). The tap borrows again, as on a phone; the highest and lowest places seen after it say it carried on.
    @Test("a settled reel that loses its player starts again where it was, not at 0")
    func settledLossResumes() async throws {
        let rig = try ReelsHostedRig(count: 3, posterUrl: try poster(), recordsPage: true)
        defer { rig.tearDown() }
        try await playPastThreeSeconds(rig)
        try await losePlayers(rig)
        let leftAt = lastPolled(rig)
        try #require(leftAt > 2_800)

        try TouchSynthesizer.tap(at: CGPoint(x: rig.size.width / 2, y: rig.size.height / 2), in: rig.window)
        try #require(await rig.wait { rig.player(0)?.isPlaying == true }, "the tap borrows a player again and plays")
        var lowest = Int64.max
        let end = Date().addingTimeInterval(1.0)
        while Date() < end {
            if let position = rig.player(0)?.positionMs, position > 0 { lowest = min(lowest, position) }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(lowest >= leftAt - 400, "it carries on from where it was (\(leftAt)): the lowest place seen was \(lowest)")
    }

    // Fails if the place a loss saved outlives the visit (`ReelsVideoPage` clears `lostAtMs` when the page stops being the settled one): a
    // swipe away and back would resume at the old place after a loss instead of restarting at 0 (D24-1: a return restarts, the loss rule
    // is for the reel the person stays on).
    @Test("a reel that lost its player and is swiped away from and back to restarts at 0")
    func returnAfterLossRestarts() async throws {
        let rig = try ReelsHostedRig(count: 3, posterUrl: try poster(), recordsPage: true)
        defer { rig.tearDown() }
        try await playPastThreeSeconds(rig)
        try await losePlayers(rig)
        try #require(lastPolled(rig) > 2_800)

        try await go(rig, to: 1, up: true)
        await rig.pause(0.5)
        try swipe(rig, up: false)
        var lowest = Int64.max
        let end = Date().addingTimeInterval(2.5)
        while Date() < end {
            if let position = rig.player(0)?.positionMs, position > 0 { lowest = min(lowest, position) }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try #require(await settled(rig, at: 0))
        #expect(rig.player(0) != nil, "reel 0 has a player again")
        #expect(lowest < 1_000, "it restarted at 0 and never began at the place it lost its player at: the first place seen was \(lowest)")
    }

    // Fails if a reel the person paused loses the place it was paused at when its player is taken (the poll reads once on a pause):
    // the next play would start at 0.
    @Test("a tap-paused reel that loses its player plays on from the place it was paused at")
    func tapPausedLossResumes() async throws {
        let rig = try ReelsHostedRig(count: 3, posterUrl: try poster(), recordsPage: true)
        defer { rig.tearDown() }
        try await playPastThreeSeconds(rig)
        let centre = CGPoint(x: rig.size.width / 2, y: rig.size.height / 2)
        try TouchSynthesizer.tap(at: centre, in: rig.window)
        let held = try #require(rig.player(0))
        try #require(await rig.wait { !held.isPlaying }, "the tap paused it")
        await rig.pause(0.4)
        let pausedAt = lastPolled(rig)
        try #require(pausedAt > 2_800)
        try await losePlayers(rig)

        try TouchSynthesizer.tap(at: centre, in: rig.window)
        try #require(await rig.wait { rig.player(0) != nil }, "the tap borrows a player again")
        try TouchSynthesizer.tap(at: centre, in: rig.window)
        try #require(await rig.wait { rig.player(0)?.isPlaying == true }, "and the next tap plays it")
        #expect((rig.player(0)?.positionMs ?? 0) >= pausedAt - 400, "from where it was paused (\(pausedAt)), not at 0: \(rig.player(0)?.positionMs ?? -1)")
    }

    // Fails if a tap pause and its resume restart the reel (the leave seek must run for a swipe away only, not for a pause): the same
    // reel resumes where the tap stopped it, it was never left.
    @Test("a tap pause and a second tap resume the same reel where it stopped")
    func tapPauseKeepsItsPlace() async throws {
        let rig = try ReelsHostedRig(count: 3, recordsPage: true)
        defer { rig.tearDown() }
        try await playPastThreeSeconds(rig)
        let held = try #require(rig.player(0))
        let centre = CGPoint(x: rig.size.width / 2, y: rig.size.height / 2)
        try TouchSynthesizer.tap(at: centre, in: rig.window)
        try #require(await rig.wait { !held.isPlaying }, "the tap paused it")
        let pausedAt = held.positionMs
        #expect(pausedAt > 2_800)
        await rig.pause(0.5)
        try TouchSynthesizer.tap(at: centre, in: rig.window)
        try #require(await rig.wait { held.isPlaying }, "the second tap resumed it")
        await rig.pause(0.4)
        #expect(held.positionMs >= pausedAt, "it carries on from where the tap stopped it: \(pausedAt) then \(held.positionMs)")
    }
}
}
