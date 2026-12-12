import Foundation
import Testing

@testable import DigiaEngage

// INV-28 — Every trigger asks for its own chance; every denial settles honestly.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/PlaySession.swift:130-145
//   (triggerId: the explicit id wins, then the stamped payload id, then
//   cepCampaignId; blank means none — the SDK never invents one),
//   :147-164 (dropReason: only capReached/alreadyPlayed read frequency_capped;
//   notVerified/user-not-verified, notLive/campaign-not-live,
//   notInAudience, budgetUsed/budget-exhausted, chanceExpired map by name;
//   anything else — unknown or missing — is notEligible, never a cap).
//
// Claim: triggerId prefers the routing id, trims, and falls through blanks to
//   cepCampaignId; dropReason maps exactly the documented denyReasons and
//   nothing else to a cap.
// Proof: precedence/trim table + 10,000-case triggerId fuzz against the
//   selection rule + dropReason literal table + 5,000-case unknown-denial fuzz.
// Verdict: PROVEN (machine check below).

@Suite("INV-28 trigger identity and denial mapping", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv28TriggerDropReason {
    private func payload(cep: String = "cep-1", stamped: String? = nil) -> CEPTriggerPayload {
        let base = CEPTriggerPayload(cepCampaignId: cep, campaignKey: "k", cepMetadata: [:])
        guard let stamped else { return base }
        return base.stamped(presentationId: stamped)
    }

    @Test("triggerId prefers the routing id, then stamped, then cepCampaignId")
    func triggerPrecedence() {
        #expect(PlaySession.triggerId(of: payload(cep: "cep", stamped: "st"), presentationId: "ex") == "ex")
        #expect(PlaySession.triggerId(of: payload(cep: "cep", stamped: "st")) == "st")
        #expect(PlaySession.triggerId(of: payload(cep: "cep")) == "cep")
        #expect(PlaySession.triggerId(of: payload(cep: "cep", stamped: "st"), presentationId: "  ") == "st")
        #expect(PlaySession.triggerId(of: payload(cep: "cep", stamped: "  ")) == "cep")
        #expect(PlaySession.triggerId(of: payload(cep: "  cep  ")) == "cep")
        #expect(PlaySession.triggerId(of: payload(cep: "cep", stamped: "  st  ")) == "st")
        #expect(PlaySession.triggerId(of: payload(cep: "")) == "")
    }

    @Test("10k ids match the selection rule")
    func fuzzTriggerId() {
        var rng = InvProofRng(seed: 0x2811)
        let alphabet = ["a", "Z", "0", "_", "-", " ", "\t", "\n", "id", "CEP", "  x  ", ""]
        var violations: [String] = []
        for i in 0..<10_000 {
            func word() -> String {
                (0..<rng.range(0, 4)).map { _ in rng.pick(alphabet) }.joined()
            }
            let explicit = word()
            let stamped = word()
            let cep = word()
            let useExplicit = rng.bool()
            let useStamped = rng.bool()
            let got = PlaySession.triggerId(
                of: payload(cep: cep, stamped: useStamped ? stamped : nil),
                presentationId: useExplicit ? explicit : nil)
            let trim: (String) -> String = {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            var want = trim(cep)
            if useStamped, !trim(stamped).isEmpty { want = trim(stamped) }
            if useExplicit, !trim(explicit).isEmpty { want = trim(explicit) }
            if got != want {
                if violations.count < 5 {
                    violations.append("i=\(i) ex=\(explicit.debugDescription) st=\(stamped.debugDescription) cep=\(cep.debugDescription) want=\(want.debugDescription) got=\(got.debugDescription)")
                }
            }
        }
        #expect(violations.isEmpty, "INV-28 COUNTEREXAMPLE: \(violations)")
    }

    @Test("dropReason maps every documented denial and nothing else to a cap")
    func dropReasonTable() {
        let table: [(String?, DropReason)] = [
            ("capReached", .frequencyCapped),
            ("alreadyPlayed", .frequencyCapped),
            ("notVerified", .userNotVerified),
            ("notLive", .campaignNotLive),
            ("notInAudience", .notInAudience),
            ("budgetUsed", .budgetExhausted),
            ("chanceExpired", .chanceExpired),
            (nil, .notEligible),
            ("", .notEligible),
            ("busy", .notEligible),
            ("notFound", .notEligible),
            ("CAPREACHED", .notEligible),
            ("capreached", .notEligible),
            ("already_played", .notEligible),
        ]
        for (denied, want) in table {
            #expect(PlaySession.dropReason(forDenyReason: denied) == want,
                    "denyReason=\(String(describing: denied))")
        }
        // Only the two caps read as frequency-capped.
        for (denied, want) in table where want == .frequencyCapped {
            #expect(["capReached", "alreadyPlayed"].contains(denied!))
        }
    }

    @Test("5k unknown denials never read as a cap")
    func fuzzUnknownDenials() {
        var rng = InvProofRng(seed: 0x2812)
        let alphabet = ["a", "Z", "0", "_", " ", "cap", "Reached", "not", "Played", ":", "-"]
        var violations: [String] = []
        for i in 0..<5_000 {
            let n = rng.range(0, 24)
            let denied = (0..<n).map { _ in rng.pick(alphabet) }.joined()
            let known: Set<String> = ["capReached", "alreadyPlayed", "notVerified", "notLive",
                                      "notInAudience", "budgetUsed", "chanceExpired"]
            if known.contains(denied) { continue }
            if PlaySession.dropReason(forDenyReason: denied) != .notEligible {
                if violations.count < 5 {
                    violations.append("i=\(i) denied=\(denied.debugDescription)")
                }
            }
        }
        #expect(violations.isEmpty, "INV-28 COUNTEREXAMPLE: \(violations)")
    }
}
