import Foundation
import Testing
@testable import DigiaEngage

/// Boundary table for the shield's total numeric conversions.
///
/// Every test names the production line whose change fails it: revert the
/// named line to the trapping form (`Int(x)`, `UInt64(x) * k`, `a...b`) and
/// the test process crashes instead of failing — that crash *is* the signal.
@Suite("DigiaSafe total conversions")
struct DigiaSafeTests {
    // Production line: DigiaSafe.int's `Int(exactly: ...rounded(.towardZero))`.
    @Test("int is nil for non-finite and out-of-range, exact otherwise")
    func intBoundary() {
        #expect(DigiaSafe.int(.nan) == nil)
        #expect(DigiaSafe.int(.infinity) == nil)
        #expect(DigiaSafe.int(-.infinity) == nil)
        #expect(DigiaSafe.int(1e30) == nil)
        #expect(DigiaSafe.int(-1e30) == nil)
        #expect(DigiaSafe.int(Double(Int.max)) == nil) // 2^63, exactly unrepresentable
        #expect(DigiaSafe.int(9223372036854775807) == nil) // Int.max rounds to 2^63
        #expect(DigiaSafe.int(42.9) == 42)
        #expect(DigiaSafe.int(-42.9) == -42)
        #expect(DigiaSafe.int(0) == 0)
        #expect(DigiaSafe.int(-1) == -1)
    }

    // Production line: DigiaSafe.clampedInt's bound comparisons + fallback.
    @Test("clampedInt clamps before converting, falls back on non-finite")
    func clampedIntBoundary() {
        #expect(DigiaSafe.clampedInt(1e30, 0, 1_000, fallback: 0) == 1_000)
        #expect(DigiaSafe.clampedInt(-1e30, 0, 1_000, fallback: 0) == 0)
        #expect(DigiaSafe.clampedInt(.nan, 0, 1_000, fallback: 7) == 7)
        #expect(DigiaSafe.clampedInt(.infinity, 0, 1_000, fallback: 7) == 7)
        #expect(DigiaSafe.clampedInt(-5, 0, 1_000, fallback: 7) == 0)
        #expect(DigiaSafe.clampedInt(5.9, 0, 1_000, fallback: 7) == 5)
        #expect(DigiaSafe.clampedInt(1e30, 0, .max, fallback: 0) == .max)
    }

    // Production line: DigiaSafe.nanoseconds(ms:)'s saturating multiply.
    @Test("nanoseconds saturate instead of trapping or overflowing")
    func nanosecondsBoundary() {
        #expect(DigiaSafe.nanoseconds(ms: -1) == 0)
        #expect(DigiaSafe.nanoseconds(ms: 0) == 0)
        #expect(DigiaSafe.nanoseconds(ms: 700) == 700_000_000)
        #expect(DigiaSafe.nanoseconds(ms: .max) == .max)
        #expect(DigiaSafe.nanoseconds(seconds: .nan) == 0)
        #expect(DigiaSafe.nanoseconds(seconds: .infinity) == 0)
        #expect(DigiaSafe.nanoseconds(seconds: -5) == 0)
        #expect(DigiaSafe.nanoseconds(seconds: 1e30) == UInt64(86_400 * 1_000_000_000))
    }

    // Production line: DigiaSafe.range's lower <= upper + finiteness check.
    @Test("range is nil for inverted or non-finite bounds")
    func rangeBoundary() {
        #expect(DigiaSafe.range(300, 200) == nil)
        #expect(DigiaSafe.range(.nan, 100) == nil)
        #expect(DigiaSafe.range(0, .infinity) == nil)
        #expect(DigiaSafe.range(10, 10) == (10...10))
        #expect(DigiaSafe.range(0, 390) == (0...390))
    }

    // Production line: DigiaSafe.displayNumber's abs < 1e15 gate.
    @Test("displayNumber renders whole in-range values without decimals")
    func displayNumberBoundary() {
        #expect(DigiaSafe.displayNumber(5) == "5")
        #expect(DigiaSafe.displayNumber(5.5) == "5.5")
        #expect(DigiaSafe.displayNumber(1e30) == "1e+30")
        #expect(DigiaSafe.displayNumber(.nan) == "nan")
        #expect(DigiaSafe.displayNumber(.infinity) == "inf")
    }

    // Production line: JSONSafe.data's isValidJSONObject guard.
    @Test("JSONSafe refuses non-finite payloads, passes valid ones")
    func jsonSafeBoundary() {
        #expect(JSONSafe.data(["x": Double.nan]) == nil)
        #expect(JSONSafe.data(["x": -Double.infinity]) == nil)
        #expect(JSONSafe.data(["x": Double.infinity]) == nil)
        #expect(JSONSafe.data(["a": 1, "b": "x"]) != nil)
    }

    // Production line: the `DigiaSafe.int64` in `seekTargetMs`.
    @Test("a seek in a reel of absurd length lands at its end")
    func seekInAbsurdDuration() {
        #expect(seekTargetMs(fraction: 1, durationMs: .max) == .max)
        #expect(seekTargetMs(fraction: 0.5, durationMs: 10_000) == 5_000)
    }
}
