import CoreGraphics
import Foundation

/// The decisions of one reels page that carry real rules (reels plan I6; port of Android `ReelsPageRules.kt`), kept out of
/// the views so each can be tested without a screen.

/// The label a failed reel shows over its poster (PRD §6, D5). The exact string both stacks use.
let reelFailureLabel = "Video unavailable"

/// A reel's poster: ``url`` to draw, ``blurHash`` to hold the place while it loads. Both nil: the dark background.
struct ReelPoster: Equatable {
    let url: String?
    let blurHash: String?
}

/// Poster order (P10): the reel's own `posterUrl`, then the campaign's `videoPosters` entry for the link (resolved at
/// parse), then the dark background. The BlurHash only ever comes with a poster image, never alone.
func reelPoster(_ reel: Reel) -> ReelPoster {
    func usable(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }
    guard let url = usable(reel.posterUrl) ?? usable(reel.poster?.url) else { return ReelPoster(url: nil, blurHash: nil) }
    return ReelPoster(url: url, blurHash: reel.poster?.blurHash)
}

/// What a reel page that stops being the settled one hands the session's memory and does with its held player (D21b).
struct ReelsLeave: Equatable {
    /// The playhead to remember; nil keeps the memory as it was.
    var reportMs: Int64?
    /// The held player goes back to 0, paused: the reel has no place to resume (it ended and does not loop, or was left within
    /// ``reelsResumeEndToleranceMs`` of its end), so its swipe back starts again with nothing to jump.
    var restartsHeldPlayer: Bool
}

/// The leave of a page. A held player that drew its frame in this visit reports its own playhead. One that drew none has not been where
/// the reel was left yet (still loading, or its start seek not landed): its playhead says nothing, so the memory is kept, except for
/// the place the page lost the earlier player at (`lostAtMs`). A page with no player (the pool took it while the page was on screen)
/// reports the last position it polled in this visit (`visitPositionMs`), when there was one.
func reelsLeave(
    heldPositionMs: Int64?, drewFrame: Bool, durationMs: Int64?, loops: Bool, lostAtMs: Int64?, visitPositionMs: Int64?
) -> ReelsLeave {
    guard let held = heldPositionMs else {
        return ReelsLeave(reportMs: visitPositionMs.flatMap { $0 > 0 ? $0 : nil }, restartsHeldPlayer: false)
    }
    guard drewFrame else { return ReelsLeave(reportMs: lostAtMs, restartsHeldPlayer: false) }
    return ReelsLeave(
        reportMs: held,
        restartsHeldPlayer: held > 0 && reelsResumeMs(positionMs: held, durationMs: durationMs, loops: loops) == nil)
}

/// Where a player a video page borrows anew is put (nil: where a parked player of the key last was). The handed-over start page keeps the
/// player it joins; a settled page that lost its player starts where its last poll saw it (the engine starts a settled page at the
/// start the page mounted with); the `inSlot` player's saved place; a remount of the settled page that already drew its first frame
/// (a cover took the view out of the window and back) keeps the parked playhead; else where the reel was left, or 0.
func reelsPageStartMs(
    resumeHandedOver: Bool, isSettled: Bool, lostAtMs: Int64?, durationMs: Int64?, loops: Bool, resumeAtMs: Int64?,
    resumesRemount: Bool, rememberedMs: Int64?
) -> Int64? {
    if resumeHandedOver { return nil }
    if isSettled, let lostAtMs { return reelsResumeMs(positionMs: lostAtMs, durationMs: durationMs, loops: loops) ?? 0 }
    return resumeAtMs ?? (resumesRemount ? nil : (rememberedMs ?? 0))
}

/// The poster stays until the video draws its first frame (O5: no dark or blank frame when a reel becomes the page),
/// and comes back when the reel fails.
func reelPosterVisible(firstFrame: Bool, failed: Bool) -> Bool { !firstFrame || failed }

/// Whether the chrome canvas already gives the person a way to close the player (P9): a visible `storyClose` widget, or
/// a visible element whose actions hold `Action.dismiss` (aliases parse to the same action). A hidden `storyClose` does
/// not count, and neither does an invisible tap region. With neither the SDK draws its own close.
func chromeProvidesClose(_ chrome: CampaignCanvas?) -> Bool {
    chrome?.children.contains { child in
        guard case let .widget(_, _, widget) = child else { return false }
        switch widget {
        case let .storyClose(_, visible, _, _): return visible
        case let .button(_, _, _, _, _, _, _, _, actions, _): return actions.contains(.dismiss)
        case let .text(_, block, _): return block.spans.contains { $0.actions.contains(.dismiss) }
        default: return false
        }
    } ?? false
}

/// Whether the chrome draws its own mute toggle (a visible `storyMute` widget); otherwise the SDK adds one.
func chromeProvidesMute(_ chrome: CampaignCanvas?) -> Bool {
    chrome?.children.contains { child in
        if case let .widget(_, _, .storyMute(_, visible, _, _)) = child { return visible }
        return false
    } ?? false
}

/// Whether the page plays: the reel may play (`allowed`: it is the settled reel, the app is in front, nothing covers
/// it) and no person is holding it still. A tap pauses and resumes; a long-press holds while the finger is down; a
/// drag on the seek bar holds while it lasts. Because the drag is only one more hold, a reel the person had paused
/// stays paused after the drag, and a playing one plays again (PRD §6).
@MainActor
final class ReelsPlayGate: ObservableObject {
    @Published private(set) var tapPaused = false
    @Published private(set) var held = false
    @Published private(set) var scrubbing = false

    /// The person's tap pause (D21): what the play button shows. A hold, a scrub, the background and a cover are not it.
    var userPaused: Bool { tapPaused }

    func playing(allowed: Bool) -> Bool { allowed && !tapPaused && !held && !scrubbing }

    func tap() { tapPaused.toggle() }

    func hold(_ value: Bool) { if held != value { held = value } }

    func scrub(_ value: Bool) { if scrubbing != value { scrubbing = value } }

    /// The reel stopped being the one on screen: the next time it is moved to it plays.
    func reset() {
        if tapPaused { tapPaused = false }
        hold(false)
        scrub(false)
    }
}

/// The play button shows while the person's own pause holds and the page has drawn (D21 3.2): a system pause on top of it (the
/// slot losing its turn, a cover, the background) does not hide it, so it needs no `playing` or `active` term.
func playButtonShown(userPaused: Bool, drawn: Bool, failed: Bool) -> Bool { userPaused && drawn && !failed }

/// Whether a video page counts as drawn for the play button: it has its first frame, or its player was given back (an idle slot)
/// and it shows its poster, where the person's pause still holds.
func reelsVideoDrawn(mounts: Bool, firstFrame: Bool, settled: Bool) -> Bool { mounts ? firstFrame : settled }

/// The seek bar shows (D11) only when the campaign has it on (`showSeekBar`, which defaults to on; the full-screen and the
/// `inSlot` player both show it), the reel has drawn its first frame, the duration is known (a live stream
/// has none: AVFoundation reports it as indefinite, which the engine reads as nil) and the reel has not failed.
func seekBarVisible(
    campaignOn: Bool, firstFrame: Bool, durationMs: Int64?, failed: Bool
) -> Bool {
    campaignOn && firstFrame && (durationMs ?? 0) > 0 && !failed
}

/// The smallest time between two seeks while a finger drags the bar (the release always seeks, exactly).
let reelsSeekIntervalMs: Int64 = 100

/// How far a finger must move along the bar before the touch is a drag (points); a touch that stays inside it is a tap.
let reelsSeekTouchSlop: CGFloat = 8

/// Whether a drag may seek again at `nowMs`, given when it last did; the first seek of a drag has no earlier one.
func seekDue(lastSeekAtMs: Int64?, nowMs: Int64) -> Bool {
    guard let lastSeekAtMs else { return true }
    return nowMs - lastSeekAtMs >= reelsSeekIntervalMs
}

/// The playhead to draw (display only: the accumulators read the polled position): the last poll plus the time since it while
/// the player advances, so the bar moves smoothly between two polls (D21). It never passes `durationMs`, never runs ahead of
/// the poll by more than twice `pollIntervalMs` (a stalled poll must not carry the bar on), stands still while the player
/// does not advance (paused, buffering, seeking) and adds nothing for a clock that went back. A duration of 0 or less (or none)
/// leaves the poll as it is (floored at 0).
///
/// A stall right after a playing poll steps the bar back: the bar ran on up to `2 * pollIntervalMs` (200 ms) past that poll, and the next
/// poll that sees the player not advancing draws the poll's own position again. One step of at most 200 ms of the reel (a few points
/// on a bar), by design: the other way would hold the bar still until a poll saw the stall, and let the bar lag a playing reel.
func displayPositionMs(
    lastPollMs: Int64, lastPollAtMs: Int64, nowMs: Int64, durationMs: Int64?, playing: Bool, pollIntervalMs: Int64
) -> Int64 {
    let base = max(lastPollMs, 0)
    guard let durationMs, durationMs > 0 else { return base }
    let held = min(base, durationMs)
    guard playing, pollIntervalMs > 0, pollIntervalMs < Int64.max / 4 else { return held }
    let (elapsed, overflow) = nowMs.subtractingReportingOverflow(lastPollAtMs)
    let ahead = overflow ? 0 : min(max(elapsed, 0), 2 * pollIntervalMs)
    return ahead >= durationMs - held ? durationMs : held + ahead
}

/// The part of the bar a touch at `x` (of `width`) points at, 0...1; a bar with no width reads 0.
func seekFraction(x: CGFloat, width: CGFloat) -> CGFloat {
    guard width > 0, x.isFinite, width.isFinite else { return 0 }
    return min(max(x / width, 0), 1)
}

/// Where in the reel a `fraction` of the bar lands.
func seekTargetMs(fraction: CGFloat, durationMs: Int64) -> Int64 {
    guard durationMs > 0, fraction.isFinite else { return 0 }
    let clamped = min(max(fraction, 0), 1)
    return min(max(Int64(Double(clamped) * Double(durationMs)), 0), durationMs)
}

/// How far along the bar the playhead is, 0...1 (0 while the duration is unknown).
func playedFraction(positionMs: Int64, durationMs: Int64?) -> CGFloat {
    guard let durationMs, durationMs > 0 else { return 0 }
    return min(max(CGFloat(positionMs) / CGFloat(durationMs), 0), 1)
}

/// One touch on the seek bar as a state machine (D11): **a pure tap does nothing**; touching shows the handle and
/// dragging seeks. The drag starts once the finger has moved `reelsSeekTouchSlop` along the bar, seeks to the finger at
/// most every ``reelsSeekIntervalMs`` and the release seeks exactly where it ended. Fed by the bar's touch view with
/// the touch's x and the time; answers with what the page does.
struct ReelsScrubTracker {
    enum Event: Equatable {
        /// The finger is on the bar (the handle shows) or left it.
        case touch(Bool)
        /// The finger moved along the bar and no seek is due: only the handle and the fill follow it (D21), so they track
        /// every move while the seeks stay one per ``reelsSeekIntervalMs``.
        case move(fraction: CGFloat)
        /// Seek to the part of the bar under the finger. `first` starts the hold (the reel pauses); `last` ends the drag.
        case seek(fraction: CGFloat, first: Bool, last: Bool)
        /// The touch is over: whatever it held is let go.
        case end
    }

    private var downX: CGFloat?
    private var dragging = false
    private var lastSeekAtMs: Int64?

    var isTouching: Bool { downX != nil }

    mutating func down(x: CGFloat) -> [Event] {
        downX = x
        dragging = false
        lastSeekAtMs = nil
        return [.touch(true)]
    }

    mutating func move(x: CGFloat, width: CGFloat, nowMs: Int64) -> [Event] {
        guard let downX else { return [] }
        let fraction = seekFraction(x: x, width: width)
        if !dragging {
            guard abs(x - downX) >= reelsSeekTouchSlop else { return [] }
            dragging = true
            lastSeekAtMs = nowMs
            return [.seek(fraction: fraction, first: true, last: false)]
        }
        guard seekDue(lastSeekAtMs: lastSeekAtMs, nowMs: nowMs) else { return [.move(fraction: fraction)] }
        lastSeekAtMs = nowMs
        return [.seek(fraction: fraction, first: false, last: false)]
    }

    /// The release: exactly where the drag ended; no drag, no seek.
    mutating func up(x: CGFloat, width: CGFloat) -> [Event] {
        guard downX != nil else { return [] }
        let wasDragging = dragging
        reset()
        return wasDragging ? [.seek(fraction: seekFraction(x: x, width: width), first: false, last: true), .end] : [.end]
    }

    /// The system took the touch: nothing is sought, everything held is let go.
    mutating func cancel() -> [Event] {
        guard downX != nil else { return [] }
        reset()
        return [.end]
    }

    private mutating func reset() {
        downX = nil
        dragging = false
        lastSeekAtMs = nil
    }
}

// MARK: Swipe hint for loop reels (D23)

/// How far the page peeks up, as a fraction of its height (the top of the next reel shows). Shared by contract with Android.
let reelsPeekFraction: CGFloat = 0.13
/// The peek slides out (ease-out) and back (ease-in-out) in these seconds: 600 ms in all. Shared by contract with Android.
let reelsPeekOutDuration: TimeInterval = 0.3
let reelsPeekBackDuration: TimeInterval = 0.3
/// The Reduce Motion chevron fades in and out over this long (seconds).
let reelsPeekChevronDuration: TimeInterval = 0.6
/// What the chevron says to a screen reader.
let reelsPeekChevronLabel = "Swipe up for the next reel"

/// How the swipe hint shows: the page slides up and back, or (Reduce Motion) a chevron fades in and out.
enum ReelsPeek: Equatable {
    case slide
    case chevron
}

/// Whether the swipe hint shows now (D23), checked at the moment a loop reel finishes a loop: never queued, so a loop interrupted by a
/// pause or a hold gives no hint later. Pure, so every skip is a test.
/// - `loopsAtEnd`: the campaign's `endBehavior` is `loop` (an `advance` campaign has no hint).
/// - `hasNext`, `nextReady`: a reel follows, and it has a frame to show (a neighbour the pool took has none: no peek, never a blank).
/// - `firstLoop`: this is the showing's first loop end. `moved`: the person swiped or the player advanced in this showing.
/// - `playing`: the page plays (it is the settled, uncovered page of an active slot, not paused, held or scrubbed, the app in front).
/// - `atRest`: the pager rests on the page (no drag, fling, slide or layout in flight).
func reelsPeekDue(
    loopsAtEnd: Bool, hasNext: Bool, nextReady: Bool, firstLoop: Bool, moved: Bool, playing: Bool, atRest: Bool, reduceMotion: Bool
) -> ReelsPeek? {
    guard loopsAtEnd, hasNext, nextReady, firstLoop, !moved, playing, atRest else { return nil }
    return reduceMotion ? .chevron : .slide
}

/// Reads a video's wrap from its polled playhead: the playhead leaves the end and restarts with no seek between (the rule of
/// ``ReelsShowingStats``, with the wider window of Android's `reelWrappedForHint`: the last read is within ``reelsLoopEndToleranceMs`` of the end
/// or the last tenth of the video, whichever is wider, so a file that ends before its metadata or a delayed poll still wraps; a restart from the middle,
/// or a scrub back, is no loop). The reel's own seeks are told with ``seeked()``.
struct ReelsLoopWatch {
    private var last: Int64?
    private var seekPending = false

    mutating func seeked() { seekPending = true }

    /// Forgets the playhead (another page is being watched).
    mutating func reset() {
        last = nil
        seekPending = false
    }

    /// True when this read is the playhead wrapping from the end of a reel `durationMs` long.
    mutating func wrapped(positionMs: Int64, durationMs: Int64?) -> Bool {
        defer {
            seekPending = false
            last = positionMs
        }
        guard !seekPending, let length = durationMs, length > 0, let last else { return false }
        return last - positionMs >= length / 2 && last >= min(length - reelsLoopEndToleranceMs, length * 9 / 10)
    }
}
