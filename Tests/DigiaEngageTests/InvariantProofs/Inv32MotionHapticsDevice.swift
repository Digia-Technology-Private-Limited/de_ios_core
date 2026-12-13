import Foundation
import Testing

@testable import DigiaEngage

// INV-32 — Motion rates clamp, haptics throttle, device pushes gate on change.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/device/GameSensors.swift:76-88
//   (clampedHz: missing/non-finite/non-positive reads the 30 Hz default, then
//   1…60; accelerometerMS2 converts g to m/s² with the sign match),
//   :170-179 (startAll validates every sensor before starting any),
//   device/GameHaptics.swift:44-54 (play fires unless disallowed or within the
//   30 ms throttle), GamePresenter.swift:676-685 (devicePushChanged: the slow
//   re-collect pushes only when the pushed subset changed).
//
// Claim: hz clamps into 1…60 defaulting to 30; acceleration converts with the
//   -9.81 factor; subscribe-all is all-or-nothing; haptics fire at most once
//   per 30 ms and never when disallowed; identical device pushes stay silent.
// Proof: 10,000-case clamp/convert fuzz + all-or-nothing fuzz + throttle
//   boundary pins + 5,000-case push-gate fuzz.
// Verdict: PROVEN (machine check below).

@Suite("INV-32 motion rates, haptic throttle, device push gate", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv32MotionHapticsDevice {
    private func modelHz(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, raw > 0 else { return 30 }
        return min(60, max(1, raw))
    }

    @Test("conversion factor matches Android units and sign")
    func conversionFactor() {
        #expect(GameMotionSource.gToMS2 == -9.81)
        #expect(GameMotionSource.defaultHz == 30)
        #expect(GameMotionSource.minHz == 1)
        #expect(GameMotionSource.maxHz == 60)
    }

    @Test("10k hz values clamp exactly; 5k vectors convert exactly")
    func fuzzHzAndConvert() {
        var rng = InvProofRng(seed: 0x3211)
        var violations: [String] = []
        let specials: [Double?] = [nil, .nan, .infinity, -.infinity, 0, -1, -100, 0.5, 1, 30, 60, 100, 1e9]
        for i in 0..<10_000 {
            let raw: Double? = i < specials.count ? specials[i] : Double(rng.range(-100, 20_000)) / 100.0
            if GameMotionSource.clampedHz(raw) != modelHz(raw) {
                if violations.count < 5 { violations.append("hz=\(String(describing: raw))") }
            }
        }
        for i in 0..<5_000 {
            let x = Double(rng.range(-200, 200)) / 100.0
            let y = Double(rng.range(-200, 200)) / 100.0
            let z = Double(rng.range(-200, 200)) / 100.0
            let got = GameMotionSource.accelerometerMS2(x: x, y: y, z: z)
            if got != (x * -9.81, y * -9.81, z * -9.81) {
                if violations.count < 5 { violations.append("i=\(i) v=(\(x),\(y),\(z))") }
            }
        }
        #expect(violations.isEmpty, "INV-32 COUNTEREXAMPLE: \(violations)")
    }

    @Test("2k subscribe-all cases: all-or-nothing against the availability set")
    func fuzzStartAll() {
        var rng = InvProofRng(seed: 0x3212)
        let pool = ["gyroscope", "accelerometer", "gravity", "lidar", ""]
        let available: Set<String> = ["gyroscope", "accelerometer"]
        var violations: [String] = []
        for i in 0..<2_000 {
            let source = GameMotionSource(isAvailable: { available.contains($0) })
            var events = 0
            let list = (0..<rng.range(0, 4)).map { _ in rng.pick(pool) }
            let got = source.startAll(sensors: list, hz: 30) { _ in events += 1 }
            let want = list.allSatisfy { available.contains($0) }
            if got != want {
                if violations.count < 5 { violations.append("i=\(i) list=\(list) got=\(got)") }
            }
            if want {
                if source.activeSensorNames != Set(list) {
                    if violations.count < 5 { violations.append("i=\(i): active=\(source.activeSensorNames)") }
                }
            } else if !source.activeSensorNames.isEmpty || events != 0 {
                if violations.count < 5 { violations.append("i=\(i): partial start \(source.activeSensorNames)") }
            }
            source.stopAll()
            if !source.activeSensorNames.isEmpty {
                if violations.count < 5 { violations.append("i=\(i): stopAll leaks") }
            }
        }
        #expect(violations.isEmpty, "INV-32 COUNTEREXAMPLE: \(violations)")
    }

    @Test("haptics throttle at 30 ms and gate on allowed")
    func hapticsThrottle() {
        var now = 0.0
        var fired: [GameHapticStyle] = []
        let haptics = GameHaptics(now: { now }, fire: { fired.append($0) }, isAllowed: { true })
        #expect(haptics.play(.light))
        now = 0.029
        #expect(!haptics.play(.light))
        now = 0.030
        #expect(haptics.play(.heavy))
        #expect(fired == [.light, .heavy])

        var now2 = 0.0
        var fired2 = 0
        let gated = GameHaptics(now: { now2 }, fire: { _ in fired2 += 1 }, isAllowed: { false })
        #expect(!gated.play(.success))
        now2 = 100
        #expect(!gated.play(.success))
        #expect(fired2 == 0)
        #expect(GameHaptics.throttleInterval == 0.030)
    }

    @Test("5k device pushes: silent exactly when unchanged")
    func fuzzDevicePushGate() {
        var rng = InvProofRng(seed: 0x3213)
        var violations: [String] = []
        for i in 0..<5_000 {
            func facts() -> [String: Any] {
                ["os": "18.\(rng.bound(4))", "tier": rng.pick(["high", "low"]),
                 "sound": rng.bool(), "thermal": rng.pick(["nominal", "fair"])]
            }
            let next = facts()
            let last: [String: Any]? = rng.bound(4) == 0 ? nil : (rng.bool() ? next : facts())
            let want: Bool = {
                guard let last else { return true }
                return !NSDictionary(dictionary: next).isEqual(to: last)
            }()
            if GamePresentation.devicePushChanged(next, from: last) != want {
                if violations.count < 5 { violations.append("i=\(i)") }
            }
        }
        #expect(GamePresentation.devicePushChanged(["a": 1], from: ["a": 1]) == false)
        #expect(GamePresentation.devicePushChanged(["a": 2], from: ["a": 1]) == true)
        #expect(violations.isEmpty, "INV-32 COUNTEREXAMPLE: \(violations)")
    }
}
