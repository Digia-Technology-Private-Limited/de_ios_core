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
    static func from(_ raw: Any?) -> Int { clamp(SplashNumber.int(raw)) }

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
    private(set) var loadingBegun = false
    private(set) var finishedAt: Int?
    /// The lowest wait cap passed so far, already clamped to 0...10 s.
    private(set) var maxWaitMs = SplashTimeline.maxWaitCeilingMs

    init(durationMs: Int) {
        self.durationMs = SplashDuration.clamp(durationMs)
    }

    var isDrawn: Bool { drawnAt != nil }

    mutating func firstDraw(at now: Int) {
        if drawnAt == nil { drawnAt = now }
    }

    /// The app is loading. Several calls are fine: the lowest cap wins, so a recreated screen that
    /// calls again with the default cannot raise it. A call after `finish` does not hold again.
    mutating func beginLoading(maxWaitSeconds: TimeInterval) {
        let ms = maxWaitSeconds.isFinite ? Int(max(0, min(maxWaitSeconds, 10)) * 1000) : Self.maxWaitCeilingMs
        if finishedAt == nil { loadingBegun = true }
        maxWaitMs = min(maxWaitMs, ms)
    }

    /// Safe to call twice. Before the first draw it is remembered and counts as time zero.
    mutating func finish(at now: Int) {
        if loadingBegun && finishedAt == nil { finishedAt = now }
    }

    /// The moment to look again, or nil before the first draw.
    var nextDeadline: Int? {
        guard let drawnAt else { return nil }
        guard loadingBegun else { return drawnAt + durationMs }
        if let finishedAt { return drawnAt + leaveOffset(finishRel: max(0, finishedAt - drawnAt)).offset }
        return drawnAt + max(durationMs, maxWaitMs)
    }

    /// The reason to leave now, or nil to keep waiting.
    func leaveReason(at now: Int) -> SplashDismissReason? {
        guard let drawnAt, let deadline = nextDeadline, now >= deadline else { return nil }
        guard loadingBegun else { return .duration }
        let finishRel = finishedAt.map { max(0, $0 - drawnAt) }
        return leaveOffset(finishRel: finishRel).reason
    }

    /// `max(duration, min(finish, maxWait))`, and which condition released it. Equal instants:
    /// duration wins over the others, and a finish at the cap counts as the app finishing.
    private func leaveOffset(finishRel: Int?) -> (offset: Int, reason: SplashDismissReason) {
        if maxWaitMs <= durationMs { return (durationMs, .duration) }
        guard let finishRel else { return (maxWaitMs, .cap) }
        if finishRel <= durationMs { return (durationMs, .duration) }
        if finishRel <= maxWaitMs { return (finishRel, .appFinished) }
        return (maxWaitMs, .cap)
    }
}
