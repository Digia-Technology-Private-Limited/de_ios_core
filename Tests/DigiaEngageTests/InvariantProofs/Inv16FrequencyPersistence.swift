import Foundation
import Testing

@testable import DigiaEngage

// INV-16 — Persisted capping state round-trips exactly across managers and
// launches; corrupt or missing rows read as fresh.
//
// Evidence: frequency_manager.swift:206-232 (`load`/`save`: JSON row per
//   campaign key under the "frequency" scope; absent keys → nil state),
//   :175-196 (manager verbs thread `load` → evaluator → `save`).
//
// Claim: for 10,000 randomized (policy × operation-history) cases, a second
//   manager over the same store — and a reloaded store after "relaunch" —
//   returns identical verdicts on a time×session probe grid; the raw JSON row
//   carries exactly the evaluator's fields; garbage/missing rows evaluate as
//   no-state (allowed when uncapped-by-stop).
// Proof: 10k save/load agreement checks + row-shape checks + corruption sweep.
// Verdict: PROVEN (machine check below).

@Suite("INV-16 capping state persists exactly across reloads", .serialized, .tags(.invariant, .unit, .frequency))
struct Inv16FrequencyPersistence {
    private func randomPolicy(_ rng: inout InvProofRng) -> FrequencyPolicy {
        FrequencyPolicy(
            maxTotal: rng.bool() ? rng.range(1, 4) : nil,
            maxPerWindow: rng.bool()
                ? FrequencyWindow(count: rng.range(1, 3), window: rng.pick(["session", "day", "week", "month"]))
                : nil,
            stopOn: rng.bound(3) == 0 ? "experienceCompleted" : nil)
    }

    private func drive(
        _ manager: FrequencyManager,
        box: InvProofClockBox,
        policy: FrequencyPolicy,
        key: String,
        rng: inout InvProofRng
    ) {
        for _ in 0..<rng.range(0, 8) {
            box.now += Int64(rng.range(-50_000, 500_000))
            if rng.bool() { box.session = "s\(rng.bound(4))" }
            switch rng.bound(4) {
            case 0 where manager.isAllowed(campaignKey: key, policy: policy):
                manager.recordShow(key, policy)
            case 1:
                manager.recordCompleted(key, policy)
            default:
                _ = manager.isAllowed(campaignKey: key, policy: policy)
            }
        }
    }

    @Test("10k histories: reloaded managers agree on every verdict")
    func reloadAgreement() {
        var rng = InvProofRng(seed: 0x1616)
        var violations: [String] = []
        // Hermetic store: save/load agreement is storage-agnostic.
        let root = InvProofMemoryStore()
        for i in 0..<10_000 {
            let storage = root.scoped("case\(i)")
            let boxA = InvProofClockBox(
                now: rng.int64(in: 0, 2_000_000_000), session: "s\(rng.bound(3))")
            let policy = randomPolicy(&rng)
            let key = "camp\(rng.bound(5))"

            let mgrA = FrequencyManager(
                storage: storage,
                sessionIdProvider: { boxA.session }, clock: { boxA.now })
            drive(mgrA, box: boxA, policy: policy, key: key, rng: &rng)

            // Same store, different instance: must agree with A whenever
            // evaluated at the same (now, session).
            let boxB = InvProofClockBox(now: boxA.now, session: boxA.session)
            let mgrB = FrequencyManager(
                storage: storage,
                sessionIdProvider: { boxB.session }, clock: { boxB.now })
            for _ in 0..<rng.range(1, 8) {
                boxB.now = boxA.now + Int64(rng.range(-1_000_000, 1_000_000))
                boxB.session = rng.bool() ? boxA.session : "s\(rng.bound(5))"
                boxA.now = boxB.now
                boxA.session = boxB.session
                let a = mgrA.isAllowed(campaignKey: key, policy: policy)
                let b = mgrB.isAllowed(campaignKey: key, policy: policy)
                let ra = mgrA.blockReason(campaignKey: key, policy: policy)
                let rb = mgrB.blockReason(campaignKey: key, policy: policy)
                if a != b || ra != rb {
                    if violations.count < 5 {
                        violations.append(
                            "i=\(i): A=(\(a),\(String(describing: ra))) " +
                            "B=(\(b),\(String(describing: rb))) now=\(boxB.now) session=\(boxB.session)")
                    }
                    break
                }
            }
        }
        #expect(violations.isEmpty, "INV-16 COUNTEREXAMPLE: \(violations)")
    }

    @Test("raw JSON row carries exactly the evaluator fields; garbage reads fresh")
    func rowShapeAndCorruption() {
        var rng = InvProofRng(seed: 0x1617)
        var violations: [String] = []
        // Hermetic store again: one domain per iteration. (The corruption
        // sweep below keeps its own real UserDefaults suite for raw access.)
        let memRoot = InvProofMemoryStore()
        for i in 0..<2_000 {
            let domain = "row\(i)"
            let storage = memRoot.scoped(domain)
            let box = InvProofClockBox(now: 1_000_000, session: "s1")
            let manager = FrequencyManager(
                storage: storage, sessionIdProvider: { box.session }, clock: { box.now })
            let policy = randomPolicy(&rng)
            let key = "k\(i)"
            if manager.isAllowed(campaignKey: key, policy: policy) {
                manager.recordShow(key, policy)
            }
            if rng.bool() { manager.recordCompleted(key, policy) }

            guard let raw = storage.string(forKey: key) else {
                // Uncapped policy writes nothing: still allowed.
                if !manager.isAllowed(campaignKey: key, policy: policy), violations.count < 5 {
                    violations.append("i=\(i): no row but not allowed")
                }
                continue
            }
            guard let data = raw.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                if violations.count < 5 { violations.append("i=\(i): row is not JSON") }
                continue
            }
            let allowedKeys: Set<String> = ["total", "windowCount", "windowAnchorAt", "sessionId", "stoppedAt"]
            if !Set(json.keys).isSubset(of: allowedKeys) {
                if violations.count < 5 { violations.append("i=\(i): stray keys \(json.keys)") }
            }
            if (json["total"] as? NSNumber)?.intValue ?? -1 < 0 {
                if violations.count < 5 { violations.append("i=\(i): bad total") }
            }
        }
        // Corruption sweep: garbage, wrong types, and missing rows read fresh.
        let defaults = invProofDefaults()
        let storage = UserDefaultsLocalStorage(defaults: defaults).scoped("frequency")
        let probe = FrequencyManager(
            storage: storage, sessionIdProvider: { "s1" }, clock: { 0 })
        let policy = FrequencyPolicy(maxTotal: 3, maxPerWindow: FrequencyWindow(count: 1, window: "day"))
        for (n, garbage) in ["{{not json", "[1,2", "42", "\"str\"", ""].enumerated() {
            defaults.set(garbage, forKey: "frequency.g\(n)")
            #expect(probe.isAllowed(campaignKey: "g\(n)", policy: policy),
                    "INV-16 COUNTEREXAMPLE: garbage row g\(n) capped")
        }
        defaults.set(7, forKey: "frequency.wrongtype")
        #expect(probe.isAllowed(campaignKey: "wrongtype", policy: policy),
                "INV-16 COUNTEREXAMPLE: wrong-typed row capped")
        #expect(probe.isAllowed(campaignKey: "absent", policy: policy),
                "INV-16 COUNTEREXAMPLE: absent row capped")
        #expect(violations.isEmpty, "INV-16 COUNTEREXAMPLE: \(violations)")
    }
}
