import Testing

@testable import DigiaEngage

/// The rules of the per-visit accumulator and of the showing's totals (reels plan §2.4, I9; port of Android
/// `ReelsShowingStatsTest`): what counts as watch time, a loop, a rebuffer and a click, and when `first_frame_ms` and
/// `failure_kind` go out. Pure state over a fake clock; each test names the line of ``ReelsShowingStats`` whose change fails it.
@MainActor
@Suite("Reels showing stats", .tags(.unit))
final class ReelsShowingStatsTests {
    private var now: Int64 = 0
    private var sent: [EngageAnalyticsEvent] = []

    private func stats(startMuted: Bool = true, shown: Bool = true) -> ReelsShowingStats {
        let s = ReelsShowingStats(
            displayStyle: "reels_direct", itemTotal: 3,
            reelIdOf: { (0...2).contains($0) ? "r\($0)" : nil }, startMuted: startMuted,
            clock: { [unowned self] in now }, send: { [unowned self] in sent.append($0) })
        s.opened()
        if shown { s.markShown() }
        return s
    }

    private func at(_ ms: Int64) { now = ms }

    /// Reel `page` becomes the page, draws its first frame 120 ms after the open, and plays: what a page does.
    private func play(_ s: ReelsShowingStats, _ page: Int) {
        s.onVisit(page)
        s.onFirstFrame(page, uptimeMs: 120)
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
        at(500); s.onFirstFrame(0, uptimeMs: 500)  // 500 ms of spinner: not watching yet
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
    // reports a loop or a rebuffer: the image numbers are the same rules over the same hooks (D17).
    @Test("an image visit reads max percent 100, no loops and no rebuffers")
    func imageNumbers() {
        let s = stats()
        at(0); s.onVisit(0); s.onFirstFrame(0, uptimeMs: 30); s.onPlayingChanged(0, playing: true)
        s.onFirstFrame(0, uptimeMs: 4_000)  // an image page reports it drawn again every time it comes back
        for step in stride(from: Int64(0), through: 3_000, by: 100) { s.onProgress(0, positionMs: step, durationMs: 3_000) }
        at(2_900); s.onPlayingChanged(0, playing: false)  // the gate drops it part-way through the move
        s.onVisit(1)

        let d = dismissals[0]
        #expect(d.maxPercent == 100)
        #expect(d.loops == 0)
        #expect(d.rebufferCount == 0)
        #expect(d.watchMs == 2_900)
        #expect(d.firstFrameMs == 30, "the first draw is the one that counts, not a re-report")
    }

    // Fails if a visit starts from the counters of the one before (the per-visit rule, O7): the second visit of reel 0 has its own
    // watch time and loops, and no first_frame_ms again.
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
        #expect(first.firstFrameMs == 120)
        #expect(middle.watchMs == 0, "reel 1 was never playing")
        #expect(second.watchMs == 2_000, "only the second visit's 2 s")
        #expect(second.loops == 0)
        #expect(second.firstFrameMs == nil)
    }

    // Fails if first_frame_ms or failure_kind go out on every dismissal instead of once per reel per showing, or are lost when the
    // value is only known after the first visit ended: the reel is left before its frame, then draws as a neighbour.
    @Test("first frame ms and failure kind go out once, on the first dismissal after they are known")
    func onceFields() {
        let s = stats()
        s.onVisit(0)  // reel 0 is left with no frame yet
        s.onVisit(1)
        s.onFirstFrame(0, uptimeMs: 900)  // reel 0 draws behind the page
        s.onFailed(1, kind: "http_4xx")
        s.onVisit(0)
        s.onVisit(1)  // reel 0's second visit; reel 1 failed during its first
        s.onVisit(0)
        s.onVisit(2)

        let seen = dismissals.map { "\($0.reelId ?? "-"):\($0.firstFrameMs.map(String.init) ?? "-"):\($0.failureKind ?? "-")" }
        #expect(seen == ["r0:-:-", "r1:-:http_4xx", "r0:900:-", "r1:-:-", "r0:-:-"])
    }

    // Fails if a failure with no value (the engine gives none for a decoder-busy) is sent as an empty kind.
    @Test("a failure with no kind sends no failure kind")
    func failureWithoutKind() {
        let s = stats()
        s.onVisit(0); s.onFailed(0, kind: nil); s.onVisit(1)

        #expect(dismissals.first?.failureKind == nil)
    }

    // Fails if a stall counts while paused, before the first frame, or right after a seek (the seek trap), or if a stall that goes
    // on counts again when reported twice: only a stall that starts while the reel plays counts.
    @Test("rebuffers count the stalls of a playing reel, not those of a seek, a pause or the start")
    func rebuffers() {
        let s = stats()
        at(0); s.onVisit(0); s.onPlayingChanged(0, playing: true)
        s.onStall(0, stalled: true); s.onStall(0, stalled: false)  // before the first frame: startup, not a rebuffer
        at(100); s.onFirstFrame(0, uptimeMs: 100)
        at(5_000); s.onStall(0, stalled: true); s.onStall(0, stalled: true); s.onStall(0, stalled: false)  // one
        at(6_000); s.onSeek(0)
        at(6_500); s.onStall(0, stalled: true); s.onStall(0, stalled: false)  // the seek's own buffering
        at(9_000); s.onPlayingChanged(0, playing: false)
        s.onStall(0, stalled: true); s.onStall(0, stalled: false)  // buffering while paused
        at(9_500); s.onPlayingChanged(0, playing: true)
        at(20_000); s.onStall(0, stalled: true); s.onStall(0, stalled: false)  // two
        s.onVisit(1)

        #expect(dismissals.first?.rebufferCount == 2)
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
    // (D16a-r2-06), and no player open is counted.
    @Test("a slot showing starts muted whatever the campaign says and counts no open")
    func slotShowing() {
        let s = ReelsShowingStats(
            displayStyle: "reels_in_slot", itemTotal: 3, reelIdOf: { "r\($0)" }, startMuted: false,
            clock: { [unowned self] in now }, send: { [unowned self] in sent.append($0) })
        s.slotShown()
        s.markShown()
        s.onVisit(0)
        s.onVisit(1)

        #expect(dismissals.first?.muted == true)
        #expect(s.finish()?.opens == 0)
    }

    // Fails if reels_watched counts visits instead of distinct reels, if total_watch_ms is not the sum of the visits, or if opens
    // does not count every open of the showing (a player closed and opened again).
    @Test("the totals are distinct viewed reels, the sum of the visits and every open")
    func totals() {
        let s = stats()
        at(0); play(s, 0); s.onViewed(0)
        at(2_000); s.onVisit(1); s.onFirstFrame(1, uptimeMs: 50); s.onPlayingChanged(1, playing: true); s.onViewed(1)
        at(3_000); s.onVisit(0); s.onViewed(0)  // reel 0 again: still one reel
        at(4_000); s.playerClosed()
        s.opened()
        at(5_000); s.onVisit(2); s.onFirstFrame(2, uptimeMs: 40); s.onPlayingChanged(2, playing: true)  // never viewed
        at(5_500)

        let totals = s.finish()

        #expect(totals?.reelsWatched == 2)
        #expect(totals?.opens == 2)
        let summed: Int64 = 2_000 + 1_000 + 1_000 + 500
        #expect(totals?.totalWatchMs == summed)
        #expect(viewed.count == 3, "one Step Viewed per visit")
    }

    // Fails if a visit sends Step Viewed twice, or for a reel whose frame is not on screen (a reel that never drew, or lost its
    // frame), or from a page that is not the visit's.
    @Test("step viewed goes once per visit and only with a frame on screen")
    func stepViewed() {
        let s = stats()
        s.onVisit(0)
        s.onViewed(0)  // no frame yet
        s.onFirstFrame(0, uptimeMs: 10)
        s.onViewed(1)  // not the visit's page
        s.onViewed(0); s.onViewed(0)
        s.onFrameLost(0)
        s.onVisit(1)

        #expect(viewed.count == 1)
        #expect(viewed.first?.reelId == "r0")
        #expect(viewed.first?.itemIndex == 1, "item_index is 1-based, as stories")
        #expect(viewed.first?.itemTotal == 3)
    }

    // Fails if a reel that never drew (failed or left) sends a Step Viewed, or a failed one loses its Step Dismissed with the kind.
    @Test("a reel that never drew sends Step Dismissed with its failure kind and no Step Viewed")
    func neverDrew() {
        let s = stats()
        s.onVisit(0); s.onFailed(0, kind: "http_4xx"); s.onViewed(0); s.onVisit(1)

        #expect(viewed.isEmpty)
        #expect(dismissals.first?.failureKind == "http_4xx")
        #expect(dismissals.first?.watchMs == 0)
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
        s.onVisit(1); s.onFirstFrame(1, uptimeMs: 5); s.onPlayingChanged(1, playing: true); s.onViewed(1)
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
