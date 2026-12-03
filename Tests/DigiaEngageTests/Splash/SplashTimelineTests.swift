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
}
