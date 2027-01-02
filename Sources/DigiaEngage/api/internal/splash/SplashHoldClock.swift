import Foundation

/// A clock that stands still while it is paused, so time spent under the splash does not count toward
/// how long a held signal has waited. Milliseconds on whatever clock `base` reads.
final class SplashHoldClock: @unchecked Sendable {
    private let base: () -> Int
    private var pausedAt: Int?
    private var pausedTotal = 0

    init(base: @escaping () -> Int) {
        self.base = base
    }

    func now() -> Int { (pausedAt ?? base()) - pausedTotal }

    func pause() {
        if pausedAt == nil { pausedAt = base() }
    }

    func resume() {
        guard let pausedAt else { return }
        pausedTotal += base() - pausedAt
        self.pausedAt = nil
    }
}
