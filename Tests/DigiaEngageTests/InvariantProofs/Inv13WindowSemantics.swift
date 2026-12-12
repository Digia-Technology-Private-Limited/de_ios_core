import Foundation
import Testing

@testable import DigiaEngage

// INV-13 — Window semantics: session resets on rotation, time windows roll
// over exactly at their duration, unknown windows never cap.
//
// Evidence: frequency_manager.swift:103-107 (evaluate against the effective
//   window count), :139-149 (`isWindowExpired`: session compares ids, time
//   compares `now - anchor >= ms`, unknown units are always expired),
//   :14-21 (`FrequencyWindow.isSupported`), :118-128 (record re-anchors only
//   on rollover).
//
// Claim:
//   (a) session window, count 1: same session blocks, rotated/nil session
//       allows; windowCount resets to 1 and the stored session follows;
//   (b) day/week/month boundaries are exact: at anchor+ms-1 still capped,
//       at anchor+ms and anchor+ms+1 rolled over (count resets to 1,
//       anchor re-based), probed for count 1 and count 2;
//   (c) unknown units ("hour", "", "fortnight") behave as always-expired:
//       evaluate allows (absent other caps), `isSupported` is false, and
//       `recordShow` never accumulates;
//   (d) 10,000 randomized (unit × count × anchor × now × session) cases agree
//       with the boundary model.
// Proof: exhaustive boundary sweep (a–c) + 10k fuzz (d).
// Verdict: PROVEN (machine check below).

@Suite("INV-13 window semantics are exact at every boundary", .serialized, .tags(.invariant, .unit, .frequency))
struct Inv13WindowSemantics {
    private let hour: Int64 = 3_600_000
    private let day: Int64 = 86_400_000

    @Test("session window rotates exactly with the session id")
    func sessionExactness() {
        let p = FrequencyPolicy(maxPerWindow: FrequencyWindow(count: 1, window: "session"))
        // First show in s1.
        var s = FrequencyEvaluator.recordShow(p, nil, 0, "s1")
        #expect(!FrequencyEvaluator.evaluate(p, s, hour, "s1").allow) // same → capped
        #expect(FrequencyEvaluator.evaluate(p, s, hour, "s2").allow) // rotated → open
        #expect(FrequencyEvaluator.evaluate(p, s, hour, nil).allow) // lost session → open
        // Showing in s2 resets the count and follows the session.
        s = FrequencyEvaluator.recordShow(p, s, hour, "s2")
        #expect(s.windowCount == 1)
        #expect(s.sessionId == "s2")
        #expect(s.total == 2)
        #expect(!FrequencyEvaluator.evaluate(p, s, 2 * hour, "s2").allow)
        // Nil session ids: nil→nil is the same session (blocked); nil→id rotates.
        var n = FrequencyEvaluator.recordShow(p, nil, 0, nil)
        #expect(!FrequencyEvaluator.evaluate(p, n, 1, nil).allow)
        #expect(FrequencyEvaluator.evaluate(p, n, 1, "s9").allow)
        n = FrequencyEvaluator.recordShow(p, n, 1, "s9")
        #expect(n.sessionId == "s9" && n.windowCount == 1)
    }

    @Test("day/week/month roll over exactly at anchor + duration", arguments: [
        ("day", Int64(86_400_000)),
        ("week", Int64(7 * 86_400_000)),
        ("month", Int64(30 * 86_400_000)),
    ])
    func timeBoundary(window: String, ms: Int64) {
        for count in [1, 2] {
            let p = FrequencyPolicy(maxPerWindow: FrequencyWindow(count: count, window: window))
            var s: FrequencyState? = nil
            for _ in 0..<count {
                s = FrequencyEvaluator.recordShow(p, s, 1_000, "s1")
            }
            let anchored = s!
            #expect(!FrequencyEvaluator.evaluate(p, anchored, 1_000 + ms - 1, "s1").allow)
            #expect(FrequencyEvaluator.evaluate(p, anchored, 1_000 + ms, "s1").allow)
            #expect(FrequencyEvaluator.evaluate(p, anchored, 1_000 + ms + 1, "s1").allow)
            // Rollover re-anchors and resets the count to 1.
            let rolled = FrequencyEvaluator.recordShow(p, anchored, 1_000 + ms, "s1")
            #expect(rolled.windowCount == 1)
            #expect(rolled.windowAnchorAt == 1_000 + ms)
            #expect(rolled.total == anchored.total + 1)
            // …while a show inside the window accumulates without re-anchoring.
            let inner = FrequencyEvaluator.recordShow(p, anchored, 1_000 + ms - 1, "s1")
            #expect(inner.windowCount == anchored.windowCount + 1)
            #expect(inner.windowAnchorAt == anchored.windowAnchorAt)
        }
    }

    @Test("unknown units never cap and are flagged unsupported", arguments: ["hour", "", "fortnight", "DAY"])
    func unknownWindowNeverCaps(unit: String) {
        let w = FrequencyWindow(count: 2, window: unit)
        #expect(!w.isSupported)
        let p = FrequencyPolicy(maxPerWindow: w)
        var s: FrequencyState? = nil
        // Ten rapid shows: always allowed, never accumulating a block.
        for t in 0..<10 {
            #expect(FrequencyEvaluator.evaluate(p, s, Int64(t), "s1").allow)
            s = FrequencyEvaluator.recordShow(p, s, Int64(t), "s1")
        }
        #expect(FrequencyEvaluator.evaluate(p, s, 1_000_000, "s1").allow)
        #expect(s?.windowCount == 1)
    }

    @Test("10k randomized unit×count×anchor×now×session cases match the model")
    func fuzzWindows() {
        var rng = InvProofRng(seed: 0x1313)
        let units = ["session", "day", "week", "month", "hour", ""]
        let durations: [String: Int64] = ["day": day, "week": 7 * day, "month": 30 * day]
        var violations: [String] = []
        for i in 0..<10_000 {
            let unit = rng.pick(units)
            let count = rng.range(1, 4)
            let p = FrequencyPolicy(maxPerWindow: FrequencyWindow(count: count, window: unit))
            let anchorSession: String? = rng.bool() ? "s\(rng.bound(3))" : nil
            let anchor = Int64(rng.bound(1_000_000))
            var s = FrequencyEvaluator.recordShow(p, nil, anchor, anchorSession)
            // Extra in-window shows to reach a chosen fill level.
            let fill = rng.bound(count + 1)
            for k in 0..<fill {
                s = FrequencyEvaluator.recordShow(p, s, anchor + Int64(k), anchorSession)
            }
            let nowSession: String? = rng.bool() ? anchorSession : "s\(3 + rng.bound(3))"
            let now = anchor + Int64(rng.range(0, 40)) * day + Int64(rng.bound(3_600_000))

            let got = FrequencyEvaluator.evaluate(p, s, now, nowSession).allow

            // Independent model (no implementation state consulted).
            let supportedCount = (unit == "session" || durations[unit] != nil) ? (1 + fill) : 1
            let expired: Bool
            if unit == "session" {
                expired = (anchorSession != nowSession)
            } else if let ms = durations[unit] {
                expired = (now - anchor >= ms)
            } else {
                expired = true
            }
            let effective = expired ? 0 : supportedCount
            let want = effective < count
            let storedSessionOk = unit != "session" || s.sessionId == anchorSession
            if got != want || s.windowCount != supportedCount || !storedSessionOk, violations.count < 5 {
                violations.append(
                    "i=\(i) unit=\(unit) count=\(count) fill=\(fill) anchor=\(anchor) now=\(now) " +
                    "sess=\(anchorSession ?? "nil")->\(nowSession ?? "nil"): got=\(got) want=\(want)")
            }
        }
        #expect(violations.isEmpty, "INV-13 COUNTEREXAMPLE: \(violations)")
    }
}
