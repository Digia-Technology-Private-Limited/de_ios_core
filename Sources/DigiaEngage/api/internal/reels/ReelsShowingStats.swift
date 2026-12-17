import Foundation

/// How long a reel's first frame must have been on screen for the reel to count as viewed (owner, D8).
let reelsViewAfterMs: UInt64 = 1_000

/// A rebuffer that starts this soon after a seek is the seek's own buffering, not a stall of the reel (the seek trap).
let reelsSeekStallGuardMs: Int64 = 2_000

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
    /// `page`'s video drew its first frame (an image page: the picture drew), `uptimeMs` after the open of the player (a slot:
    /// after it first became active). An image page reports it again every time it comes back on screen.
    func onFirstFrame(_ page: Int, uptimeMs: Int64)
    /// `page` has no frame on screen any more (its player went, or the page unmounted).
    func onFrameLost(_ page: Int)
    /// `page`'s first frame has been on screen for ``reelsViewAfterMs``.
    func onViewed(_ page: Int)
    /// `page` failed for good; `kind` is the P5 `failure_kind`, nil when the engine gives none.
    func onFailed(_ page: Int, kind: String?)
    /// Whether `page` is playing now.
    func onPlayingChanged(_ page: Int, playing: Bool)
    /// `page`'s video ran out of data (`stalled`) or got it again.
    func onStall(_ page: Int, stalled: Bool)
    /// The playhead of `page` was moved by the person (a scrub): neither a loop, nor watch time, nor a rebuffer. Sent before the
    /// player's own seek.
    func onSeek(_ page: Int)
    /// Playhead and length of `page` (see ``ReelsPageCallbacks/onProgress``).
    func onProgress(_ page: Int, positionMs: Int64, durationMs: Int64?)
    /// The showing's mute: its initial value and every change the person makes.
    func onMuted(_ muted: Bool)
}

extension ReelsPlayerObserver {
    func onVisit(_ page: Int) {}
    func onFirstFrame(_ page: Int, uptimeMs: Int64) {}
    func onFrameLost(_ page: Int) {}
    func onViewed(_ page: Int) {}
    func onFailed(_ page: Int, kind: String?) {}
    func onPlayingChanged(_ page: Int, playing: Bool) {}
    func onStall(_ page: Int, stalled: Bool) {}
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

/// The counters a showing hands to `Experience Dismissed`.
struct ReelsShowingTotals: Equatable {
    let reelsWatched: Int
    let totalWatchMs: Int64
    let opens: Int
}

/// The numbers of one showing of a reels entry, kept across every open and close of its player (reels plan §2.4, I9; Android
/// `ReelsShowingStats`): the per-visit accumulator of the visited reel and the totals of the showing. Pure state over an
/// injected `clock` (milliseconds), so the rules are testable without a screen; events leave through `send`.
///
/// **One visit** is the time between a reel becoming the page and the person leaving it (a swipe, `next`/`previous`, the close).
/// `Step Dismissed` carries that visit's own `watch_ms`, `max_percent`, `loops` and `rebuffer_count`; `first_frame_ms` and
/// `failure_kind` ride once per reel per showing, on the first `Step Dismissed` after the value is known.
///
/// **Watch time** runs only while the reel is playing (not held by a tap, a long press or a scrub, not in the background, not
/// covered, not a page the pager is leaving) and its first frame is on screen. **A loop** is the playhead wrapping from the end
/// back to the start while the reel plays: a drop of at least half the length with no seek, from a read within
/// ``reelsLoopEndToleranceMs`` of the end, so a backward scrub and a restart from the middle are no loop; a wrap sets `max_percent`
/// to 100. **A rebuffer** is a stall that starts while the reel plays after its first frame, and not within
/// ``reelsSeekStallGuardMs`` of a seek.
///
/// An image reel reports through the same hooks (its picture drawing is the first frame, its timer is the playhead), so its
/// numbers are the same rules: `max_percent` 100 once the duration has elapsed, `loops` 0, `rebuffer_count` 0.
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
        var rebuffers = 0
        var stalled = false
        var lastSeekAt: Int64?
        var seekPending = false

        init(page: Int) { self.page = page }
    }

    private let displayStyle: String
    private let itemTotal: Int
    private let reelIdOf: (Int) -> String?
    private let startMuted: Bool
    private let clock: () -> Int64
    private let send: (EngageAnalyticsEvent) -> Void

    private var shown = false
    private var held: [EngageAnalyticsEvent] = []
    private var open = false
    private var visit: Visit?
    private var muted: Bool
    private var opens = 0
    private var totalWatchMs: Int64 = 0
    private var cepClicked = false

    private var viewedReels: Set<Int> = []
    private var framesOn: Set<Int> = []
    private var playingPages: Set<Int> = []
    private var stalledPages: Set<Int> = []
    private var firstFrameMs: [Int: Int64] = [:]
    private var firstFrameSent: Set<Int> = []
    private var failureKinds: [Int: String] = [:]
    private var failureSent: Set<Int> = []

    init(
        displayStyle: String, itemTotal: Int, reelIdOf: @escaping (Int) -> String?, startMuted: Bool,
        clock: @escaping () -> Int64, send: @escaping (EngageAnalyticsEvent) -> Void
    ) {
        self.displayStyle = displayStyle
        self.itemTotal = itemTotal
        self.reelIdOf = reelIdOf
        self.startMuted = startMuted
        self.clock = clock
        self.send = send
        muted = startMuted
    }

    /// The showing was displayed: what waited goes out now.
    func markShown() {
        guard !shown else { return }
        shown = true
        let waiting = held
        held.removeAll()
        waiting.forEach(send)
    }

    /// A player open of the showing begins.
    func opened() {
        open = true
        opens += 1
        muted = startMuted
    }

    /// An `inSlot` player is on screen (D16): the showing's numbers run as for an open, but it is no player open, so `opens` does
    /// not count it. A slot starts muted whatever the campaign's `startMuted` says.
    func slotShown() {
        guard !open else { return }
        open = true
        muted = true
    }

    /// The open that ``opened()`` counted was refused by the layer: no player ever showed, so it is no open of the showing.
    func openRefused() {
        guard open else { return }
        open = false
        opens = max(opens - 1, 0)
    }

    /// The player closed: the visit in progress ends. The showing goes on (the entry may open it again).
    func playerClosed() {
        guard open else { return }
        endVisit()
        open = false
        framesOn.removeAll()
        playingPages.removeAll()
        stalledPages.removeAll()
    }

    /// The showing ends: the visit ends and the totals are final. Nil when the showing never displayed.
    func finish() -> ReelsShowingTotals? {
        playerClosed()
        guard shown else {
            held.removeAll()
            return nil
        }
        return ReelsShowingTotals(reelsWatched: viewedReels.count, totalWatchMs: totalWatchMs, opens: opens)
    }

    /// Whether the CEP's "clicked" is still to be marked: the first primary tap of the showing, once.
    func claimCepClick() -> Bool {
        defer { cepClicked = true }
        return !cepClicked
    }

    private func emit(_ event: EngageAnalyticsEvent) {
        if shown { send(event) } else { held.append(event) }
    }

    // MARK: The player's hooks

    func onVisit(_ page: Int) {
        guard open, visit?.page != page else { return }
        endVisit()
        let next = Visit(page: page)
        next.playing = playingPages.contains(page)
        next.frameOn = framesOn.contains(page)
        next.stalled = stalledPages.contains(page)
        visit = next
        refreshWatching(next, now: clock())
    }

    func onFirstFrame(_ page: Int, uptimeMs: Int64) {
        guard open else { return }
        framesOn.insert(page)
        if firstFrameMs[page] == nil { firstFrameMs[page] = max(uptimeMs, 0) }
        if let current = visit, current.page == page {
            current.frameOn = true
            refreshWatching(current, now: clock())
        }
    }

    func onFrameLost(_ page: Int) {
        framesOn.remove(page)
        if let current = visit, current.page == page {
            current.frameOn = false
            refreshWatching(current, now: clock())
        }
    }

    func onViewed(_ page: Int) {
        guard open, let current = visit, current.page == page, current.frameOn, !current.viewed else { return }
        current.viewed = true
        viewedReels.insert(page)
        emit(ReelsEvent.StepViewed(displayStyle: displayStyle, itemIndex: page + 1, itemTotal: itemTotal, reelId: reelIdOf(page)))
    }

    func onFailed(_ page: Int, kind: String?) {
        if open, let kind { failureKinds[page] = kind }
    }

    func onPlayingChanged(_ page: Int, playing: Bool) {
        guard open else { return }
        if playing { playingPages.insert(page) } else { playingPages.remove(page) }
        if let current = visit, current.page == page {
            current.playing = playing
            refreshWatching(current, now: clock())
        }
    }

    func onStall(_ page: Int, stalled: Bool) {
        guard open else { return }
        if stalled { stalledPages.insert(page) } else { stalledPages.remove(page) }
        guard let current = visit, current.page == page else { return }
        if stalled, !current.stalled {
            let now = clock()
            let seekedRecently = current.lastSeekAt.map { now - $0 < reelsSeekStallGuardMs } ?? false
            if current.playing, current.frameOn, !seekedRecently { current.rebuffers += 1 }
        }
        current.stalled = stalled
    }

    func onSeek(_ page: Int) {
        guard open, let current = visit, current.page == page else { return }
        current.lastSeekAt = clock()
        current.seekPending = true
    }

    func onProgress(_ page: Int, positionMs: Int64, durationMs: Int64?) {
        guard open, let current = visit, current.page == page else { return }
        if let length = durationMs, length > 0 {
            let percent = Int(min(max(positionMs, 0), length) * 100 / length)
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
        let frameMs = firstFrameMs[page].flatMap { firstFrameSent.insert(page).inserted ? $0 : nil }
        let failure = failureKinds[page].flatMap { failureSent.insert(page).inserted ? $0 : nil }
        emit(
            ReelsEvent.StepDismissed(
                displayStyle: displayStyle, itemIndex: page + 1, reelId: reelIdOf(page), watchMs: ended.watchMs,
                maxPercent: ended.maxPercent, loops: ended.loops, firstFrameMs: frameMs, rebufferCount: ended.rebuffers,
                muted: muted, failureKind: failure))
    }
}
