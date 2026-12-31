import Foundation

/// How near the end of a reel the last read before a wrap must be for the wrap to count as a loop. A restart from the middle
/// (a remount, a recovery after a failure) is no loop.
let reelsLoopEndToleranceMs: Int64 = 200

/// What the player tells whoever keeps the numbers of a showing (reels plan I9; Android `ReelsPlayerObserver`). Every `page` is
/// the reel's index in the showing's list. The player calls these on the main actor; each has a no-op default, so a player
/// with no observer (the pager's tests) needs none.
///
/// iOS has no "playing changed" callback of the engine's: ``onPlayingChanged(_:_:)`` is the page's own `playingNow` (the play
/// gate, which includes the anchor term of R47 and its hysteresis), so a pause, a hold, a scrub, the background, a cover and a
/// drag past the point where the next reel takes over all say no. It may toggle often; the accumulator tolerates that.
@MainActor
protocol ReelsPlayerObserver: AnyObject {
    /// `page` became the reel on screen (the open's start page too): the visit of the reel before it ends.
    func onVisit(_ page: Int)
    /// `page`'s video drew its first frame (an image page: the picture drew). That is its `Step Viewed` when it is the visit's
    /// page (D19). An image page reports it again every time it comes back on screen.
    func onFirstFrame(_ page: Int)
    /// The person LANDED on `page` (it is the settled page) while it is in its final failed state (D29): "Video unavailable" /
    /// "Image unavailable", or a link the session knows fails. It counts toward Completed, never as a `Step Viewed`. A retrying
    /// state is no final one, and a reel that fails off-screen is reported only once the person lands on it.
    func onFailedLanded(_ page: Int)
    /// `page` has no frame on screen any more (its player went, or the page unmounted).
    func onFrameLost(_ page: Int)
    /// Whether `page` is playing now.
    func onPlayingChanged(_ page: Int, playing: Bool)
    /// The playhead of `page` was moved by the person (a scrub): neither a loop nor watch time. Sent before the player's own seek.
    func onSeek(_ page: Int)
    /// Playhead and length of `page` (see ``ReelsPageCallbacks/onProgress``).
    func onProgress(_ page: Int, positionMs: Int64, durationMs: Int64?)
    /// The showing's mute: its initial value and every change the person makes.
    func onMuted(_ muted: Bool)
}

extension ReelsPlayerObserver {
    func onVisit(_ page: Int) {}
    func onFirstFrame(_ page: Int) {}
    func onFrameLost(_ page: Int) {}
    func onFailedLanded(_ page: Int) {}
    func onPlayingChanged(_ page: Int, playing: Bool) {}
    func onSeek(_ page: Int) {}
    func onProgress(_ page: Int, positionMs: Int64, durationMs: Int64?) {}
    func onMuted(_ muted: Bool) {}
}

/// The first action of a tap that is not navigation, which is the click, or nil when the tap only navigates and so is not a click
/// (O10): `next`, `previous` and `dismiss` (every alias parses to `.dismiss`) are navigation.
func firstReelsClickAction(_ actions: [EngageAction]) -> EngageAction? {
    actions.first { action in
        switch action {
        case .next, .previous, .dismiss: false
        default: true
        }
    }
}

/// What a showing hands to `Experience Dismissed`: the sum of its visits' `watch_ms` (D19).
struct ReelsShowingTotals: Equatable {
    let engagedMs: Int64
}

/// The numbers of one showing of a reels entry, kept across every open and close of its player (reels plan §2.4, I9; Android
/// `ReelsShowingStats`): the per-visit accumulator of the visited reel and the totals of the showing. Pure state over an
/// injected `clock` (milliseconds), so the rules are testable without a screen; events leave through `send`.
///
/// **One visit** is the time between a reel becoming the page and the person leaving it (a swipe, `next`/`previous`, the close).
/// `Step Viewed` goes out when the visit's reel has a frame on screen (its first frame: D19 dropped the 1 s rule), once per visit;
/// `Step Dismissed` carries that visit's own `watch_ms`, `max_percent` and `loops`, and the mute at its end. A reel that never drew
/// sends its `Step Dismissed` and no `Step Viewed`.
///
/// **Completed:** once per showing, when every reel has had a `Step Viewed` at least once, in any order (D19), or was landed on
/// in its final failed state (D29: a broken reel never blocks it; it sends no `Step Viewed`); `onCompleted` runs
/// with it, where the surface feeds the frequency's "stop after completed". `time_to_complete_ms` starts at the later of the
/// first time the player is in use and the showing's `Experience Viewed` (``markShown()``): a floating or canvas entry's first
/// tap that opens the player (``opened()``; not its impression, so the wait before the tap is not counted), a `direct` player's
/// first draw (its display), and an in-slot entry's first activation (``slotActive()``: at least half exposed, uncovered, started,
/// holding the turn), not its first composition. Closing and opening again keeps the first use, so the time the player sits
/// closed between opens counts. A guard: an in-slot `Step Viewed` needs the slot active, so a Completed always follows an
/// activation; if that ever changes, the clock falls back to the later of the first composition and `markShown`.
///
/// **Watch time** runs only while the reel is playing (not held by a tap, a long press or a scrub, not in the background, not
/// covered, not a page the pager is leaving) and its first frame is on screen.
///
/// **`max_percent`** of a visit is the furthest point the reel's playhead reached in the visit; every visit starts at 0 (a return
/// to a reel restarts it, D24-1), so it is the furthest point reached since the reel started. It is a position, not a time watched
/// (`watch_ms` is that); a scrub back does not lower it, and an unknown length omits it.
///
/// **A loop** is the playhead wrapping from the end
/// back to the start while the reel plays: a drop of at least half the length with no seek, from a read within
/// ``reelsLoopEndToleranceMs`` of the end, so a backward scrub and a restart from the middle are no loop; a wrap sets `max_percent`
/// to 100.
///
/// An image reel reports through the same hooks (its picture drawing is the first frame, its timer is the playhead), so its
/// numbers are the same rules: `max_percent` 100 once the duration has elapsed, `loops` 0.
///
/// Events sent before ``markShown()`` (a `direct` player the renderer has not composed yet) wait for it and are dropped when the
/// showing ends first: nothing of a showing that never displayed reaches analytics.
///
/// Nothing here traps: an unknown length omits `max_percent`, an unknown reel id omits `reel_id`.
@MainActor
final class ReelsShowingStats: ReelsPlayerObserver {
    private final class Visit {
        let page: Int
        var watchingSince: Int64?
        var playing = false
        var frameOn = false
        var viewed = false
        var watchMs: Int64 = 0
        var maxPercent: Int?
        var lastPositionMs: Int64?
        var loops = 0
        var seekPending = false

        init(page: Int) { self.page = page }
    }

    private let displayStyle: String
    private let itemTotal: Int
    private let reelIdOf: (Int) -> String?
    private let startMuted: Bool
    private let clock: () -> Int64
    private let send: (EngageAnalyticsEvent) -> Void
    private let onCompleted: () -> Void

    private var shown = false
    private var shownAt: Int64?
    private var firstInUseAt: Int64?
    private var clockStartedByOpen = false
    private var slotComposedAt: Int64?
    private var held: [() -> Void] = []
    private var open = false
    private var slotOwner: Int?
    private var visit: Visit?
    private var muted: Bool
    private var totalWatchMs: Int64 = 0
    private var cepClicked = false
    private var completed = false

    private var viewedReels: Set<Int> = []
    /// The reels the person landed on in their final failed state in this showing (D29).
    private var failedLanded: Set<Int> = []
    private var framesOn: Set<Int> = []
    private var playingPages: Set<Int> = []

    init(
        displayStyle: String, itemTotal: Int, reelIdOf: @escaping (Int) -> String?, startMuted: Bool,
        clock: @escaping () -> Int64, send: @escaping (EngageAnalyticsEvent) -> Void, onCompleted: @escaping () -> Void = {}
    ) {
        self.displayStyle = displayStyle
        self.itemTotal = itemTotal
        self.reelIdOf = reelIdOf
        self.startMuted = startMuted
        self.clock = clock
        self.send = send
        self.onCompleted = onCompleted
        muted = startMuted
    }

    /// The showing was displayed: what waited goes out now.
    func markShown() {
        guard !shown else { return }
        shown = true
        shownAt = clock()
        let waiting = held
        held.removeAll()
        waiting.forEach { $0() }
    }

    /// A player open of the showing begins.
    func opened() {
        clockStartedByOpen = firstInUseAt == nil
        if firstInUseAt == nil { firstInUseAt = clock() }
        open = true
        muted = startMuted
    }

    /// The layer refused to present the player of the open that just began: no player was in use, so a clock that open started
    /// is forgotten (a clock an earlier open started stays).
    func openRefused() {
        if clockStartedByOpen { firstInUseAt = nil }
        clockStartedByOpen = false
    }

    /// An `inSlot` player is on screen (D16): the showing's numbers run as for an open, but it is no player open. It does not
    /// start the `time_to_complete_ms` clock (``slotActive()`` does): the composition is only the clock's fallback. A slot starts
    /// muted whatever the campaign's `startMuted` says.
    ///
    /// `owner` names the slot player instance showing. A visit still open for a different owner is that owner's, whose slot was
    /// torn down and put back (a new player): it ends here, so the new player's visit is its own (O50).
    func slotShown(owner: Int) {
        if slotComposedAt == nil { slotComposedAt = clock() }
        if open, let current = slotOwner, current != owner { playerClosed() }
        slotOwner = owner
        guard !open else { return }
        open = true
        muted = true
    }

    /// Whether slot player `owner` holds the visit now: only its callbacks count (``ReelsSlotObserver``).
    func isSlotOwner(_ owner: Int) -> Bool { slotOwner == owner }

    /// The slot player `owner` was torn down for real (its view and state are gone): its visit ends now, not with the entry.
    /// A no-op when another player has taken the visit over, or the visit ended already.
    func slotTornDown(owner: Int) {
        guard slotOwner == owner else { return }
        slotOwner = nil
        playerClosed()
    }

    /// The `inSlot` player became active for the first time (see ``slotShown(owner:)``): the `time_to_complete_ms` clock starts.
    func slotActive() {
        if firstInUseAt == nil { firstInUseAt = clock() }
    }

    /// The player closed: the visit in progress ends. The showing goes on (the entry may open it again).
    func playerClosed() {
        guard open else { return }
        endVisit()
        open = false
        framesOn.removeAll()
        playingPages.removeAll()
    }

    /// The showing ends: the visit ends and the totals are final. Nil when the showing never displayed.
    func finish() -> ReelsShowingTotals? {
        playerClosed()
        guard shown else {
            held.removeAll()
            return nil
        }
        return ReelsShowingTotals(engagedMs: totalWatchMs)
    }

    /// Whether the CEP's "clicked" is still to be marked: the first primary tap of the showing, once.
    func claimCepClick() -> Bool {
        defer { cepClicked = true }
        return !cepClicked
    }

    private func emit(_ event: EngageAnalyticsEvent) {
        emit { [send] in send(event) }
    }

    private func emit(_ action: @escaping () -> Void) {
        if shown { action() } else { held.append(action) }
    }

    // MARK: The player's hooks

    func onVisit(_ page: Int) {
        guard open, visit?.page != page else { return }
        endVisit()
        let next = Visit(page: page)
        next.playing = playingPages.contains(page)
        next.frameOn = framesOn.contains(page)
        visit = next
        refreshWatching(next, now: clock())
        // A neighbour that drew before it became the page is viewed as the visit begins.
        if next.frameOn { markViewed(next) }
    }

    func onFirstFrame(_ page: Int) {
        guard open else { return }
        framesOn.insert(page)
        if let current = visit, current.page == page {
            current.frameOn = true
            refreshWatching(current, now: clock())
            markViewed(current)
        }
    }

    func onFailedLanded(_ page: Int) {
        guard open, (0..<itemTotal).contains(page) else { return }
        failedLanded.insert(page)
        completeIfAllSeen()
    }

    func onFrameLost(_ page: Int) {
        framesOn.remove(page)
        if let current = visit, current.page == page {
            current.frameOn = false
            // The next player's first read is no continuation of the last one: a reel lost in its last stretch is no loop.
            current.lastPositionMs = nil
            refreshWatching(current, now: clock())
        }
    }

    func onPlayingChanged(_ page: Int, playing: Bool) {
        guard open else { return }
        if playing { playingPages.insert(page) } else { playingPages.remove(page) }
        if let current = visit, current.page == page {
            current.playing = playing
            refreshWatching(current, now: clock())
        }
    }

    func onSeek(_ page: Int) {
        guard open, let current = visit, current.page == page else { return }
        current.seekPending = true
    }

    func onProgress(_ page: Int, positionMs: Int64, durationMs: Int64?) {
        guard open, let current = visit, current.page == page else { return }
        if let length = durationMs, length > 0 {
            // In Double: a huge media time would overflow the multiplication.
            let percent = DigiaSafe.int(Double(min(max(positionMs, 0), length)) * 100 / Double(length)) ?? 0
            current.maxPercent = max(current.maxPercent ?? 0, percent)
            // A wrap: the playhead leaves the end and restarts with no seek. A restart from the middle (a remount, a recovery
            // after a failure) is no loop, and the poll never reads the very end, so a wrap is a full watch.
            if !current.seekPending, let last = current.lastPositionMs, last - positionMs >= length / 2,
                last >= length - reelsLoopEndToleranceMs
            {
                current.loops += 1
                current.maxPercent = 100
            }
        }
        current.seekPending = false
        current.lastPositionMs = positionMs
    }

    func onMuted(_ muted: Bool) {
        self.muted = muted
    }

    // MARK: Clicks

    /// The `Step Clicked` of a tap on an overlay or chrome element of reel `page`, `action` being the first action that is not
    /// navigation (already resolved), or no event when the tap only navigates. Returns whether it was a click.
    @discardableResult
    func click(
        page: Int, elementId: String?, ctaLabel: String?, isPrimary: Bool, action: EngageAction?, actionType: String?,
        actionUrl: String?
    ) -> Bool {
        guard open, action != nil else { return false }
        emit(
            ReelsEvent.StepClicked(
                displayStyle: displayStyle, itemIndex: page + 1, reelId: reelIdOf(page), elementId: elementId,
                ctaLabel: ctaLabel, actionType: actionType, actionUrl: actionUrl, ctaRole: isPrimary ? "primary" : "secondary"))
        return true
    }

    // MARK: Internals

    private func refreshWatching(_ visit: Visit, now: Int64) {
        let should = visit.playing && visit.frameOn
        if should, visit.watchingSince == nil {
            visit.watchingSince = now
        } else if !should, let since = visit.watchingSince {
            visit.watchMs += max(now - since, 0)
            visit.watchingSince = nil
        }
    }

    private func endVisit() {
        guard let ended = visit else { return }
        visit = nil
        ended.playing = false
        refreshWatching(ended, now: clock())
        totalWatchMs += ended.watchMs
        let page = ended.page
        emit(
            ReelsEvent.StepDismissed(
                displayStyle: displayStyle, itemIndex: page + 1, reelId: reelIdOf(page), watchMs: ended.watchMs,
                maxPercent: ended.maxPercent, loops: ended.loops, muted: muted))
    }

    /// The visit's reel has a frame on screen: its `Step Viewed`, once per visit; and the showing's `Completed` when this was the
    /// last reel not yet viewed.
    private func markViewed(_ visit: Visit) {
        guard !visit.viewed else { return }
        visit.viewed = true
        let page = visit.page
        viewedReels.insert(page)
        emit(ReelsEvent.StepViewed(displayStyle: displayStyle, itemIndex: page + 1, itemTotal: itemTotal, reelId: reelIdOf(page)))
        completeIfAllSeen()
    }

    /// Every reel has been seen (drew, or was landed on failed): the showing's `Completed`, once.
    private func completeIfAllSeen() {
        if !completed, itemTotal > 0, viewedReels.union(failedLanded).count >= itemTotal {
            completed = true
            emit { [self] in
                let now = clock()
                let startedAt = max(firstInUseAt ?? slotComposedAt ?? now, shownAt ?? now)
                send(ReelsEvent.Completed(displayStyle: displayStyle, itemTotal: itemTotal, timeToCompleteMs: max(now - startedAt, 0)))
                onCompleted()
            }
        }
    }
}
