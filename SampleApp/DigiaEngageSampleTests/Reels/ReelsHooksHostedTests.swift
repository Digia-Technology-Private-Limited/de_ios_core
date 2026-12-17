import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

extension HostedUITests {
/// What a REAL reels page tells the accumulators (reels plan I9; Android `ReelsPlayerHooksTest` on a real page): over a real
/// local movie, a real pager and the page's own play gate, with a real ``ReelsShowingStats`` behind the observer. The first
/// frame is the reel's `Step Viewed` (D19), a pause is no watch time, and a scrub's seek is reported before the read of the
/// place it lands, so it is no loop.
@Suite("Reels page hooks", .serialized, .tags(.component, .media))
@MainActor
struct ReelsHooksHostedTests {
    /// Forwards everything to the real accumulator and keeps the order the page reported in.
    @MainActor
    private final class Tee: ReelsPlayerObserver {
        let stats: ReelsShowingStats
        var log: [String] = []
        var sent: [EngageAnalyticsEvent] = []

        init(itemTotal: Int = 3) {
            let box = SentBox()
            stats = ReelsShowingStats(
                displayStyle: "reels_direct", itemTotal: itemTotal, reelIdOf: { "r\($0)" }, startMuted: true,
                clock: reelsUptimeMs, send: { box.events.append($0) })
            self.box = box
            stats.opened()
            stats.markShown()
        }

        private let box: SentBox
        var events: [EngageAnalyticsEvent] { box.events }

        func onVisit(_ page: Int) { log.append("visit:\(page)"); stats.onVisit(page) }
        func onFirstFrame(_ page: Int) { log.append("frame:\(page)"); stats.onFirstFrame(page) }
        func onFrameLost(_ page: Int) { log.append("lost:\(page)"); stats.onFrameLost(page) }
        func onPlayingChanged(_ page: Int, playing: Bool) {
            log.append("playing:\(page):\(playing)")
            stats.onPlayingChanged(page, playing: playing)
        }
        func onSeek(_ page: Int) { log.append("seek:\(page)"); stats.onSeek(page) }
        func onProgress(_ page: Int, positionMs: Int64, durationMs: Int64?) {
            log.append("progress:\(page):\(positionMs)")
            stats.onProgress(page, positionMs: positionMs, durationMs: durationMs)
        }
        func onMuted(_ muted: Bool) { stats.onMuted(muted) }
    }

    @MainActor private final class SentBox { var events: [EngageAnalyticsEvent] = [] }

    // Fails if the real page stops reporting its first frame (the reel's Step Viewed, D19: no 1 s wait), stops reporting its play
    // state (a pause would count as watch time), reports a scrub's seek after the read of its landing place (the seek trap: a
    // backward scrub would look like a loop), or the visit is not announced when the player appears.
    @Test("the first frame is the Step Viewed, a pause is no watch time and a scrub's seek comes before its read")
    func realPageHooks() async throws {
        let tee = Tee()
        let rig = try ReelsHostedRig(observer: tee)
        defer { rig.tearDown() }
        let started = Date()
        try #require(await rig.waitPlaying())
        #expect(tee.log.first == "visit:0", "the visit begins when the player appears: \(tee.log.prefix(3))")
        #expect(tee.events.compactMap { $0 as? ReelsEvent.StepViewed }.count == 1, "the first frame is the view, with no wait")
        let player = try #require(rig.player())
        let duration = try #require(player.durationMs)

        let centre = CGPoint(x: rig.size.width / 2, y: rig.size.height / 2)
        try TouchSynthesizer.tap(at: centre, in: rig.window)
        try #require(await rig.wait { !player.isPlaying }, "the tap pauses")
        await rig.pause(0.9)
        try TouchSynthesizer.tap(at: centre, in: rig.window)
        try #require(await rig.wait { player.isPlaying }, "the second tap plays on")
        #expect(tee.log.contains("playing:0:false") && tee.log.last(where: { $0.hasPrefix("playing") }) == "playing:0:true")

        let finger = try TouchSynthesizer.Finger(window: rig.window, start: rig.barPoint(0.2))
        for step in 1 ... 6 {
            try finger.move(to: CGPoint(x: rig.size.width * (0.2 + 0.1 * CGFloat(step)), y: rig.barPoint(0).y))
            await rig.pause(0.1)
        }
        try finger.release()
        let seeks = tee.log.indices.filter { tee.log[$0] == "seek:0" }
        #expect(!seeks.isEmpty, "the scrub reported its seeks")
        for index in seeks {
            #expect(tee.log.indices.contains(index + 1) && tee.log[index + 1].hasPrefix("progress:0:"), "the seek comes right before the read of where it lands")
        }
        tee.stats.onVisit(1)

        let elapsedMs = Int64(Date().timeIntervalSince(started) * 1000)
        let ended = try #require(tee.events.compactMap { $0 as? ReelsEvent.StepDismissed }.first)
        #expect(ended.watchMs > 300, "it played: \(ended.watchMs)")
        #expect(ended.watchMs < elapsedMs - 800, "the 0.9 s pause is no watch time: \(ended.watchMs) of \(elapsedMs)")
        #expect(ended.loops == 0, "a scrub is no loop")
        #expect((ended.maxPercent ?? 0) >= 50 && Double(duration) > 0, "and the scrub's landing place counts for the percent")
    }

    // Fails if an image reel's first draw stops being its Step Viewed (D19), its numbers stop following the video's rules (the
    // timer's elapsed time against its duration is its percent: 100 once it has run out, and no loop), its watch ignores the
    // move at the end (the gate drops it part-way through, R46/R50), or the showing does not complete when its second reel is
    // viewed: two images, the first of 1.5 s advancing to the second, held under a finger for 1.6 s from 0.4 s in (the long press takes hold after about half a second) (the gate
    // drops: that stretch is no watch time).
    @Test("an image visit: Step Viewed on its draw, Step Dismissed at 100 % with no loop, Completed with the last reel")
    func imageVisitOnTheWire() async throws {
        let tee = Tee(itemTotal: 2)
        var config = ReelsPlayerConfig()
        config.endBehavior = .advance
        func image(_ id: String) throws -> Reel {
            let workspace = try #require(FixtureLoader.workspaceURL())
            return Reel(
                id: id, videoUrl: nil, posterUrl: nil, overlay: nil,
                imageUrl: workspace.appendingPathComponent("testkit/mock-server/assets/strawberry.jpg").absoluteString,
                imageDurationMs: 1_500)
        }
        let rig = try ReelsHostedRig(count: 0, config: config, reels: [image("a"), image("b")], observer: tee)
        defer { rig.tearDown() }
        try #require(await rig.wait { tee.events.contains { $0 is ReelsEvent.StepViewed } }, "the first image drew")
        let drew = Date()
        await rig.pause(0.4)
        try TouchSynthesizer.press(at: CGPoint(x: rig.size.width / 2, y: rig.size.height / 2), in: rig.window, for: 1.6)
        try #require(await rig.wait(8) { tee.events.contains { $0 is ReelsEvent.Completed } }, "the second image was viewed")
        let elapsedMs = Int64(Date().timeIntervalSince(drew) * 1000)

        let names = tee.events.map(\.eventName)
        #expect(names == ["Digia Step Viewed", "Digia Step Dismissed", "Digia Step Viewed", "Digia Experience Completed"], "\(names)")
        let ended = try #require(tee.events.compactMap { $0 as? ReelsEvent.StepDismissed }.first)
        #expect(ended.maxPercent == 100 && ended.loops == 0)
        // The 1.5 s the timer ran, and then the first part of the move to the next reel until the gate drops it (R46/R50); the
        // 0.8 s under the finger is out (the page's `onPlayingChanged` reaches the accumulator), which a watch running on until the
        // end of the visit would count.
        #expect(ended.watchMs >= 1_400, "\(ended.watchMs)")
        #expect(ended.watchMs < elapsedMs - 600, "the hold is no watch time: \(ended.watchMs) of \(elapsedMs)")
        #expect(ended.itemIndex == 1 && ended.reelId == "r0")
    }
}
}
