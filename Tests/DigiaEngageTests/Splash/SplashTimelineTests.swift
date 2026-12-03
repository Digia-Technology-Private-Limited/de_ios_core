import Foundation
import Testing

#if canImport(DigiaEngage)
    @testable import DigiaEngage
#endif

/// Guards when the splash leaves and why. The timeline holds times only, so the "clock" is a number.
@Suite("Splash timeline", .tags(.unit, .splash))
struct SplashTimelineTests {
    private func drawn(duration: Int = 1500, at: Int = 100) -> SplashTimeline {
        var t = SplashTimeline(durationMs: duration)
        t.firstDraw(at: at)
        t.reveal(at: at)
        return t
    }

    @Test("with no handoff it leaves at the duration, counted from the first draw")
    func noHandoff() {
        let t = drawn(duration: 2000, at: 300)
        #expect(t.nextDeadline == 2300)
        #expect(t.leaveReason(at: 2299) == nil)
        #expect(t.leaveReason(at: 2300) == .duration)
    }

    @Test("nothing runs before the first draw")
    func nothingBeforeDraw() {
        var t = SplashTimeline(durationMs: 1500)
        t.beginLoading(maxWaitSeconds: 10)
        #expect(t.nextDeadline == nil)
        #expect(t.leaveReason(at: 100_000) == nil)
    }

    @Test("a duration is clamped: 100 acts as 500, 20000 as 10000, a bad one as 1500")
    func durationClamp() {
        // Guards SplashDuration.clamp and the wire reader.
        #expect(SplashDuration.from(NSNumber(value: 100)) == 500)
        #expect(SplashDuration.from(NSNumber(value: 20_000)) == 10_000)
        #expect(SplashDuration.from(nil) == 1500)
        #expect(SplashDuration.from("2000") == 1500)
        #expect(SplashDuration.from(true) == 1500)
        #expect(SplashDuration.from(NSNumber(value: 3000)) == 3000)
    }

    @Test("finish before the duration leaves at the duration")
    func finishEarly() {
        var t = drawn(duration: 1500, at: 0)
        t.beginLoading(maxWaitSeconds: 10)
        t.finish(at: 400)
        #expect(t.nextDeadline == 1500)
        #expect(t.leaveReason(at: 1500) == .duration)
    }

    @Test("finish after the duration and before maxWait leaves at the finish")
    func finishLate() {
        var t = drawn(duration: 1500, at: 0)
        t.beginLoading(maxWaitSeconds: 10)
        #expect(t.nextDeadline == 10_000)
        t.finish(at: 3000)
        #expect(t.nextDeadline == 3000)
        #expect(t.leaveReason(at: 3000) == .appFinished)
    }

    @Test("no finish leaves at max(duration, maxWait) with the reason cap")
    func neverFinishes() {
        var t = drawn(duration: 1500, at: 0)
        t.beginLoading(maxWaitSeconds: 2)
        #expect(t.nextDeadline == 2000)
        #expect(t.leaveReason(at: 1999) == nil)
        #expect(t.leaveReason(at: 2000) == .cap)
    }

    @Test("the default maxWait is 10 s, a larger one acts as 10 s, a negative one as 0")
    func maxWaitClamp() {
        var def = drawn(duration: 1500, at: 0)
        def.beginLoading(maxWaitSeconds: 10)
        #expect(def.nextDeadline == 10_000)
        var big = drawn(duration: 1500, at: 0)
        big.beginLoading(maxWaitSeconds: 30)
        #expect(big.nextDeadline == 10_000)
        var negative = drawn(duration: 1500, at: 0)
        negative.beginLoading(maxWaitSeconds: -5)
        #expect(negative.nextDeadline == 1500)
        #expect(negative.leaveReason(at: 1500) == .duration)
    }

    @Test("a maxWait below the duration leaves at the duration")
    func maxWaitBelowDuration() {
        var t = drawn(duration: 3000, at: 0)
        t.beginLoading(maxWaitSeconds: 1)
        #expect(t.nextDeadline == 3000)
        #expect(t.leaveReason(at: 3000) == .duration)
    }

    @Test("with two calls the lowest maxWait applies")
    func lowestMaxWait() {
        var t = drawn(duration: 1000, at: 0)
        t.beginLoading(maxWaitSeconds: 4)
        t.beginLoading(maxWaitSeconds: 10)
        #expect(t.nextDeadline == 4000)
    }

    @Test("finish before the first draw is remembered")
    func finishBeforeDraw() {
        var t = SplashTimeline(durationMs: 1500)
        t.beginLoading(maxWaitSeconds: 10)
        t.finish(at: 50)
        t.firstDraw(at: 700)
        t.reveal(at: 700)
        #expect(t.nextDeadline == 2200)
        #expect(t.leaveReason(at: 2200) == .duration)
    }

    @Test("finish twice is one finish, and a call after finish does not hold again")
    func finishIdempotent() {
        var t = drawn(duration: 1000, at: 0)
        t.beginLoading(maxWaitSeconds: 10)
        t.finish(at: 2000)
        t.finish(at: 9000)
        t.beginLoading(maxWaitSeconds: 10)
        #expect(t.nextDeadline == 2000)
    }

    @Test("a second first draw does not restart the timers")
    func drawOnce() {
        // Guards the once-only arming: moving the view to another window draws again.
        var t = drawn(duration: 1500, at: 100)
        t.firstDraw(at: 900)
        #expect(t.nextDeadline == 1600)
    }

    @Test("a finish at the same instant as the duration counts as the duration")
    func equalInstant() {
        var t = drawn(duration: 1500, at: 0)
        t.beginLoading(maxWaitSeconds: 10)
        t.finish(at: 1500)
        #expect(t.leaveReason(at: 1500) == .duration)
    }

    @Test("duration counts from the reveal, maxWait from the first draw")
    func revealSplit() {
        // Guards the section 11 split. No handoff: leaves at reveal + duration.
        var t = SplashTimeline(durationMs: 1500)
        t.firstDraw(at: 100)
        #expect(t.nextDeadline == nil)
        t.reveal(at: 700)
        #expect(t.nextDeadline == 2200)
        #expect(t.leaveReason(at: 2200) == .duration)

        // With a handoff that never finishes: the cap is first draw + maxWait, not reveal + maxWait.
        var capped = SplashTimeline(durationMs: 1500)
        capped.beginLoading(maxWaitSeconds: 3)
        capped.firstDraw(at: 0)
        capped.reveal(at: 900)
        #expect(capped.nextDeadline == 3000)
        #expect(capped.leaveReason(at: 3000) == .cap)

        // A maxWait that falls before reveal + duration leaves at reveal + duration.
        var late = SplashTimeline(durationMs: 1500)
        late.beginLoading(maxWaitSeconds: 2)
        late.firstDraw(at: 0)
        late.reveal(at: 900)
        #expect(late.nextDeadline == 2400)
        #expect(late.leaveReason(at: 2400) == .duration)
    }

    @Test("a second reveal does not move the duration")
    func revealOnce() {
        var t = drawn(duration: 1000, at: 0)
        t.reveal(at: 500)
        #expect(t.nextDeadline == 1000)
    }
}

/// Guards when the splash content is revealed.
@Suite("Splash ready gate", .tags(.unit, .splash))
struct SplashReadyGateTests {
    @Test("with no media it reveals on the first draw, and never before it")
    func noMedia() {
        let g = SplashReadyGate()
        #expect(g.revealReason(drawnAt: nil, now: 5000) == nil)
        #expect(g.revealReason(drawnAt: 100, now: 100) == .ready)
    }

    @Test("it waits for every media widget, then reveals as ready")
    func allReady() {
        var g = SplashReadyGate()
        g.register("a")
        g.register("b")
        g.markReady("a")
        #expect(g.revealReason(drawnAt: 0, now: 300) == nil)
        g.markReady("b")
        #expect(g.revealReason(drawnAt: 0, now: 400) == .ready)
    }

    @Test("a widget still pending at 1000 ms from the first draw reveals with reason cap")
    func cap() {
        var g = SplashReadyGate()
        g.register("a")
        #expect(g.revealReason(drawnAt: 200, now: 1199) == nil)
        #expect(g.revealReason(drawnAt: 200, now: 1200) == .cap)
    }

    @Test("a failed widget counts as ready, even when it reports before it registers")
    func failure() {
        var g = SplashReadyGate()
        g.register("a")
        g.markReady("a")
        g.markReady("b")
        g.register("b")
        #expect(g.revealReason(drawnAt: 0, now: 10) == .ready)
    }

    @Test("a widget that registers after the first draw is ignored")
    func lateRegister() {
        var g = SplashReadyGate()
        g.markDrawn()
        g.register("late")
        #expect(g.revealReason(drawnAt: 0, now: 10) == .ready)
    }
}
