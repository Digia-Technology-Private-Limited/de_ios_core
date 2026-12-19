import Combine
import Foundation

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
    init(count: Int, startIndex: Int, config: ReelsPlayerConfig) {
        self.count = count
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
