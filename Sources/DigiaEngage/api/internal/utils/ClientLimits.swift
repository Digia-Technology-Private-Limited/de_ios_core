import Foundation

/// Server-authored delay/duration/count bounds, clamped at parse time.
///
/// A bare "finite" check is not enough: `1e30` is finite and still traps
/// `Int()` or overflows a `UInt64(x) * k` sleep. Every delay, duration, and
/// autoplay interval is therefore clamped into these bounds where it is
/// parsed, and every sleep site converts through a saturating helper
/// (`DigiaSafe.nanoseconds`) as a second line of defence.
///
/// These numbers are product decisions and must match Android and Flutter —
/// see `ai_docs/client-limits.md` (kept out of this commit on purpose; the
/// coordinator publishes it alongside the Android/Flutter parity tickets).
/// The nudge path already clamped `autoDismissAfterMs` to `Int32.max`
/// (`nudge_config.swift`); this table extends the same rule everywhere.
enum ClientLimits {
    /// Guide step `delayInMs` / `autoDelayMs` (audit C-4).
    static let delayMs = 3_600_000
    /// Floater `autoDismissAfterMs` (audit P0-08; matches the nudge path).
    static let autoDismissAfterMs = Int(Int32.max)
    /// Floater `exitAnimation.durationMs` (audit P1-05).
    static let exitAnimationMs = 5_000
    /// Nudge surface `autoDismissAfterMs` upper bound (same rule as floaters).
    static let nudgeAutoDismissMs = Int(Int32.max)
    /// Canvas `animationDuration` (audit P0-14).
    static let animationDurationMs = 10_000
    /// Carousel `animationDuration` lower bound is 0; timers below the floor
    /// become a ~10 kHz main-thread storm (audit H-02 / N-14).
    static let carouselTimerFloorMs = 500
    /// Carousel `autoPlayInterval` (audit P0-02, H-02).
    static let minAutoPlayIntervalMs: Int64 = 500
    static let maxAutoPlayIntervalMs: Int64 = 600_000
    /// Canvas story `durationSeconds` / `defaultDurationSeconds` (audit P0-07).
    static let storyDurationSeconds = 3_600.0
    /// Canvas story `thumbnailPlayback.startTimeMs` (audit P0-07).
    static let storyStartTimeMs = 86_400_000.0
    /// Canvas story `thumbnailPlayback.durationMs` (audit P0-07).
    static let storyDurationMs = 3_600_000.0
    /// Nudge `maxLines` (audit P0-01).
    static let maxLines = 1_000
    /// Hang-class caps (audit H-01): children per canvas, slides per
    /// carousel, pages per story, spans per text, gradient stops, dash
    /// entries (each dash ≥ 1pt, audit H-03).
    static let maxCanvasChildren = 500
    static let maxCarouselSlides = 50
    static let maxStoryPages = 50
    static let maxTextSpans = 200
    static let maxGradientStops = 32
    static let maxDashEntries = 8
    static let minDashLength: Double = 1
    /// Canvas nesting depth: `parse ⇄ parseWidget ⇄ parseCarousel/Story`
    /// recurse ~4 frames per canvas level past `JSONSerialization`'s own
    /// depth cap (audit N-03). Degrade (drop the nested widget), don't throw.
    static let maxCanvasDepth = 6
}
