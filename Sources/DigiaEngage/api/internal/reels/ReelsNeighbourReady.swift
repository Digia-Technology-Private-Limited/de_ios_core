import Foundation
internal import DigiaVideoEngine

/// Why a landing reel had no player of its own before the swipe, as the plan stood when the swipe settled (D21).
enum ReelsNeighbourHold: String, Equatable {
    /// The plan held a player for it: it was mounted and (normally) had drawn its first frame before the drag.
    case ok
    /// The reel the swipe left had not drawn its first frame, so the plan named only that page (no neighbour yet).
    case firstFramePending = "first-frame-pending"
    /// The link was slow (Low Data Mode): the plan holds only the current page and the next reel's first bytes.
    case slow
    /// A LOW-class device holds no player for the page behind.
    case low = "LOW"
    /// None of the above: no rule explains it (a fling past the window, the server without Range on mobile data).
    case other
}

/// The reason the landing page had no held player, in the order the plan applies its rules. Pure.
func reelsNeighbourHold(held: Bool, leftPageHadFirstFrame: Bool, slow: Bool, lowClass: Bool, backwards: Bool) -> ReelsNeighbourHold {
    if held { return .ok }
    if !leftPageHadFirstFrame { return .firstFramePending }
    if slow { return .slow }
    if lowClass && backwards { return .low }
    return .other
}

/// One swipe the person made, from the pager's drag start (`scrollViewWillBeginDragging`, after the touch slop) to the settle
/// (D21 telemetry `neighbour_ready_at_swipe`). `frameVsDragMs` and `frameVsSettleMs` are the landing page's first-frame time minus
/// the drag start / the settle time: negative means the page's own surface (a neighbour's is off screen) had drawn its frame before
/// that moment. `frameVsSettleMs` is nil when the landing page had drawn no frame, and `frameVsDragMs` then too.
struct ReelsNeighbourReadyRecord: Equatable {
    var page: Int
    var from: Int
    var ready: Bool
    var frameVsDragMs: Int64?
    var frameVsSettleMs: Int64?
    var deviceClass: String
    var hold: ReelsNeighbourHold
}

/// The log line for `record`: pure, one fixed shape (the same text as Android `neighbourReadyLog`).
func reelsNeighbourReadyLog(_ record: ReelsNeighbourReadyRecord) -> String {
    let dir = record.page > record.from ? "next" : "prev"
    let drag = record.frameVsDragMs.map(String.init) ?? "none"
    let settle = record.frameVsSettleMs.map(String.init) ?? "none"
    return "neighbour_ready_at_swipe (page=\(record.page), from=\(record.from), dir=\(dir), ready=\(record.ready), "
        + "frameVsDragMs=\(drag), frameVsSettleMs=\(settle), class=\(record.deviceClass), hold=\(record.hold.rawValue))"
}

/// The engine's device class label for the log line.
func reelsDeviceClassName(_ deviceClass: DeviceClass) -> String {
    switch deviceClass {
    case .low: return "LOW"
    case .mid: return "MID"
    case .high: return "HIGH"
    @unknown default: return "UNKNOWN"
    }
}

/// Remembers when each reel drew its first frame and when the person's drag started, and answers at the settle whether the landing
/// reel was ready before the drag began. Only a drag is a swipe: a move the player asked for (an advance at the end of a reel, a
/// chrome next or previous, the keyboard, VoiceOver's page scroll) lands on a page the plan held a player for all along and would
/// read as ready whatever the swipes do, so a settle with no drag logs nothing. Main thread, nothing per frame (one record per
/// settled swipe). `clock` is any monotonic millisecond clock.
@MainActor
final class ReelsNeighbourReadyTracker {
    private var frameAt: [Int: Int64] = [:]
    private var dragAt: Int64?
    private var settledPage: Int
    private let clock: () -> Int64

    init(startPage: Int, clock: @escaping () -> Int64 = reelsUptimeMs) {
        settledPage = startPage
        self.clock = clock
    }

    func onFirstFrame(_ page: Int) {
        if frameAt[page] == nil { frameAt[page] = clock() }
    }

    func onFrameLost(_ page: Int) {
        frameAt[page] = nil
    }

    /// The person's drag began (`scrollViewWillBeginDragging`); the first start of a swipe counts.
    func onMoveStart() {
        if dragAt == nil { dragAt = clock() }
    }

    /// The pager rests on `page`: nil when it is the page it already rested on (a drag that sprang back) or no drag began (a move the
    /// player asked for, VoiceOver's page scroll).
    func onSettle(
        page: Int, deviceClass: String, hold: (_ from: Int) -> ReelsNeighbourHold
    ) -> ReelsNeighbourReadyRecord? {
        let from = settledPage
        let drag = dragAt
        dragAt = nil
        guard page != from else { return nil }
        settledPage = page
        guard let drag else { return nil }
        let now = clock()
        let frame = frameAt[page]
        return ReelsNeighbourReadyRecord(
            page: page, from: from,
            ready: frame.map { $0 <= drag } ?? false,
            frameVsDragMs: frame.map { $0 - drag },
            frameVsSettleMs: frame.map { $0 - now },
            deviceClass: deviceClass, hold: hold(from))
    }
}
