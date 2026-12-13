import Foundation
import Testing

@testable import DigiaEngage

// INV-29 — Taps open the stored chance; closing a floating entry settles it once.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/PlaySession.swift:166-180
//   (decideTap: a tap opens with the stored chance unless a game is visible —
//   busy — and live-test taps replace; no stored chance is missing_config),
//   :182-204 (decideAfterClose: playable keeps the entry with the fresh chance,
//   a failed call keeps the stored one, anything else hides; played keeps when
//   dismissAfterPlayed is false — floating only).
//
// Claim: decideTap opens exactly when a chance is stored and no game blocks
//   (live tests always open when a chance is stored); decideAfterClose keeps
//   playable (with the fresh chance), keeps failed (with the stored one),
//   keeps played only when dismissAfterPlayed is false, and hides
//   played/expired/none/refused otherwise.
// Proof: exhaustive tap matrix (visible × live × chance) + 10,000-case
//   after-close fuzz over (state × flag) against the documented mapping,
//   comparing full CloseDecision values.
// Verdict: PROVEN (machine check below).

@Suite("INV-29 tap and after-close decisions", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv29TapClose {
    private func chance(_ id: String = "c1") -> GrantedChance {
        GrantedChance(chanceId: id, expiresAt: nil, show: true)
    }

    @Test("tap matrix: stored chance plus a free surface opens")
    func tapMatrix() {
        for visible in [false, true] {
            for live in [false, true] {
                for stored in [false, true] {
                    let got = PlaySession.decideTap(
                        gameVisible: visible, isLiveTest: live,
                        chance: stored ? chance() : nil)
                    let want: TapDecision = {
                        if visible, !live { return .fail(reason: PlayDropReason.busy) }
                        guard stored else { return .fail(reason: PlayDropReason.missingConfig) }
                        return .open(chance())
                    }()
                    #expect(got == want, "visible=\(visible) live=\(live) stored=\(stored)")
                }
            }
        }
    }

    @Test("after-close pins: playable keeps fresh, failed keeps stored, rest hide")
    func afterClosePins() {
        #expect(PlaySession.decideAfterClose(.playable(chanceId: "n", expiresAt: "e"))
            == .keep(GrantedChance(chanceId: "n", expiresAt: "e", show: true)))
        #expect(PlaySession.decideAfterClose(.playable(chanceId: "n", expiresAt: nil), dismissAfterPlayed: false)
            == .keep(GrantedChance(chanceId: "n", expiresAt: nil, show: true)))
        for error in [GameOutcomeError.transport("x", timedOut: true),
                      .transport("x", timedOut: false),
                      .httpStatus(500),
                      .invalidResponse("bad")]
        {
            #expect(PlaySession.decideAfterClose(.failed(error)) == .keep(nil), "error=\(error)")
            #expect(PlaySession.decideAfterClose(.failed(error), dismissAfterPlayed: false) == .keep(nil))
        }
        for state in [ChanceStateResult.expired, .none, .refused(reason: "busy")] as [ChanceStateResult] {
            #expect(PlaySession.decideAfterClose(state) == .hide, "state=\(state)")
        }
        #expect(PlaySession.decideAfterClose(.played(chanceId: "c")) == .hide)
        #expect(PlaySession.decideAfterClose(.played(chanceId: "c"), dismissAfterPlayed: false) == .keep(nil))
    }

    @Test("10k after-close cases match the documented mapping exactly")
    func fuzzAfterClose() {
        var rng = InvProofRng(seed: 0x2911)
        var violations: [String] = []
        for i in 0..<10_000 {
            let id = "c\(rng.bound(5))-\(i)"
            let state: ChanceStateResult = {
                switch rng.bound(8) {
                case 0: return .playable(chanceId: id, expiresAt: rng.bool() ? "e\(i)" : nil)
                case 1: return .played(chanceId: id)
                case 2: return .expired
                case 3: return .none
                case 4: return .refused(reason: "r\(rng.bound(3))")
                case 5: return .failed(.transport("t", timedOut: rng.bool()))
                case 6: return .failed(.httpStatus(200 + rng.bound(400)))
                default: return .failed(.invalidResponse("v\(i)"))
                }
            }()
            let flag = rng.bool()
            let got = PlaySession.decideAfterClose(state, dismissAfterPlayed: flag)
            let want: CloseDecision = {
                if case .played = state, !flag { return .keep(nil) }
                switch state {
                case .playable(let cid, let exp): return .keep(GrantedChance(chanceId: cid, expiresAt: exp, show: true))
                case .failed: return .keep(nil)
                case .played, .expired, .none, .refused: return .hide
                }
            }()
            if got != want {
                if violations.count < 5 {
                    violations.append("i=\(i) state=\(state) flag=\(flag) want=\(want) got=\(got)")
                }
            }
        }
        #expect(violations.isEmpty, "INV-29 COUNTEREXAMPLE: \(violations)")
    }
}
