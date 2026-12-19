import Combine
import Foundation

/// How close to the end of a reel that does not loop counts as having ended: a reel left there starts again, not at its last
/// instants (D21b rule 3). The same 250 ms as Android's `REELS_ENDED_TOLERANCE_MS`: the playhead is read every 100 ms.
let reelsResumeEndToleranceMs: Int64 = 250

/// Where a reel the person comes back to resumes (D21b): the playhead it was left at, or nil to start at 0. A reel at its very
/// start has nothing to resume, and a reel that does not loop and was left at its end ("ended" means start again) starts over;
/// one that loops resumes where the loop left it. Pure, so the page that seeks a held player and the memory that remembers the
/// position of an evicted one read the same rule. An image reel's timer is a playhead like a video's: the same rule, with the
/// same `loops`.
func reelsResumeMs(positionMs: Int64, durationMs: Int64?, loops: Bool) -> Int64? {
    guard positionMs > 0 else { return nil }
    if !loops, let durationMs, durationMs > 0, positionMs >= durationMs - reelsResumeEndToleranceMs { return nil }
    return positionMs
}

/// The last playhead of each reel the person left in one showing, by reel index (D21b). A reel keeps its player while it is a
/// neighbour; once the pool took it, this is where the new player is put (its start seek is issued before its first frame, and
/// the engine's opt-in defers the first frame report until that seek has landed, so the poster is not dropped before the reel
/// is at the place). No player in it: the session owns one per showing, so a new showing starts every reel at 0; the `inSlot`
/// player is handed the one its entry keeps (``ReelsSlotMemory``), so a slot scrolled out of a list and back keeps it. A class, so
/// the entry's copy and the session's are one.
final class ReelsPositionMemory {
    private var positions: [Int: Int64] = [:]

    /// The reel at `page` was left at `positionMs` (of `durationMs`, when known). `loops` is whether it replays itself at its end.
    func remember(_ page: Int, positionMs: Int64, durationMs: Int64?, loops: Bool) {
        positions[page] = reelsResumeMs(positionMs: positionMs, durationMs: durationMs, loops: loops)
    }

    /// Where the reel at `page` resumes, nil when it starts at 0.
    func positionMs(for page: Int) -> Int64? { positions[page] }
}

/// What an `inSlot` entry keeps for its player while the host's view of the slot comes and goes (a UIKit cell that is reused, a
/// React Native list that unmounts the row, a host that rebuilds the view): every reel's playhead and the reel on screen. The
/// slot scrolled out of a list and back is one showing, so it resumes where it was; a full-screen player keeps nothing (D21b, as
/// Android's slot-saved playheads). The entry owns it (``ReelsSlotShowing``), so it lives as long as the entry's snapshot.
final class ReelsSlotMemory {
    let positions = ReelsPositionMemory()
    /// The reel that was on screen when the slot last settled.
    var index = 0
}

/// One showing of the reels player (reels plan I5, PRD §6; port of Android `ReelsSession`): which reel is on
/// screen, the sticky mute, the move the pager is asked to make and what the end of a reel does. Pure state:
/// no view, no player. The pager and the pages read it and report into it.
///
/// One session per player open: the mute choice is not remembered across opens, a new session starts from
/// `startMuted` again (O21). iOS has no activity recreate; a scene or size change re-lays the pager out and pins it
/// to ``index``, and a backgrounding keeps the whole session.
///
/// ``index`` is the *settled* page: it changes only when the pager has come to rest (``settle(_:)``), never
/// mid-drag or mid-fling, so a fling past several pages names none of the pages it passes.
@MainActor
final class ReelsSession: ObservableObject {
    let count: Int
    private let config: ReelsPlayerConfig
    private let last: Int
    private var loopEnds = 0
    /// The person swiped or the player advanced in this showing: the swipe hint (D23) is over (``reelsPeekDue``).
    private(set) var moved = false

    /// The settled reel on screen.
    @Published private(set) var index: Int
    /// Sticky for the player open: unmuting reel 1 keeps reel 2 unmuted.
    @Published private(set) var muted: Bool
    /// The page the pager should scroll to (advance at the end of a reel, a `next`/`previous`), until it takes it.
    @Published private(set) var moveRequest: Int?
    /// The reels that failed to load in this open. A failed reel is never moved on from by itself (D5).
    @Published private(set) var failed: Set<Int> = []
    /// Where each reel the person left resumes (D21b). Not published: the page being left writes it from its own `onChange` of
    /// `isSettled` (``ReelsPageCallbacks/onLeaving``), which runs after the settle has rebuilt the pages' input; a page reads
    /// it when its input is next built (at its next settle, or when the plan publishes), so the page left is read back on its next visit.
    let positions: ReelsPositionMemory

    init(count: Int, startIndex: Int, config: ReelsPlayerConfig, positions: ReelsPositionMemory = ReelsPositionMemory()) {
        self.count = count
        self.positions = positions
        self.config = config
        last = max(count - 1, 0)
        index = min(max(startIndex, 0), max(count - 1, 0))
        muted = config.startMuted
    }

    func failedAt(_ page: Int) -> Bool { failed.contains(page) }

    /// The pager came to rest on `page`. Returns whether the settled reel changed.
    @discardableResult
    func settle(_ page: Int) -> Bool {
        let next = min(max(page, 0), last)
        guard next != index else { return false }
        index = next
        moved = true
        return true
    }

    /// Asks the pager to move to `target`, clamped to the first and last reel: a request past either end
    /// stays (the bounce). Returns whether a move was asked for.
    @discardableResult
    func requestMove(_ target: Int) -> Bool {
        let clamped = min(max(target, 0), last)
        guard clamped != index else { return false }
        moveRequest = clamped
        return true
    }

    /// The pager took the request (it is scrolling there).
    func moveTaken() {
        if moveRequest != nil { moveRequest = nil }
    }

    /// Whether the reel at `page` replays itself at its end: `loop`, or the last reel under `advance`.
    func loops(_ page: Int) -> Bool { config.endBehavior == .loop || page >= last }

    /// Whether the campaign's reels loop (`endBehavior: loop`), the only one with a swipe hint (D23).
    var loopsAtEnd: Bool { config.endBehavior == .loop }

    /// Whether a next reel follows the settled one.
    var hasNext: Bool { index < last }

    /// The person began a drag: the swipe hint is over for this showing, as after a swipe (D23).
    func noteDragged() { moved = true }

    /// The settled reel finished a loop. True for the showing's first one only, the one a swipe hint may follow (D23).
    func loopEnded() -> Bool {
        loopEnds += 1
        return loopEnds == 1
    }

    /// The reel at `page` reached its end (only a reel that does not loop reports it). Under `advance` the settled
    /// reel moves on to the next; a failed reel never does, and a reel that is not on screen is ignored.
    func reelEnded(_ page: Int) {
        guard page == index, !failed.contains(page), !loops(page) else { return }
        requestMove(index + 1)
    }

    /// The reel at `page` was left at `positionMs`: a swipe back resumes there (D21b). A reel that does not loop and was left
    /// within ``reelsResumeEndToleranceMs`` of its end starts again; one that loops (the loop setting, or the last reel under
    /// `advance`) resumes where it was, an image's finished timer included (as Android).
    func remember(_ page: Int, positionMs: Int64, durationMs: Int64?) {
        positions.remember(page, positionMs: positionMs, durationMs: durationMs, loops: loops(page))
    }

    /// The reel at `page` failed (D5: no auto-skip; the person swipes on).
    func reelFailed(_ page: Int) {
        failed.insert(page)
    }

    /// The reel at `page` is showing again, so it may fail anew.
    func reelRecovered(_ page: Int) {
        if failed.contains(page) { failed.remove(page) }
    }

    /// The person chose sound or mute; it holds for the rest of the open.
    func chooseMuted(_ value: Bool) {
        muted = value
    }

    /// The engine silenced the reel at `page` (another video took the sound, or it was refused). Only the reel on
    /// screen speaks for the session: a page being left loses its sound to the next page, and the session's mute must
    /// not follow, or the new page would play silent.
    func mutedByOther(_ page: Int) {
        if page == index { muted = true }
    }
}
