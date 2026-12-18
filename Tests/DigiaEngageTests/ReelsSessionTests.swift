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

    // Fails if `reelsResumeMs` stops treating the start as nothing to resume, or the end of a reel that does not loop as "ended"
    // (D21b rule 3): an `advance` reel swiped back to would sit on its last frame, or a `loop` reel would lose its place.
    @Test("a reel resumes where it was left, except at its start, and at its end unless it loops")
    func resumeRule() {
        #expect(reelsResumeMs(positionMs: 4_000, durationMs: 10_000, loops: false) == 4_000)
        #expect(reelsResumeMs(positionMs: 0, durationMs: 10_000, loops: false) == nil, "at its start there is nothing to resume")
        #expect(reelsResumeMs(positionMs: 9_600, durationMs: 10_000, loops: false) == nil, "near its end, with no loop, it is ended")
        #expect(reelsResumeMs(positionMs: 10_000, durationMs: 10_000, loops: false) == nil)
        #expect(reelsResumeMs(positionMs: 9_400, durationMs: 10_000, loops: false) == 9_400, "just before the tolerance it still resumes")
        #expect(reelsResumeMs(positionMs: 9_900, durationMs: 10_000, loops: true) == 9_900, "a loop resumes where the loop left it")
        #expect(reelsResumeMs(positionMs: 4_000, durationMs: nil, loops: false) == 4_000, "an unknown length is never 'ended'")
    }

    // Fails if the session keeps no position per reel index, shares one position between reels, or keeps a position after the
    // reel ended under `advance` (`ReelsSession.reelEnded`) or after an image completed (D21b rules 1, 3, 4).
    @Test("the session remembers each reel's position; an ended advance reel and a completed image start again")
    func positionMemory() {
        let s = session(.advance, count: 4)
        s.remember(0, positionMs: 4_000, durationMs: 10_000, isImage: false)
        s.remember(1, positionMs: 2_500, durationMs: 10_000, isImage: false)
        #expect(s.positions.positionMs(for: 0) == 4_000 && s.positions.positionMs(for: 1) == 2_500)
        #expect(s.positions.positionMs(for: 2) == nil, "a reel never left starts at 0")

        s.reelEnded(1)
        #expect(s.positions.positionMs(for: 1) == nil, "an advance reel that ended starts again")
        #expect(s.positions.positionMs(for: 0) == 4_000)

        s.remember(2, positionMs: 5_000, durationMs: 5_000, isImage: true)
        #expect(s.positions.positionMs(for: 2) == nil, "a completed image starts again")
        s.remember(2, positionMs: 3_000, durationMs: 5_000, isImage: true)
        #expect(s.positions.positionMs(for: 2) == 3_000, "an image's timer resumes")

        s.remember(3, positionMs: 9_900, durationMs: 10_000, isImage: false)
        #expect(s.positions.positionMs(for: 3) == 9_900, "the last reel loops under advance: it resumes where the loop left it")
    }

    // Fails if `endBehavior: loop` clears the position when a reel reports it ended (a loop never does, but a late report must
    // not wipe the place), or an image under `loop` resumes at its end instead of starting again.
    @Test("a reel under loop keeps its place; an image under loop still starts again once complete")
    func loopKeepsItsPlace() {
        let s = session(.loop)
        s.remember(0, positionMs: 9_900, durationMs: 10_000, isImage: false)
        s.reelEnded(0)
        #expect(s.positions.positionMs(for: 0) == 9_900)
        s.remember(1, positionMs: 5_000, durationMs: 5_000, isImage: true)
        #expect(s.positions.positionMs(for: 1) == nil)
    }

    // Fails if a new showing inherits the last one's positions (D21b rule 2): the session is the showing.
    @Test("a new session starts every reel at 0")
    func newSessionStartsOver() {
        let first = session()
        first.remember(0, positionMs: 4_000, durationMs: 10_000, isImage: false)
        #expect(session().positions.positionMs(for: 0) == nil)
    }
}
