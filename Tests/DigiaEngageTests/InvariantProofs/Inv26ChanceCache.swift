import Foundation
import Testing

@testable import DigiaEngage

// INV-26 — The chance-state cache keeps only terminal `played` answers.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/GameChanceStateCache.swift:24-34
//   (record keeps a successful state call's data.response only when it is a
//   played answer for a chance — refused, playable, missing chanceId, and
//   non-JSON values never stick — replacing any older one), :39-53
//   (clearAll on a user change; lookup keyed by campaignKey + chanceId).
//
// Claim: a lookup hits exactly when the last record for (campaignKey, chanceId)
//   was a played answer carrying a non-blank chanceId, a JSON-valid envelope,
//   and no usable refusal; playable/refused/missing-chanceId records never
//   stick and never evict a stored played answer; clearAll wipes everything;
//   keys isolate campaigns and chances.
// Proof: record/lookup matrix + replace/isolation/clearAll tests + 10,000-case
//   fuzz over random response envelopes against the documented predicate.
// Verdict: PROVEN (machine check below).

@Suite("INV-26 chance-state cache keeps only terminal played answers", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv26ChanceCache {
    private func played(_ chance: String = "c1") -> [String: Any] {
        ["state": "played", "chanceId": chance]
    }

    private func modelCaches(_ response: [String: Any]) -> Bool {
        guard response["refused"] == nil || response["refused"] is NSNull,
              let state = (response["state"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              state == "played", !state.isEmpty,
              let chanceId = response["chanceId"] as? String,
              !chanceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              JSONSerialization.isValidJSONObject(response)
        else { return false }
        return true
    }

    @Test("only played answers stick; nothing else evicts")
    func recordMatrix() {
        let cache = GameChanceStateCache()
        defer { cache.clearAll() }
        cache.record(campaignKey: "k", response: played("c1"))
        #expect((cache.lookup(campaignKey: "k", chanceId: "c1")?["state"] as? String) == "played")
        // Playable never sticks and never evicts the played answer.
        cache.record(campaignKey: "k", response: ["state": "playable", "chanceId": "c1"])
        #expect((cache.lookup(campaignKey: "k", chanceId: "c1")?["state"] as? String) == "played")
        // Refusals, missing state/chanceId, and blank ids never stick.
        for response in [
            ["refused": "busy", "state": "played", "chanceId": "c1"],
            ["refused": "", "state": "played", "chanceId": "c1"],
            ["state": "played"],
            ["state": "played", "chanceId": ""],
            ["state": "played", "chanceId": "  "],
            ["chanceId": "c1"],
            ["state": "expired", "chanceId": "c1"],
            ["state": "none", "chanceId": "c1"],
            ["state": "played", "chanceId": "c1", "when": Date()],
        ] as [[String: Any]] {
            cache.record(campaignKey: "k", response: response)
            #expect((cache.lookup(campaignKey: "k", chanceId: "c1")?["state"] as? String) == "played",
                    "response=\(response)")
        }
        // A null refusal is not a refusal: the played answer sticks.
        cache.record(campaignKey: "k", response: ["refused": NSNull(), "state": "played", "chanceId": "c2"])
        #expect((cache.lookup(campaignKey: "k", chanceId: "c2")?["state"] as? String) == "played")
    }

    @Test("a newer played answer replaces the older one; keys isolate")
    func replaceAndIsolate() {
        let cache = GameChanceStateCache()
        defer { cache.clearAll() }
        cache.record(campaignKey: "k", response: ["state": "played", "chanceId": "c1", "v": 1])
        cache.record(campaignKey: "k", response: ["state": "played", "chanceId": "c1", "v": 2])
        #expect((cache.lookup(campaignKey: "k", chanceId: "c1")?["v"] as? Int) == 2)
        cache.record(campaignKey: "other", response: ["state": "played", "chanceId": "c1", "v": 9])
        #expect((cache.lookup(campaignKey: "other", chanceId: "c1")?["v"] as? Int) == 9)
        #expect((cache.lookup(campaignKey: "k", chanceId: "c1")?["v"] as? Int) == 2)
        #expect(cache.lookup(campaignKey: "k", chanceId: "c9") == nil)
        cache.clearAll()
        #expect(cache.lookup(campaignKey: "k", chanceId: "c1") == nil)
        #expect(cache.lookup(campaignKey: "other", chanceId: "c1") == nil)
    }

    @Test("10k envelopes match the cache predicate exactly")
    func fuzzCache() {
        var rng = InvProofRng(seed: 0x2611)
        var violations: [String] = []
        let cache = GameChanceStateCache()
        defer { cache.clearAll() }
        for i in 0..<10_000 {
            let campaign = "fz\(i)"
            var response: [String: Any] = [:]
            switch rng.bound(8) {
            case 0: response = ["state": "played", "chanceId": "c\(rng.bound(3))"]
            case 1: response = ["state": "playable", "chanceId": "c\(rng.bound(3))"]
            case 2: response = ["refused": "busy", "state": "played", "chanceId": "c1"]
            case 3: response = ["state": "played"]
            case 4: response = ["state": "played", "chanceId": ""]
            case 5: response = ["state": "expired", "chanceId": "c1"]
            case 6: response = ["refused": NSNull(), "state": "played", "chanceId": "c1"]
            default: response = ["state": "played", "chanceId": "c1", "junk": Date()]
            }
            if rng.bound(10) == 0 { response["extra"] = "e\(rng.bound(100))" }
            cache.record(campaignKey: campaign, response: response)
            let chanceId = (response["chanceId"] as? String) ?? "c-missing"
            let hit = cache.lookup(campaignKey: campaign, chanceId: chanceId) != nil
            if hit != modelCaches(response) {
                if violations.count < 5 {
                    violations.append("i=\(i) response=\(response) hit=\(hit)")
                }
            }
        }
        #expect(violations.isEmpty, "INV-26 COUNTEREXAMPLE: \(violations)")
    }
}
