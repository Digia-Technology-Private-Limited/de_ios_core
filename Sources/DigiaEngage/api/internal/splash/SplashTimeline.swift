import Foundation

/// Why a splash left. The wire values of `dismiss_reason`.
enum SplashDismissReason: String, Equatable, Sendable {
    /// Its time was up, with no handoff, or the app finished by then.
    case duration
    /// The app finished loading after the duration and by the wait cap.
    case appFinished = "app_finished"
    /// The wait cap passed with the app still loading.
    case cap
}

enum SplashDuration {
    static let defaultMs = 1500
    static let minMs = 500
    static let maxMs = 10_000

    /// The wire `container.durationMs`, clamped.
    static func from(_ raw: Any?) -> Int { clamp(splashJSONInt(raw)) }

    /// A missing or unreadable duration is 1500 ms; anything else is clamped to 500...10000.
    static func clamp(_ raw: Int?) -> Int {
        guard let raw else { return defaultMs }
        return min(max(raw, minMs), maxMs)
    }
}

/// When a splash leaves. Pure: it holds times, the caller owns the clock and the timer.
///
/// All times are milliseconds on one monotonic clock. Timers run from the first draw, never from
/// install, and the first draw happens once, so moving the view between windows never restarts them.
struct SplashTimeline: Equatable, Sendable {
    static let maxWaitCeilingMs = 10_000

    let durationMs: Int
    private(set) var drawnAt: Int?
    /// When the content became visible. `duration` counts from here, `maxWait` from `drawnAt`.
    private(set) var revealedAt: Int?
    private(set) var loadingBegun = false
    private(set) var finishedAt: Int?
    /// The lowest wait cap passed so far, already clamped to 0...10 s.
    private(set) var maxWaitMs = SplashTimeline.maxWaitCeilingMs

    init(durationMs: Int) {
        self.durationMs = SplashDuration.clamp(durationMs)
    }

    mutating func firstDraw(at now: Int) {
        if drawnAt == nil { drawnAt = now }
    }

    mutating func reveal(at now: Int) {
        if drawnAt != nil, revealedAt == nil { revealedAt = now }
    }

    /// The app is loading. Several calls are fine: the lowest cap wins, so a recreated screen that
    /// calls again with the default cannot raise it. A call after `finish` does not hold again.
    mutating func beginLoading(maxWaitSeconds: TimeInterval) {
        // trap-safe: finite, clamped to 0...10 s
        let ms = maxWaitSeconds.isFinite ? Int(max(0, min(maxWaitSeconds, 10)) * 1000) : Self.maxWaitCeilingMs
        if finishedAt == nil { loadingBegun = true }
        maxWaitMs = min(maxWaitMs, ms)
    }

    /// Safe to call twice. Before the first draw it is remembered and counts as time zero.
    mutating func finish(at now: Int) {
        if loadingBegun && finishedAt == nil { finishedAt = now }
    }

    /// The moment to look again, or nil before the content is revealed.
    var nextDeadline: Int? {
        guard let drawnAt, let revealedAt else { return nil }
        let durationEnd = revealedAt - drawnAt + durationMs
        guard loadingBegun else { return drawnAt + durationEnd }
        if let finishedAt {
            return drawnAt + leaveOffset(finishRel: max(0, finishedAt - drawnAt), durationEnd: durationEnd).offset
        }
        return drawnAt + max(durationEnd, maxWaitMs)
    }

    /// The reason to leave now, or nil to keep waiting.
    func leaveReason(at now: Int) -> SplashDismissReason? {
        guard let drawnAt, let deadline = nextDeadline, now >= deadline else { return nil }
        guard loadingBegun, let revealedAt else { return .duration }
        let finishRel = finishedAt.map { max(0, $0 - drawnAt) }
        return leaveOffset(finishRel: finishRel, durationEnd: revealedAt - drawnAt + durationMs).reason
    }

    /// `max(durationEnd, min(finish, maxWait))`, and which condition released it. Offsets are from the
    /// first draw; `durationEnd` is the reveal offset plus the duration. Equal instants: duration wins
    /// over the others, and a finish at the cap counts as the app finishing.
    private func leaveOffset(finishRel: Int?, durationEnd: Int) -> (offset: Int, reason: SplashDismissReason) {
        if maxWaitMs <= durationEnd { return (durationEnd, .duration) }
        guard let finishRel else { return (maxWaitMs, .cap) }
        if finishRel <= durationEnd { return (durationEnd, .duration) }
        if finishRel <= maxWaitMs { return (finishRel, .appFinished) }
        return (maxWaitMs, .cap)
    }
}
