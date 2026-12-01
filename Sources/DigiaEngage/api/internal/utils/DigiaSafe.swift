import Foundation

/// Total numeric conversions for server-fed values.
///
/// Every function here is total over hostile input: `NaN`, `±inf`, huge finite
/// numbers (`1e30`), negative values, and out-of-range integers all degrade to
/// a fallback instead of trapping. The audit (`ios-sigtrap-audit.md` RC-1/2/6)
/// shows that a bare `Int(x)` / `UInt64(x) * k` on such input is `brk #1` —
/// uncatchable — so no parse or render path may convert a server number
/// without going through one of these (or proving the value already bounded).
///
/// Modelled on the repo's own correct code: `guideDelayNanoseconds`
/// (`guide_overlay_view.swift`), `UserContextManager.expirySeconds`,
/// `inline_story_config.swift` thumbnail clamping.
enum DigiaSafe {
    /// `nil` for `NaN`/`±inf`/out-of-range — never traps. Rounds toward zero.
    static func int(_ value: Double) -> Int? {
        guard value.isFinite else { return nil }
        return Int(exactly: value.rounded(.towardZero))
    }

    /// 64-bit variant of ``int(_:)``.
    static func int64(_ value: Double) -> Int64? {
        guard value.isFinite else { return nil }
        return Int64(exactly: value.rounded(.towardZero))
    }

    /// Clamps first, converts after. `NaN`/`±inf` → `fallback`; callers whose
    /// fallback is one of the bounds get "clamp" semantics for free.
    ///
    /// Exact whenever both bounds are exactly representable as `Double`
    /// (true for every `ClientLimits` bound, all `< 2^53`); for absurd bounds
    /// past `2^53` it still never traps, degrading to the nearer bound.
    static func clampedInt(_ value: Double, _ lower: Int, _ upper: Int, fallback: Int) -> Int {
        guard lower <= upper, value.isFinite else { return fallback }
        if value <= Double(lower) { return lower }
        if value >= Double(upper) { return upper }
        return Int(exactly: value.rounded(.towardZero)) ?? (value < 0 ? lower : upper)
    }

    /// Saturating milliseconds → nanoseconds for `Task.sleep`. Negative → 0,
    /// overflow → `.max` (sleeps effectively forever; the task stays
    /// cancellable, which is what every sleep site checks next).
    static func nanoseconds(ms: Int) -> UInt64 {
        guard ms > 0 else { return 0 }
        let value = UInt64(ms)
        return value > UInt64.max / 1_000_000 ? .max : value * 1_000_000
    }

    /// Saturating seconds → nanoseconds. Non-finite or negative → 0;
    /// anything past `cap` (default: one day) saturates instead of trapping.
    static func nanoseconds(seconds value: Double, cap: Double = 86_400) -> UInt64 {
        guard value.isFinite, cap.isFinite, cap >= 0 else { return 0 }
        let scaled = min(max(value, 0), cap) * 1_000_000_000
        guard scaled.isFinite else { return .max }
        if scaled >= Double(UInt64.max) { return .max }
        return UInt64(scaled)
    }

    /// `nil` when the range would trap (`lower > upper`) or is non-finite.
    /// Use before building any `ClosedRange` from server data (audit RC-5).
    static func range(_ lower: Double, _ upper: Double) -> ClosedRange<Double>? {
        guard lower.isFinite, upper.isFinite, lower <= upper else { return nil }
        return lower...upper
    }

    /// A number formatted for *display* (`formatBound`, `formatNumber`,
    /// `scaleValues`, `gameRewardsEndsIn`). Whole values inside `±1e15`
    /// render without a decimal point; everything else renders as-is.
    /// Display only — never feed the result back into JSON encoding.
    static func displayNumber(_ value: Double) -> String {
        if value.isFinite, value.rounded() == value, abs(value) < 1e15 {
            return String(Int(value))
        }
        return String(value)
    }
}
