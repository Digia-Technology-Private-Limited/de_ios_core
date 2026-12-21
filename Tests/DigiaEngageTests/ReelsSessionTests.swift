import Testing

@testable import DigiaEngage

/// The session's rules (reels plan §6.2, PRD §6): the end of a reel, the last reel, the mute and the bounce. Port of
/// Android `ReelsSessionTest`.
@MainActor
@Suite("Reels session", .tags(.unit))
struct ReelsSessionTests {
    private func session(
        _ endBehavior: ReelsEndBehavior = .advance, startMuted: Bool = true, count: Int = 3, start: Int = 0
    ) -> ReelsSession {
        ReelsSession(count: count, startIndex: start, config: ReelsPlayerConfig(startMuted: startMuted, endBehavior: endBehavior))
    }

    // Fails if `requestMove` or `settle` stop clamping to the last (or first) reel, or the start index stops being clamped.
    @Test("a swipe past the last reel stays, and so does one before the first")
    func theEndsBounce() {
        let s = session(start: 2)
        #expect(!s.requestMove(3))
        #expect(s.moveRequest == nil)
        #expect(!s.settle(7))
        #expect(s.index == 2)
        let first = session(start: 0)
        #expect(!first.requestMove(-1))
        #expect(first.index == 0)
        #expect(session(start: 99).index == 2)
        #expect(session(start: -4).index == 0)
    }

    // Fails if `reelEnded` moves on under `loop`, or stops moving on under `advance`.
    @Test("advance moves on at the end of a reel and loop never does")
    func advanceVersusLoop() {
        let advance = session(.advance)
        #expect(!advance.loops(0))
        advance.reelEnded(0)
        #expect(advance.moveRequest == 1)

        let loop = session(.loop)
        #expect(loop.loops(0))
        loop.reelEnded(0)
        #expect(loop.moveRequest == nil)
    }

    // Fails if the last reel stops looping under `advance` (it would end and wait, or ask for a move past the end).
    @Test("under advance the last reel loops instead of moving on")
    func lastReelLoops() {
        let s = session(.advance, start: 2)
        #expect(s.loops(2))
        s.reelEnded(2)
        #expect(s.moveRequest == nil)
    }

    // Fails if `reelEnded` ignores `failed` (D5: a failed reel is never moved on from by itself), or acts for a reel not on screen.
    @Test("a failed reel never advances, nor does one that is not on screen")
    func failedAndOffscreenNeverAdvance() {
        let s = session(.advance)
        s.reelFailed(0)
        s.reelEnded(0)
        #expect(s.moveRequest == nil)
        s.reelRecovered(0)
        s.reelEnded(1) // a held neighbour ending is not the reel on screen
        #expect(s.moveRequest == nil)
        s.reelEnded(0)
        #expect(s.moveRequest == 1)
    }

    // Fails if the mute is per reel, or survives into a new player open (O21: sticky per player open).
    @Test("a mute chosen on one reel holds on the next and resets for a new open")
    func stickyMute() {
        let s = session(startMuted: true)
        s.chooseMuted(false)
        s.settle(1)
        #expect(!s.muted)
        s.settle(2)
        #expect(!s.muted)
        #expect(session(startMuted: true).muted)
        #expect(!session(startMuted: false).muted)
    }

    // Fails if a page being left (it lost the sound to the next page) mutes the session.
    @Test("only the reel on screen speaks for the mute")
    func onlyTheReelOnScreenMutes() {
        let s = session(startMuted: false)
        s.mutedByOther(1)
        #expect(!s.muted)
        s.mutedByOther(0)
        #expect(s.muted)
    }
}
