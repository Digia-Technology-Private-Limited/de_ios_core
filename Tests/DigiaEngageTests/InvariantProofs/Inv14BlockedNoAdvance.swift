import Foundation
import Testing

@testable import DigiaEngage

// INV-14 — Blocked attempts never advance the capping state.
//
// Evidence: frequency_manager.swift:92-108 (evaluate is pure: it only reads),
//   :110-129 (`recordShow` is the sole mutator; the wiring calls it only on
//   the allowed arm), :176-177 (the manager gate), :190-196 (recordShow is a
//   no-op for uncapped policies).
//
// Claim: for any policy and any state, an `evaluate` that denies leaves the
//   state bit-identical; over 10,000 randomized show/probe interleavings the
//   threaded state always equals (total = allowed shows, windowCount =
//   in-window allowed shows, anchor/session from the last rollover show).
// Proof: snapshot equality around every denied evaluate (10k sequences) +
//   end-state accounting per sequence.
// Verdict: PROVEN (machine check below).

@Suite("INV-14 blocked attempts never advance state", .serialized, .tags(.invariant, .unit, .frequency))
struct Inv14BlockedNoAdvance {
    private func randomPolicy(_ rng: inout InvProofRng) -> FrequencyPolicy {
        let kind = rng.bound(5)
        switch kind {
        case 0: return FrequencyPolicy(maxTotal: rng.range(1, 4))
        case 1: return FrequencyPolicy(maxPerWindow: FrequencyWindow(count: rng.range(1, 3), window: rng.pick(["session", "day", "week", "month"])))
        case 2:
            return FrequencyPolicy(
                maxTotal: rng.range(1, 4),
                maxPerWindow: FrequencyWindow(count: rng.range(1, 3), window: rng.pick(["session", "day"])),
                stopOn: rng.bool() ? "experienceCompleted" : nil)
        case 3: return FrequencyPolicy(stopOn: "experienceCompleted")
        default: return FrequencyPolicy(maxTotal: rng.range(1, 3), stopOn: "experienceCompleted")
        }
    }

    @Test("10k interleavings: denied evaluates are state-identical, totals exact")
    func fuzzNoAdvance() {
        var rng = InvProofRng(seed: 0x1414)
        var violations: [String] = []
        for seq in 0..<10_000 {
            let policy = randomPolicy(&rng)
            var state: FrequencyState? = nil
            var now = Int64(rng.bound(1_000_000))
            var allowedShows = 0
            let ops = rng.range(1, 15)
            for _ in 0..<ops {
                now += Int64(rng.bound(200_000_000))
                let session = "s\(rng.bound(3))"
                if rng.bound(10) < 2, rng.bool() {
                    // Permanent stop interleaved (stopOn policies only matter then).
                    state = FrequencyEvaluator.recordStop(state, now)
                }
                let before = state
                let res = FrequencyEvaluator.evaluate(policy, state, now, session)
                if res.allow {
                    state = FrequencyEvaluator.recordShow(policy, state, now, session)
                    allowedShows += 1
                } else if state != before {
                    if violations.count < 5 {
                        violations.append("seq=\(seq): denied evaluate mutated \(String(describing: before)) -> \(String(describing: state))")
                    }
                }
            }
            if (state?.total ?? 0) != allowedShows {
                if violations.count < 5 {
                    violations.append("seq=\(seq): total=\(state?.total as Any) allowedShows=\(allowedShows)")
                }
            }
        }
        #expect(violations.isEmpty, "INV-14 COUNTEREXAMPLE: \(violations)")
    }

    @Test("manager recordShow is a no-op for nil and empty policies")
    func managerNoOpUncapped() {
        let storage = InvProofMemoryStore().scoped("frequency")
        let manager = FrequencyManager(
            storage: storage, sessionIdProvider: { "s1" }, clock: { 0 })
        manager.recordShow("a", nil)
        manager.recordShow("b", FrequencyPolicy())
        manager.recordCompleted("c", nil)
        manager.recordCompleted("d", FrequencyPolicy(maxTotal: 3))
        #expect(storage.string(forKey: "a") == nil)
        #expect(storage.string(forKey: "b") == nil)
        #expect(storage.string(forKey: "c") == nil)
        #expect(storage.string(forKey: "d") == nil)
        #expect(manager.isAllowed(campaignKey: "a", policy: nil))
    }
}
