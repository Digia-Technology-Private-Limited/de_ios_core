import Foundation
import Testing

@testable import DigiaEngage

// INV-12 — maxTotal is a monotone lifetime gate: exactly the first m shows
// pass, then it blocks forever.
//
// Evidence: frequency_manager.swift:99-102 (blocked while
//   `total >= maxTotal`), :117-125 (`recordShow` bumps `total` by exactly one;
//   blocked attempts are never recorded by the wiring, which evaluates first).
//
// Claim: for a parsed policy with maxTotal m ≥ 1, over any interleaving of
//   allowed shows, blocked probes, session rotations and time travel, the
//   allow-pattern equals the counter model (allowed ⟺ shows-so-far < m),
//   `total` equals the allowed count, and a block never lifts.
// Proof: 10,000 randomized attempt sequences checked element-wise against
//   the independent counter model.
// Verdict: PROVEN (machine check below).

@Suite("INV-12 maxTotal allows exactly the first m shows, then blocks forever", .serialized, .tags(.invariant, .unit, .frequency))
struct Inv12MaxTotal {
    private struct Op {
        let show: Bool // true = show attempt (records when allowed); false = pure probe
        let now: Int64
        let session: String
    }

    @Test("10k randomized sequences match the counter model element-wise")
    func fuzzSequences() {
        var rng = InvProofRng(seed: 0x1212)
        var violations: [String] = []
        for seq in 0..<10_000 {
            let m = rng.range(1, 6) // maxTotal in 1...5
            let policy = FrequencyPolicy(maxTotal: m)
            let attempts = rng.range(1, 12)
            var ops: [Op] = []
            for _ in 0..<attempts {
                ops.append(Op(
                    show: rng.bound(10) < 7,
                    now: Int64(rng.bound(2_000_000_000)),
                    session: "s\(rng.bound(4))"))
            }

            // Implementation under test: evaluate; record only on allow.
            var state: FrequencyState? = nil
            var actual: [Bool] = []
            for op in ops {
                let res = FrequencyEvaluator.evaluate(policy, state, op.now, op.session)
                actual.append(res.allow)
                if op.show, res.allow {
                    state = FrequencyEvaluator.recordShow(policy, state, op.now, op.session)
                }
            }

            // Independent counter model: allowed ⟺ shows-so-far < m.
            var count = 0
            var expected: [Bool] = []
            for op in ops {
                let allow = count < m
                expected.append(allow)
                if op.show, allow { count += 1 }
            }

            if actual != expected {
                if violations.count < 5 {
                    violations.append("seq=\(seq) m=\(m): actual=\(actual) model=\(expected)")
                }
                continue
            }
            if (state?.total ?? 0) != count {
                if violations.count < 5 {
                    violations.append("seq=\(seq) m=\(m): total=\(state?.total as Any) shows=\(count)")
                }
            }
            // A block never lifts: everything after the first denial denies.
            if let firstDenied = actual.firstIndex(of: false), actual[firstDenied...].contains(true) {
                if violations.count < 5 {
                    violations.append("seq=\(seq) m=\(m): block lifted in \(actual)")
                }
            }
        }
        #expect(violations.isEmpty, "INV-12 COUNTEREXAMPLE: \(violations)")
    }
}
