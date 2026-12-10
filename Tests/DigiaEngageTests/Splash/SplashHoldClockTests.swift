import Testing

#if canImport(DigiaEngage)
    @testable import DigiaEngage
#endif

/// Guards that time under the splash does not age held signals.
@Suite("Splash hold clock", .tags(.unit, .splash))
struct SplashHoldClockTests {
    @Test("the clock stands still while paused and carries on from there")
    func pausesAndResumes() {
        var real = 1000
        let clock = SplashHoldClock(base: { real })
        #expect(clock.now() == 1000)
        clock.pause()
        real = 13_000
        #expect(clock.now() == 1000, "12 s under the splash do not count")
        clock.resume()
        real = 13_500
        #expect(clock.now() == 1500)
    }

    @Test("pausing twice and resuming twice change nothing")
    func idempotent() {
        var real = 0
        let clock = SplashHoldClock(base: { real })
        clock.pause()
        real = 5000
        clock.pause()
        real = 8000
        clock.resume()
        clock.resume()
        #expect(clock.now() == 0)
    }
}
