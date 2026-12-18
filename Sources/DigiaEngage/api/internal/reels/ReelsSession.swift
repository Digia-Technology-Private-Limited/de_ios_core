import Combine
import Foundation

/// How close to the end of a reel that does not loop counts as having ended: a reel left there starts again, not at its last
/// instants (D21b rule 3).
let reelsResumeEndToleranceMs: Int64 = 500

/// Where a reel the person comes back to resumes (D21b): the playhead it was left at, or nil to start at 0. A reel at its very
/// start has nothing to resume, and a reel that does not loop and was left at its end ("ended" means start again) starts over;
/// one that loops resumes where the loop left it. Pure, so the page that seeks a held player and the memory that remembers the
/// position of an evicted one read the same rule.
func reelsResumeMs(positionMs: Int64, durationMs: Int64?, loops: Bool) -> Int64? {
    guard positionMs > 0 else { return nil }
    if !loops, let durationMs, durationMs > 0, positionMs >= durationMs - reelsResumeEndToleranceMs { return nil }
    return positionMs
}

/// The last playhead of each reel the person left in one showing, by reel index (D21b). A reel keeps its player while it is a
/// neighbour; once the pool took it, this is what the new player is put at before its first frame. A value type with no
/// player: the session owns one per showing, so a new showing starts every reel at 0.
struct ReelsPositionMemory {
    private var positions: [Int: Int64] = [:]

    /// The reel at `page` was left at `positionMs` (of `durationMs`, when known). `loops` is whether it replays itself at its end.
    mutating func remember(_ page: Int, positionMs: Int64, durationMs: Int64?, loops: Bool) {
        positions[page] = reelsResumeMs(positionMs: positionMs, durationMs: durationMs, loops: loops)
    }

    /// The reel at `page` reached its end and does not loop: the next visit starts at 0.
    mutating func ended(_ page: Int) {
        positions[page] = nil
    }

    /// Where the reel at `page` resumes, nil when it starts at 0.
    func positionMs(for page: Int) -> Int64? { positions[page] }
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

    /// The settled reel on screen.
    @Published private(set) var index: Int
    /// Sticky for the player open: unmuting reel 1 keeps reel 2 unmuted.
    @Published private(set) var muted: Bool
    /// The page the pager should scroll to (advance at the end of a reel, a `next`/`previous`), until it takes it.
    @Published private(set) var moveRequest: Int?
    /// The reels that failed to load in this open. A failed reel is never moved on from by itself (D5).
    @Published private(set) var failed: Set<Int> = []
    /// Where each reel the person left resumes (D21b). Not published: a page reads it when it mounts a player, and the pages
    /// are rebuilt by the settle that follows every leave.
    private(set) var positions = ReelsPositionMemory()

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

    /// The reel at `page` reached its end (only a reel that does not loop reports it). Under `advance` the settled
    /// reel moves on to the next; a failed reel never does, and a reel that is not on screen is ignored.
    func reelEnded(_ page: Int) {
        if !loops(page) { positions.ended(page) }
        guard page == index, !failed.contains(page), !loops(page) else { return }
        requestMove(index + 1)
    }

    /// The reel at `page` was left at `positionMs`: a swipe back resumes there (D21b). An image reel does not wrap, so its
    /// finished timer starts again whatever `endBehavior` says (`isImage`).
    func remember(_ page: Int, positionMs: Int64, durationMs: Int64?, isImage: Bool) {
        positions.remember(page, positionMs: positionMs, durationMs: durationMs, loops: loops(page) && !isImage)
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
