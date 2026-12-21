import Testing

@testable import DigiaEngage

/// The swipe hint for loop reels (D23): when it is due (``reelsPeekDue``), the showing's own state in the session, and how a video's
/// loop is read from its playhead (``ReelsLoopWatch``). Twin of Android's `ReelsPeekTest`.
@MainActor
@Suite("Reels swipe hint", .tags(.unit))
struct ReelsPeekTests {
    /// Everything that lets the hint show; each test turns one thing off.
    private func due(
        loopsAtEnd: Bool = true, hasNext: Bool = true, nextReady: Bool = true, firstLoop: Bool = true, moved: Bool = false,
        playing: Bool = true, atRest: Bool = true, reduceMotion: Bool = false
    ) -> ReelsPeek? {
        reelsPeekDue(
            loopsAtEnd: loopsAtEnd, hasNext: hasNext, nextReady: nextReady, firstLoop: firstLoop, moved: moved, playing: playing,
            atRest: atRest, reduceMotion: reduceMotion)
    }

    // Fails if `reelsPeekDue` stops returning `.slide` for the plain case, or `.chevron` under Reduce Motion.
    @Test("a loop reel with a ready next reel slides, and under Reduce Motion shows the chevron")
    func slideOrChevron() {
        #expect(due() == .slide)
        #expect(due(reduceMotion: true) == .chevron)
    }

    // Fails if the `loopsAtEnd` term leaves the guard: an `advance` campaign would show a hint nobody asked for.
    @Test("an advance campaign has no hint")
    func advanceCampaignNone() { #expect(due(loopsAtEnd: false) == nil) }

    // Fails if the `hasNext` or the `nextReady` term leaves the guard: the last reel would peek at nothing, and an evicted neighbour
    // would show a blank.
    @Test("no next reel, or one with no frame to show, gives no hint")
    func noNextNoFrame() {
        #expect(due(hasNext: false) == nil)
        #expect(due(nextReady: false) == nil)
    }

    // D24-r1-18. Fails if the `nextReady` term guards the chevron too: under Reduce Motion the chevron draws over the page itself, as on
    // Android, and only the slide needs a neighbour that has drawn.
    @Test("Reduce Motion shows the chevron even when the next reel has not drawn; the slide still needs it")
    func chevronIgnoresReadiness() {
        #expect(due(nextReady: false, reduceMotion: true) == .chevron)
        #expect(due(nextReady: false, reduceMotion: false) == nil)
        #expect(due(hasNext: false, nextReady: false, reduceMotion: true) == nil)
    }

    // Fails if the `firstLoop` term leaves the guard: every loop of the reel would peek.
    @Test("only the first loop of the showing")
    func firstLoopOnly() { #expect(due(firstLoop: false) == nil) }

    // Fails if the `moved` term leaves the guard: a person who has swiped would be hinted how to swipe.
    @Test("never after a swipe or an advance")
    func notAfterMove() { #expect(due(moved: true) == nil) }

    // Fails if the `playing` term leaves the guard: a paused, held, scrubbed, covered or backgrounded reel (or a slot without the turn)
    // would peek.
    @Test("a page that does not play (paused, held, scrubbed, covered, slot without the turn) gives no hint")
    func notWhilePlaying() { #expect(due(playing: false) == nil) }

    // Fails if the `atRest` term leaves the guard: a hint would start under a finger, a fling or a slide.
    @Test("a pager that is being dragged or is moving gives no hint")
    func notWhileMoving() { #expect(due(atRest: false) == nil) }

    // Fails if `settle` stops marking the showing as moved (a swipe or an advance), or `noteDragged` stops doing so.
    @Test("a settle on another page and a drag both end the showing's hint; a settle on the same page does not")
    func sessionMoved() {
        let s = ReelsSession(count: 3, startIndex: 0, config: ReelsPlayerConfig(startMuted: true, endBehavior: .loop))
        #expect(!s.moved)
        s.settle(0)
        #expect(!s.moved)
        s.settle(1)
        #expect(s.moved)
        let dragged = ReelsSession(count: 3, startIndex: 0, config: ReelsPlayerConfig(startMuted: true, endBehavior: .loop))
        dragged.noteDragged()
        #expect(dragged.moved)
    }

    // Fails if `loopEnded` stops counting, so a second loop (or a first one skipped by a pause) is taken for the first.
    @Test("only the first loop end of a showing is the first")
    func firstLoopCounted() {
        let s = ReelsSession(count: 3, startIndex: 0, config: ReelsPlayerConfig(startMuted: true, endBehavior: .loop))
        #expect(s.loopEnded())
        #expect(!s.loopEnded())
        #expect(!s.loopEnded())
    }

    // Fails if `loopsAtEnd` stops following `endBehavior`, or `hasNext` the last reel.
    @Test("the session knows loop from advance and the last reel from the rest")
    func sessionLoopsAndNext() {
        let loop = ReelsSession(count: 2, startIndex: 0, config: ReelsPlayerConfig(startMuted: true, endBehavior: .loop))
        let advance = ReelsSession(count: 2, startIndex: 0, config: ReelsPlayerConfig(startMuted: true, endBehavior: .advance))
        #expect(loop.loopsAtEnd && loop.hasNext)
        #expect(!advance.loopsAtEnd)
        loop.settle(1)
        #expect(!loop.hasNext)
    }

    // Fails if `wrapped` stops requiring a read near the end before the restart, or a half-length drop.
    @Test("a playhead that leaves the end and restarts is a wrap; a restart from the middle or a scrub back is not")
    func wrapRule() {
        var watch = ReelsLoopWatch()
        let w1 = watch.wrapped(positionMs: 1_000, durationMs: 4_000)
        #expect(!w1)
        let w2 = watch.wrapped(positionMs: 3_900, durationMs: 4_000)
        #expect(!w2)
        let w3 = watch.wrapped(positionMs: 100, durationMs: 4_000)
        #expect(w3)
        // The last read may be up to a tenth of the video short of its end (a file that ends before its metadata, a delayed poll).
        var tenth = ReelsLoopWatch()
        _ = tenth.wrapped(positionMs: 3_650, durationMs: 4_000)
        let w8 = tenth.wrapped(positionMs: 0, durationMs: 4_000)
        #expect(w8)
        var farther = ReelsLoopWatch()
        _ = farther.wrapped(positionMs: 3_500, durationMs: 4_000)
        let w9 = farther.wrapped(positionMs: 0, durationMs: 4_000)
        #expect(!w9)
        // From the middle back to the start: no loop.
        var middle = ReelsLoopWatch()
        _ = middle.wrapped(positionMs: 2_500, durationMs: 4_000)
        let w4 = middle.wrapped(positionMs: 0, durationMs: 4_000)
        #expect(!w4)
        // Near the end but only a small step back (a scrub a little back): no loop.
        var small = ReelsLoopWatch()
        _ = small.wrapped(positionMs: 3_900, durationMs: 4_000)
        let w5 = small.wrapped(positionMs: 3_000, durationMs: 4_000)
        #expect(!w5)
    }

    // Fails if `seeked` stops swallowing the next read: a scrub from the end to the start would count as the loop.
    @Test("a seek between two reads is not a loop, and an unknown duration never wraps")
    func wrapSeekAndUnknownDuration() {
        var watch = ReelsLoopWatch()
        _ = watch.wrapped(positionMs: 3_900, durationMs: 4_000)
        watch.seeked()
        let w6 = watch.wrapped(positionMs: 0, durationMs: 4_000)
        #expect(!w6)
        var unknown = ReelsLoopWatch()
        _ = unknown.wrapped(positionMs: 3_900, durationMs: nil)
        let w7 = unknown.wrapped(positionMs: 0, durationMs: nil)
        #expect(!w7)
    }

    // Fails if the way out stops reaching exactly the peak at `reelsPeekOutDuration`, or the way back stops being the damped spring: it must
    // cross rest once to the opposite side by about e^(-pi z / sqrt(1 - z^2)) (a quarter of the distance at z = 0.4), settle on 0 and end.
    @Test("the hint goes out to the peak, springs back past rest a little and settles on rest")
    func peekCurve() {
        #expect(reelsPeekFraction(elapsed: 0).fraction == 0)
        #expect(abs(reelsPeekFraction(elapsed: reelsPeekOutDuration - 0.0001).fraction - 1) < 0.01)
        var low = 0.0
        var lowAt = 0.0
        var step = 0.0
        var done = false
        var last = 1.0
        while step < 2 {
            step += 0.004
            let value = reelsPeekFraction(elapsed: reelsPeekOutDuration + step)
            if value.fraction < low { low = value.fraction; lowAt = step }
            last = value.fraction
            if value.done { done = true; break }
        }
        #expect(low < -0.2 && low > -0.3, "the first overshoot: \(low)")
        #expect(abs(lowAt - 0.242) < 0.03, "at half the damped period: \(lowAt)")
        #expect(done && abs(last) < 0.01, "it ends at rest: \(last), done \(done), after \(step)")
        #expect(step <= reelsPeekBounceMaxDuration + 0.01)
    }
}
