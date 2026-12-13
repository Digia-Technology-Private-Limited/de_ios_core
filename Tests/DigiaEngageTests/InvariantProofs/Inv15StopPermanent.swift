import Foundation
import Testing

@testable import DigiaEngage

// INV-15 — The permanent stop is permanent and idempotent.
//
// Evidence: frequency_manager.swift:99 (`stoppedAt != nil` denies before any
//   other gate), :131-137 (`recordStop`: the first timestamp wins, later
//   calls are no-ops), :199-204 (the manager records it only for
//   `stopOn: experienceCompleted`, idempotently).
//
// Claim:
//   (a) once stopped, `evaluate` denies for every (time, session, state)
//       probe — including session rotations and far-future times — while
//       `recordStop` keeps the first timestamp across non-monotonic clocks;
//   (b) unstopped states never report `.stopped` as the reason;
//   (c) at manager level, `recordCompleted` is a no-op without the exact
//       `stopOn` opt-in and idempotent with it.
// Proof: 10,000-case fuzz (a, b) + manager gate checks (c).
// Verdict: PROVEN (machine check below).

@Suite("INV-15 the permanent stop is permanent and idempotent", .serialized, .tags(.invariant, .unit, .frequency))
struct Inv15StopPermanent {
    @Test("10k fuzz: stopped denies everything; first timestamp wins")
    func fuzzStopPermanent() {
        var rng = InvProofRng(seed: 0x1515)
        var violations: [String] = []
        for i in 0..<10_000 {
            let policy = FrequencyPolicy(
                maxTotal: rng.bool() ? rng.range(1, 5) : nil,
                maxPerWindow: rng.bool()
                    ? FrequencyWindow(count: rng.range(1, 3), window: rng.pick(["session", "day", "week"]))
                    : nil,
                stopOn: "experienceCompleted")
            // Build arbitrary pre-stop history.
            var state: FrequencyState? = nil
            var t = Int64(rng.bound(1_000_000))
            for _ in 0..<rng.bound(5) {
                t += Int64(rng.bound(100_000))
                let s = "s\(rng.bound(3))"
                if FrequencyEvaluator.evaluate(policy, state, t, s).allow {
                    state = FrequencyEvaluator.recordShow(policy, state, t, s)
                }
            }
            // Stop (possibly twice, with a non-monotonic second clock).
            let firstStop = t + Int64(rng.bound(100_000))
            state = FrequencyEvaluator.recordStop(state, firstStop)
            let secondStop = firstStop + Int64(rng.range(-500_000, 500_000))
            state = FrequencyEvaluator.recordStop(state, secondStop)
            if state?.stoppedAt != firstStop {
                if violations.count < 5 {
                    violations.append("i=\(i): stoppedAt=\(state?.stoppedAt as Any) want first=\(firstStop)")
                }
                continue
            }
            // Post-stop: deny across time travel, session churn and shows.
            for _ in 0..<rng.range(1, 6) {
                t += Int64(rng.range(-1_000_000, 10_000_000_000))
                let s: String? = rng.bool() ? "s\(rng.bound(6))" : nil
                let res = FrequencyEvaluator.evaluate(policy, state, t, s)
                if res.allow || res.reason != .stopped {
                    if violations.count < 5 {
                        violations.append("i=\(i): post-stop allow=\(res.allow) reason=\(String(describing: res.reason)) t=\(t)")
                    }
                    break
                }
            }
        }
        #expect(violations.isEmpty, "INV-15 COUNTEREXAMPLE: \(violations)")
    }

    @Test("unstopped states never deny with .stopped")
    func unstoppedNeverStoppedReason() {
        var rng = InvProofRng(seed: 0x1516)
        var violations: [String] = []
        for i in 0..<10_000 {
            let policy = FrequencyPolicy(
                maxTotal: rng.range(1, 4),
                maxPerWindow: FrequencyWindow(count: rng.range(1, 3), window: rng.pick(["session", "day"])))
            var state: FrequencyState? = nil
            var t = Int64(rng.bound(1_000_000))
            for _ in 0..<rng.range(1, 6) {
                t += Int64(rng.bound(500_000))
                let s = "s\(rng.bound(3))"
                let res = FrequencyEvaluator.evaluate(policy, state, t, s)
                if res.reason == .stopped {
                    if violations.count < 5 { violations.append("i=\(i): .stopped without a stop") }
                    break
                }
                if res.allow { state = FrequencyEvaluator.recordShow(policy, state, t, s) }
            }
        }
        #expect(violations.isEmpty, "INV-15 COUNTEREXAMPLE: \(violations)")
    }

    @Test("manager recordCompleted gates on stopOn and is idempotent")
    func managerCompletedGate() {
        let storage = InvProofMemoryStore().scoped("frequency")
        var now: Int64 = 1_000
        var session = "s1"
        let manager = FrequencyManager(
            storage: storage,
            sessionIdProvider: { session }, clock: { now })

        // No stopOn → no-op (nothing persisted).
        manager.recordCompleted("a", FrequencyPolicy(maxTotal: 5))
        manager.recordCompleted("b", FrequencyPolicy(stopOn: "other"))
        #expect(storage.string(forKey: "a") == nil)
        #expect(storage.string(forKey: "b") == nil)
        #expect(manager.isAllowed(campaignKey: "a", policy: FrequencyPolicy(maxTotal: 5)))

        // With the opt-in: blocked forever after, first timestamp wins.
        let stop = FrequencyPolicy(stopOn: "experienceCompleted")
        #expect(manager.isAllowed(campaignKey: "c", policy: stop))
        manager.recordCompleted("c", stop)
        let firstRaw = storage.string(forKey: "c")
        now = 9_999
        session = "s2"
        manager.recordCompleted("c", stop)
        #expect(storage.string(forKey: "c") == firstRaw)
        for probe in 0..<50 {
            now += Int64(probe * 86_400_000)
            session = "s\(probe)"
            #expect(!manager.isAllowed(campaignKey: "c", policy: stop))
            #expect(manager.blockReason(campaignKey: "c", policy: stop) == .stopped)
        }
    }
}
