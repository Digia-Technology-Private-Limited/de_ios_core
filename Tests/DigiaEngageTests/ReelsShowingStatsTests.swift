import Testing

@testable import DigiaEngage

/// The rules of the per-visit accumulator and of the showing's totals (reels plan §2.4, I9; port of Android
/// `ReelsShowingStatsTest`): what counts as watch time, a loop, a view, the completion and a click. Pure state over a fake clock; each test names the line of ``ReelsShowingStats`` whose change fails it.
@MainActor
@Suite("Reels showing stats", .tags(.unit))
final class ReelsShowingStatsTests {
    private var now: Int64 = 0
    private var sent: [EngageAnalyticsEvent] = []

    private var completions = 0

    private func stats(startMuted: Bool = true, shown: Bool = true, itemTotal: Int = 3) -> ReelsShowingStats {
        let s = ReelsShowingStats(
            displayStyle: "reels_direct", itemTotal: itemTotal,
            reelIdOf: { (0...2).contains($0) ? "r\($0)" : nil }, startMuted: startMuted,
            clock: { [unowned self] in now }, send: { [unowned self] in sent.append($0) },
            onCompleted: { [unowned self] in completions += 1 })
        s.opened()
        if shown { s.markShown() }
        return s
    }

    private func at(_ ms: Int64) { now = ms }

    /// Reel `page` becomes the page, draws its first frame, and plays: what a page does.
    private func play(_ s: ReelsShowingStats, _ page: Int) {
        s.onVisit(page)
        s.onFirstFrame(page)
        s.onPlayingChanged(page, playing: true)
    }

    private var dismissals: [ReelsEvent.StepDismissed] { sent.compactMap { $0 as? ReelsEvent.StepDismissed } }
    private var viewed: [ReelsEvent.StepViewed] { sent.compactMap { $0 as? ReelsEvent.StepViewed } }

    // Fails if a pause, a long press, a scrub, the background or a cover (all `onPlayingChanged(false)`) keep counting as watch
    // time (`refreshWatching`), or time before the first frame does.
    @Test("watch time leaves out paused, backgrounded and scrubbed time and the wait for the first frame")
    func watchTime() {
        let s = stats()
        at(0); s.onVisit(0); s.onPlayingChanged(0, playing: true)
        at(500); s.onFirstFrame(0)  // 500 ms of spinner: not watching yet
        at(2_500); s.onPlayingChanged(0, playing: false)  // 2 000 ms watched, then a tap pauses
        at(9_000); s.onPlayingChanged(0, playing: true)  // 6 500 ms paused
        at(10_000); s.onPlayingChanged(0, playing: false)  // 1 000 ms more, then the app goes to the background
        at(50_000); s.onPlayingChanged(0, playing: true)
        at(50_500); s.onVisit(1)  // 500 ms more

        #expect(dismissals.first?.watchMs == 3_500)
    }

    // Fails if a page that toggles playing on and off many times (the midpoint of a drag, D16i-r2-02) double-counts: only the
    // on stretches add up, and a repeated report of the same state changes nothing.
    @Test("a page that toggles playing over and over adds up only its on stretches")
    func togglingPlaying() {
        let s = stats()
        at(0); play(s, 0)
        at(100); s.onPlayingChanged(0, playing: false); s.onPlayingChanged(0, playing: false)
        at(150); s.onPlayingChanged(0, playing: true); s.onPlayingChanged(0, playing: true)
        at(300); s.onPlayingChanged(0, playing: false)
        at(400); s.onPlayingChanged(0, playing: true)
        at(450); s.onVisit(1)

        let onStretches: Int64 = 100 + 150 + 50
        #expect(dismissals.first?.watchMs == onStretches)
    }

    // Fails if a loop is counted from any backward move of the playhead, or the seek flag is not honoured: a backward scrub is
    // no loop. Wraps count, also two in a row.
    @Test("loops count playhead wraps and not scrubs")
    func loops() {
        let s = stats()
        play(s, 0)
        s.onProgress(0, positionMs: 1_000, durationMs: 10_000)
        s.onProgress(0, positionMs: 9_800, durationMs: 10_000)
        s.onProgress(0, positionMs: 200, durationMs: 10_000)  // wrapped: 1
        s.onProgress(0, positionMs: 9_900, durationMs: 10_000)
        s.onSeek(0); s.onProgress(0, positionMs: 500, durationMs: 10_000)  // a backward scrub from the very end: not a loop (the near-end clause alone would count it)
        s.onProgress(0, positionMs: 700, durationMs: 10_000)
        s.onProgress(0, positionMs: 9_900, durationMs: 10_000)
        s.onProgress(0, positionMs: 100, durationMs: 10_000)  // wrapped: 2
        s.onVisit(1)

        #expect(dismissals.first?.loops == 2)
    }

    // Fails if a playhead that restarts in the middle with no seek (a remount, a recovery) counts as a loop: only a wrap from the
    // end of the reel is one (the 200 ms tolerance of the last read).
    @Test("a restart from the middle with no seek is not a loop")
    func restartFromTheMiddle() {
        let s = stats()
        play(s, 0)
        s.onProgress(0, positionMs: 5_600, durationMs: 8_000)
        s.onProgress(0, positionMs: 0, durationMs: 8_000)
        s.onVisit(1)

        #expect(dismissals.first?.loops == 0)
    }

    // Fails if a visit's loop or max percent carry over from the reel's earlier visit (`Visit` is per visit), in the sequence a
    // return produces (D24-1: every return restarts at 0): a reel left at its very end comes back at 0, so the new visit's first read
    // (40 ms) must not pair with the earlier visit's last read (9 950 ms) as a wrap.
    @Test("a visit of a reel that starts again at 0 is its own: no loop from the earlier visit's last read")
    func startedAgainVisitIsItsOwn() {
        let s = stats()
        play(s, 0)
        s.onProgress(0, positionMs: 9_950, durationMs: 10_000)
        s.onVisit(1)
        s.onProgress(1, positionMs: 1_000, durationMs: 10_000)
        play(s, 0)
        s.onProgress(0, positionMs: 40, durationMs: 10_000)
        s.onProgress(0, positionMs: 1_000, durationMs: 10_000)
        s.onVisit(1)

        #expect(dismissals[0].loops == 0 && dismissals[0].maxPercent == 99)
        #expect(dismissals[2].loops == 0, "the second visit counts no loop")
        #expect(dismissals[2].maxPercent == 10, "its max percent is its own, not the first visit's 99")
    }

    // Fails if the frame lost between two reads stops forgetting the last one (`onFrameLost`): a settled looping reel lost in its last
    // tenth and borrowed again resumes at its place, and a read before the new player's start seek lands (0) must not pair with the
    // old player's last read (9 950) as a wrap (D24-r1-06): a loop and a 100 % that never happened.
    @Test("a reel whose player was lost in its last stretch reads no loop from the next player's first read")
    func lostPlayerIsNoWrap() {
        let s = stats()
        play(s, 0)
        s.onProgress(0, positionMs: 9_950, durationMs: 10_000)
        s.onFrameLost(0)
        s.onFirstFrame(0)
        s.onProgress(0, positionMs: 40, durationMs: 10_000)
        s.onProgress(0, positionMs: 9_900, durationMs: 10_000)
        s.onVisit(1)

        #expect(dismissals.first?.loops == 0)
        #expect(dismissals.first?.maxPercent == 99)
    }

    // Fails if a looping reel watched to its end does not read 100: the poll never reads the last 100 ms before the wrap.
    @Test("a wrap makes the max percent 100")
    func wrapIsAFullWatch() {
        let s = stats()
        play(s, 0)
        s.onProgress(0, positionMs: 0, durationMs: 8_000)
        s.onProgress(0, positionMs: 7_950, durationMs: 8_000)
        s.onProgress(0, positionMs: 50, durationMs: 8_000)
        s.onVisit(1)

        #expect(dismissals.first?.loops == 1)
        #expect(dismissals.first?.maxPercent == 100)
    }

    // Fails if max_percent is the last position instead of the maximum, or is sent when the length is unknown.
    @Test("max percent keeps the maximum and is omitted for an unknown length")
    func maxPercent() {
        let s = stats()
        play(s, 0)
        s.onProgress(0, positionMs: 8_000, durationMs: 10_000)
        s.onSeek(0); s.onProgress(0, positionMs: 1_000, durationMs: 10_000)
        s.onVisit(1)
        s.onProgress(1, positionMs: 3_000, durationMs: nil)
        s.onVisit(2)

        #expect(dismissals[0].maxPercent == 80)
        #expect(dismissals[1].maxPercent == nil)
    }

    // Fails if an image (progress = elapsed of its duration, never a drop) does not read 100 once its duration has elapsed, or
    // reports a loop: the image numbers are the same rules over the same hooks (D17).
    @Test("an image visit reads max percent 100 and no loops")
    func imageNumbers() {
        let s = stats()
        at(0); s.onVisit(0); s.onFirstFrame(0); s.onPlayingChanged(0, playing: true)
        s.onFirstFrame(0)  // an image page reports it drawn again every time it comes back
        for step in stride(from: Int64(0), through: 3_000, by: 100) { s.onProgress(0, positionMs: step, durationMs: 3_000) }
        at(2_900); s.onPlayingChanged(0, playing: false)  // the gate drops it part-way through the move
        s.onVisit(1)

        let d = dismissals[0]
        #expect(d.maxPercent == 100)
        #expect(d.loops == 0)
        #expect(d.watchMs == 2_900)
        #expect(viewed.count == 1, "its first draw is its Step Viewed, a re-report is not another")
    }

    // Fails if a visit starts from the counters of the one before (the per-visit rule, O7): the second visit of reel 0 has its own
    // watch time and loops.
    @Test("every counter starts over with a visit")
    func perVisit() {
        let s = stats()
        at(0); play(s, 0)
        at(3_000); s.onProgress(0, positionMs: 9_900, durationMs: 10_000); s.onProgress(0, positionMs: 100, durationMs: 10_000)
        s.onPlayingChanged(0, playing: false); s.onVisit(1)
        at(4_000); s.onVisit(0)
        s.onPlayingChanged(0, playing: true)
        at(6_000); s.onPlayingChanged(0, playing: false); s.onVisit(1)

        #expect(dismissals.count == 3)
        let (first, middle, second) = (dismissals[0], dismissals[1], dismissals[2])
        #expect(first.watchMs == 3_000)
        #expect(first.loops == 1)
        #expect(middle.watchMs == 0, "reel 1 was never playing")
        #expect(second.watchMs == 2_000, "only the second visit's 2 s")
        #expect(second.loops == 0)
    }

    // Fails if the final mute is not the one at the end of the visit, or a new open does not start from `startMuted`.
    @Test("the mute on a dismissal is the one at the end of the visit")
    func muteAtTheEnd() {
        let s = stats(startMuted: true)
        s.onMuted(true); s.onVisit(0)
        s.onMuted(false)
        s.onVisit(1)

        #expect(dismissals.first?.muted == false)
    }

    // Fails if a slot showing's mute starts from the campaign's `startMuted` (`slotShown`): an `inSlot` player always starts muted
    // (D16a-r2-06).
    @Test("a slot showing starts muted whatever the campaign says")
    func slotShowing() {
        let s = ReelsShowingStats(
            displayStyle: "reels_in_slot", itemTotal: 3, reelIdOf: { "r\($0)" }, startMuted: false,
            clock: { [unowned self] in now }, send: { [unowned self] in sent.append($0) })
        s.slotShown(owner: 1)
        s.markShown()
        s.onVisit(0)
        s.onVisit(1)

        #expect(dismissals.first?.muted == true)
    }

    // Fails if a person's pause counts toward the engaged time or the dwell's watch part (the YAML r23 cannot run on iOS: its stats
    // clock is the wall clock): 1 s playing, 30 s paused, 1 s playing is 2 s watched and engaged, never 32 s.
    @Test("a pause adds nothing to the watch or the engaged time, however long")
    func pauseIsExcluded() {
        let s = stats()
        at(0); play(s, 0)
        at(1_000); s.onPlayingChanged(0, playing: false)  // the tap pauses
        at(31_000); s.onPlayingChanged(0, playing: true)  // 30 s later it resumes
        at(32_000); s.onVisit(1)

        #expect(dismissals.first?.watchMs == 2_000)
        #expect(s.finish()?.engagedMs == 2_000)
    }

    // Fails if engaged_ms is not the sum of the visits' watch time over every open of the showing (a player closed and opened
    // again), or counts a visit more than once.
    @Test("the engaged time is the sum of the visits over every open")
    func engaged() {
        let s = stats()
        at(0); play(s, 0)
        at(2_000); s.onVisit(1); s.onFirstFrame(1); s.onPlayingChanged(1, playing: true)
        at(3_000); s.onVisit(0)  // reel 0 again
        at(4_000); s.playerClosed()
        s.opened()
        at(5_000); s.onVisit(2); s.onFirstFrame(2); s.onPlayingChanged(2, playing: true)
        at(5_500)

        let summed: Int64 = 2_000 + 1_000 + 1_000 + 500
        #expect(s.finish()?.engagedMs == summed)
    }

    // Fails if a visit sends Step Viewed twice, or before the reel has a frame on screen (a reel that never drew), or on a page
    // that is not the visit's, or not at all for a neighbour that drew before it became the page (D19: the first frame is the
    // view, no 1 s rule).
    @Test("step viewed goes on the first frame, once per visit, for the visit's page only")
    func stepViewed() {
        let s = stats()
        s.onVisit(0)
        #expect(viewed.isEmpty, "no frame yet")
        s.onFirstFrame(0)
        #expect(viewed.count == 1, "the first frame is the view")
        s.onFirstFrame(1)  // a neighbour draws behind the page
        s.onFirstFrame(0); s.onFrameLost(0); s.onFirstFrame(0)  // the frame goes and comes back: the same visit
        #expect(viewed.count == 1)
        s.onVisit(1)  // reel 1 drew as a neighbour: viewed as its visit begins
        s.onVisit(0)  // a new visit of reel 0: viewed again

        #expect(viewed.map(\.reelId) == ["r0", "r1", "r0"])
        #expect(viewed.first?.itemIndex == 1, "item_index is 1-based, as stories")
        #expect(viewed.first?.itemTotal == 3)
    }

    // Fails if a reel that never drew (it failed, or was left first) sends a Step Viewed, or loses its Step Dismissed.
    @Test("a reel that never drew sends Step Dismissed and no Step Viewed")
    func neverDrew() {
        let s = stats()
        s.onVisit(0); s.onVisit(1)

        #expect(viewed.isEmpty)
        #expect(dismissals.count == 1)
        #expect(dismissals.first?.watchMs == 0)
    }

    // Fails if Completed goes before the last unseen reel's first Step Viewed, more than once for a showing (a swipe back to a
    // seen reel, a second open), in any order but not for the same reel twice, or does not feed the frequency's completion.
    @Test("completed goes once, with the Step Viewed of the last unseen reel, in any order")
    func completed() {
        let s = stats()
        at(1_000); s.markShown()  // `stats()` marked it shown at 0 already: no change
        at(0); play(s, 2)
        s.onVisit(0); s.onFirstFrame(0)
        s.onVisit(2)  // seen already: not a new reel
        #expect(sent.filter { $0 is ReelsEvent.Completed }.isEmpty, "two of three")
        at(4_000)
        s.onFirstFrame(1); s.onVisit(1)

        let completed = sent.compactMap { $0 as? ReelsEvent.Completed }
        #expect(completed.count == 1)
        #expect(completed.first?.itemTotal == 3)
        #expect(completed.first?.timeToCompleteMs == 4_000, "from the showing's Experience Viewed")
        #expect(sent.last is ReelsEvent.Completed && sent.dropLast().last is ReelsEvent.StepViewed, "right after its Step Viewed")
        #expect(completions == 1)

        s.onVisit(0); s.onVisit(1); s.playerClosed(); s.opened(); play(s, 0); play(s, 1)
        #expect(sent.filter { $0 is ReelsEvent.Completed }.count == 1, "not again after a swipe back or a second open")
        #expect(completions == 1)
    }

    private func completedMs() -> Int64? { sent.compactMap { $0 as? ReelsEvent.Completed }.first?.timeToCompleteMs }

    private func unopened(itemTotal: Int = 2) -> ReelsShowingStats {
        ReelsShowingStats(
            displayStyle: "reels_floating", itemTotal: itemTotal, reelIdOf: { "r\($0)" }, startMuted: true,
            clock: { [unowned self] in now }, send: { [unowned self] in sent.append($0) })
    }

    // Fails if `time_to_complete_ms` starts at the showing's Experience Viewed (`markShown`) instead of the first open of a floating
    // or canvas entry (`opened()` setting `firstInUseAt`), or restarts at a second open: the wait before the first tap, and the
    // time the player sits closed between opens, are not the same thing.
    @Test("a floating showing's completion clock starts at its first open, and a reopen keeps it")
    func floatingClockStartsAtFirstOpen() {
        let s = unopened()
        at(0); s.markShown()
        at(120_000); s.opened(); play(s, 0)
        at(123_000); s.playerClosed()
        at(124_000); s.opened(); play(s, 0)
        at(126_000); s.onVisit(1); s.onFirstFrame(1)
        s.playerClosed()

        #expect(completedMs() == 6_000)
    }

    // Fails if a refused first open keeps the clock it started (`openRefused` not forgetting `firstInUseAt`): the 60 s before the
    // open that did present would be in `time_to_complete_ms`.
    @Test("a refused first open does not start the completion clock")
    func refusedOpenDoesNotStartTheClock() {
        let s = unopened()
        at(0); s.markShown()
        at(1_000); s.opened(); s.openRefused(); s.playerClosed()
        at(61_000); s.opened(); play(s, 0)
        at(67_000); s.onVisit(1); s.onFirstFrame(1)

        #expect(completedMs() == 6_000)
    }

    // Fails if a refused later open forgets the clock an earlier, presented open started (`clockStartedByOpen` not recomputed).
    @Test("a refused reopen keeps the clock of the open that presented")
    func refusedReopenKeepsTheClock() {
        let s = unopened()
        at(0); s.markShown()
        at(1_000); s.opened(); play(s, 0)
        at(2_000); s.playerClosed()
        at(3_000); s.opened(); s.openRefused(); s.playerClosed()
        at(4_000); s.opened(); play(s, 0)
        at(7_000); s.onVisit(1); s.onFirstFrame(1)

        #expect(completedMs() == 6_000)
    }

    // Fails if a slot player's visit is not ended when a NEW player takes the slot (`slotShown(owner:)` closing a visit of another
    // owner): the two visits of reel 0 merge into one Step Dismissed.
    @Test("a new slot player ends the visit of the one it replaced")
    func newSlotOwnerEndsTheOldVisit() {
        let s = unopened()
        at(0); s.markShown(); s.slotShown(owner: 1); s.slotActive(); play(s, 0)
        at(3_000); s.slotShown(owner: 2); play(s, 0)
        at(5_000); s.playerClosed()

        #expect(dismissals.map(\.watchMs) == [3_000, 2_000])
        #expect(viewed.count == 2)
    }

    // Fails if a torn-down slot player does not end its visit (`slotTornDown` closing it).
    @Test("a slot player torn down ends its own visit")
    func slotTornDownEndsTheVisit() {
        let s = unopened()
        at(0); s.markShown(); s.slotShown(owner: 1); play(s, 0)
        at(3_000); s.slotTornDown(owner: 1)

        #expect(dismissals.map(\.watchMs) == [3_000])
    }

    // Fails if the old player's late teardown closes the visit of the player that replaced it (`slotTornDown` not checking the owner).
    @Test("the old slot player's late teardown leaves the new player's visit open")
    func lateTeardownOfTheOldOwnerIsIgnored() {
        let s = unopened()
        at(0); s.markShown(); s.slotShown(owner: 1); play(s, 0)
        at(3_000); s.slotShown(owner: 2); play(s, 0)
        at(4_000); s.slotTornDown(owner: 1)
        at(5_000); s.playerClosed()

        #expect(dismissals.map(\.watchMs) == [3_000, 2_000])
    }

    // Fails if a slot player's callbacks reach the stats while another player owns the visit (`ReelsSlotObserver` forwarding
    // unfiltered): the old player's playhead (90 %) lands in the new owner's Step Dismissed, and its frame loss / pause stops the
    // new owner's watch time.
    @Test("a slot player that does not own the visit reports nothing into it")
    func nonOwnerSlotPlayerIsIgnored() {
        let s = unopened()
        let turn = ReelsSlotTurn()
        let oldSlot = ReelsSlotState(turn: turn)
        let newSlot = ReelsSlotState(turn: turn)
        let old = ReelsSlotObserver(stats: s, slot: oldSlot)
        let new = ReelsSlotObserver(stats: s, slot: newSlot)
        at(0); s.markShown(); s.slotShown(owner: oldSlot.owner)
        old.onVisit(0); old.onFirstFrame(0); old.onPlayingChanged(0, playing: true)
        at(1_000); s.slotShown(owner: newSlot.owner)
        new.onVisit(0); new.onFirstFrame(0); new.onPlayingChanged(0, playing: true)
        at(2_000)
        old.onProgress(0, positionMs: 9_000, durationMs: 10_000)
        old.onFrameLost(0)
        old.onPlayingChanged(0, playing: false)
        new.onProgress(0, positionMs: 1_300, durationMs: 10_000)
        at(4_000); s.playerClosed()

        #expect(dismissals.map(\.watchMs) == [1_000, 3_000])
        #expect(dismissals.map(\.maxPercent) == [nil, 13])
    }

    // Fails if an in-slot showing's clock starts at its composition (`slotShown` setting the clock) rather than its first activation
    // (`slotActive()`).
    @Test("an in-slot completion clock starts at the first activation, not the composition")
    func slotClockStartsAtActivation() {
        let s = unopened()
        at(0); s.slotShown(owner: 1)
        at(10); s.markShown()
        at(90_000); s.slotActive(); play(s, 0)
        at(110_000); s.onVisit(1); s.onFirstFrame(1)

        #expect(completedMs() == 20_000)
    }

    // Fails if a second activation (the slot scrolled away and back) moves the clock (`firstInUseAt == nil` guard).
    @Test("a slot's second activation keeps the first")
    func slotReactivationKeepsFirst() {
        let s = unopened()
        at(0); s.slotShown(owner: 1); s.markShown()
        at(1_000); s.slotActive()
        at(5_000); s.playerClosed()
        at(60_000); s.slotShown(owner: 1); s.slotActive()
        play(s, 0)
        at(61_000); s.onVisit(1); s.onFirstFrame(1)

        #expect(completedMs() == 60_000)
    }

    // Fails if the fallback is not the later of the composition and `markShown`: a slot that never reported active (a guard only) still
    // starts at the later of the two.
    @Test("with no activation the clock falls back to the later of composition and shown")
    func slotClockFallback() {
        let s = unopened()
        at(0); s.markShown()
        at(2_000); s.slotShown(owner: 1)
        play(s, 0)
        at(5_000); s.onVisit(1); s.onFirstFrame(1)

        #expect(completedMs() == 3_000)
    }

    // Fails if a failed first reel, a reel left unseen, or an unviewed reel counts toward Completed, or Completed is sent for a
    // campaign with a reel never viewed.
    @Test("a reel that fails before drawing does not count toward completed")
    func failedReelIsNotViewed() {
        let s = stats(itemTotal: 2)
        s.onVisit(0); s.onFirstFrame(0)
        s.onVisit(1)  // reel 1 never drew (it failed)
        s.onVisit(0)

        #expect(sent.filter { $0 is ReelsEvent.Completed }.isEmpty)
        #expect(completions == 0)
    }

    private var completedEvents: [ReelsEvent.Completed] { sent.compactMap { $0 as? ReelsEvent.Completed } }

    // Fails if a failed reel the person landed on stops counting (`completeIfAllSeen` reading only `viewedReels`), if Completed
    // goes more than once, or if its `item_total` or clock change (D29).
    @Test("D29: landing on all three reels, one of them failed, completes once")
    func failedLandedCompletes() {
        let s = stats(itemTotal: 3)
        at(0); play(s, 0)
        at(1_000); s.onVisit(1); s.onFailedLanded(1)
        #expect(completedEvents.isEmpty, "two of three seen")
        at(3_000); play(s, 2)

        #expect(completedEvents.count == 1)
        #expect(completedEvents.first?.itemTotal == 3)
        #expect(completedEvents.first?.timeToCompleteMs == 3_000, "the same clock: from the showing's Experience Viewed")
        #expect(completions == 1)
        s.onVisit(1); s.onFailedLanded(1); s.onVisit(0)
        #expect(completedEvents.count == 1, "not again")
    }

    // Fails if a reel the person never landed on counts (the failed one is simply never reported).
    @Test("D29: not landing on the failed reel does not complete")
    func neverLandedDoesNotComplete() {
        let s = stats(itemTotal: 3)
        play(s, 0); play(s, 2)
        #expect(completedEvents.isEmpty)
        #expect(completions == 0)
    }

    // Fails if a failure report outside the visit's open player counts, or a page outside the list does.
    @Test("D29: a report while the player is closed, or for a page outside the list, counts for nothing")
    func failedReportNeedsAnOpenPlayerAndARealPage() {
        let s = stats(itemTotal: 2)
        play(s, 0)
        s.onFailedLanded(7)
        s.playerClosed()
        s.onFailedLanded(1)
        #expect(completedEvents.isEmpty)
    }

    // Fails if a failed reel sends a Step Viewed, or loses its Step Dismissed (watch_ms 0, as today).
    @Test("D29: a failed reel sends no Step Viewed, and its Step Dismissed is the unchanged one")
    func failedReelSendsNoStepViewed() {
        let s = stats(itemTotal: 2)
        play(s, 0)
        s.onVisit(1); s.onFailedLanded(1)
        s.playerClosed()

        #expect(viewed.map(\.itemIndex) == [1])
        let failedDismissal = dismissals.first { $0.itemIndex == 2 }
        #expect(failedDismissal?.watchMs == 0)
        #expect(completedEvents.count == 1, "reel 1 drew, reel 2 failed and was landed on")
    }

    // Fails if a one-reel campaign never completes, or Completed waits for the showing to be shown after it is.
    @Test("a showing held until shown completes when it is shown, after its Step Viewed")
    func completedHeldUntilShown() {
        let s = stats(shown: false, itemTotal: 1)
        play(s, 0)
        #expect(sent.isEmpty && completions == 0, "nothing of a showing that has not displayed")
        s.markShown()

        #expect(sent.map(\.eventName) == ["Digia Step Viewed", "Digia Experience Completed"])
        #expect(completions == 1)
    }

    // Fails if events of a showing that never displayed (a `direct` player the renderer never composed) reach analytics, or the
    // events that waited do not follow the showing's own view in the order they happened.
    @Test("what happens before the showing is shown waits for it and is dropped if it never is")
    func heldUntilShown() {
        let gone = stats(shown: false)
        gone.onVisit(0); gone.onVisit(1)
        #expect(sent.isEmpty)
        #expect(gone.finish() == nil, "nothing to report: it never displayed")
        gone.markShown()
        #expect(sent.isEmpty, "what waited was dropped")

        let late = stats(shown: false)
        late.onVisit(0); late.onVisit(1)
        late.markShown()
        late.onVisit(2)
        #expect(dismissals.map(\.reelId) == ["r0", "r1"])
    }

    // Fails if a late callback after the close (a page leaving the screen) starts a visit or counts anything while the player is shut.
    @Test("nothing is counted while the player is closed")
    func closedCountsNothing() {
        let s = stats()
        play(s, 0)
        s.playerClosed()
        sent.removeAll()
        s.onVisit(1); s.onFirstFrame(1); s.onPlayingChanged(1, playing: true)
        s.playerClosed()
        #expect(sent.isEmpty)

        // Nor does it leave a visit behind for the next open to end: the next open's first visit is its own.
        s.opened()
        s.onVisit(2)
        s.playerClosed()
        #expect(dismissals.map(\.reelId) == ["r2"])
    }

    // Fails if the CEP "clicked" can be claimed more than once for a showing (the first primary tap only).
    @Test("the CEP click is claimed once per showing")
    func cepClickOnce() {
        let s = stats()
        #expect(s.claimCepClick())
        #expect(!s.claimCepClick())
    }

    // Fails if a tap whose every step is navigation is read as a click (O10), or a mixed list takes the wrong step: the first one
    // that is not next, previous or dismiss.
    @Test("a tap is a click only through its first non-navigation step")
    func firstClick() {
        let url = EngageAction.openUrl("https://a.test")

        #expect(firstReelsClickAction([]) == nil)
        #expect(firstReelsClickAction([.next, .previous, .dismiss]) == nil)
        #expect(firstReelsClickAction([.dismiss, url, .openUrl("https://b.test")]) == url)
        #expect(firstReelsClickAction([url, .dismiss]) == url)
    }

    // Fails if `click` sends for a navigation-only tap, or reads cta_role from anything but isPrimary.
    @Test("click sends nothing without a click action and the role comes from isPrimary")
    func clicks() {
        let s = stats()
        s.onVisit(1)
        let url = EngageAction.openUrl("u")

        #expect(!s.click(page: 1, elementId: "next_btn", ctaLabel: "Next", isPrimary: true, action: nil, actionType: nil, actionUrl: nil))
        #expect(sent.isEmpty)
        #expect(s.click(page: 1, elementId: "cta", ctaLabel: "Shop", isPrimary: true, action: url, actionType: "url", actionUrl: "u"))
        #expect(s.click(page: 1, elementId: "info", ctaLabel: "More", isPrimary: false, action: url, actionType: "url", actionUrl: "u"))

        let clicks = sent.compactMap { $0 as? ReelsEvent.StepClicked }
        #expect(clicks.map(\.ctaRole) == ["primary", "secondary"])
        #expect(clicks.first?.reelId == "r1")
        #expect(clicks.first?.itemIndex == 2)
    }
}
