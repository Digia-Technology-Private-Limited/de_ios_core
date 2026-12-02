import Foundation
import Testing

@testable import DigiaEngage

// INV-27 — Play admits one grant per campaign (and one direct overall); mapping is exact.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/PlaySession.swift:36-59
//   (admit: a direct trigger is busy while a game shows or a direct grant is in
//   flight; any trigger is busy while its campaign's grant is in flight; a live
//   test is never busy; an admitted request holds both guards until release),
//   :61-128 (request: busy drops without calling; blank identity/triggerId is
//   missing_config; the grant body carries triggerId/testInvocationId/deviceId;
//   granted+show opens direct and shows entries, granted without show on direct
//   is not_shown; denials, timeouts, transport failures, and bad payloads map
//   to their own drop reasons).
//
// Claim: admit returns busy exactly for the documented busy shapes and holds
//   the per-campaign and direct guards until the request settles; request maps
//   every grant/deny/failure shape to its documented PlayDecision; missing
//   identity or triggerId never touches the backend.
// Proof: 10,000-case admit-sequence fuzz against a guard model + grant/deny/
//   failure mapping matrix (each on a fresh session) + hold-until-settled and
//   live-test header pins on a counting source.
// Verdict: PROVEN (machine check below).

@Suite("INV-27 play admission and grant mapping", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv27PlayAdmit {
    private final class Inv27Source: GameOutcomeSource, @unchecked Sendable {
        var handler: (GrantChanceRequest) -> GrantChanceResult = { _ in .failure(.transport("down")) }
        private(set) var calls = 0
        private(set) var last: GrantChanceRequest?
        func grantChance(_ request: GrantChanceRequest) async -> GrantChanceResult {
            calls += 1
            last = request
            return handler(request)
        }
        func state(campaignKey: String, testInvocationId: String?, chanceId: String?) async -> ChanceStateResult {
            .none
        }
        func getRewards() async -> Result<GameRewardsResponse, GameOutcomeError> {
            .failure(.transport("down"))
        }
    }

    private func session(_ source: Inv27Source, userId: String? = "u1") -> PlaySession {
        PlaySession(source: source, identity: {
            guard let userId else { return nil }
            return PlayIdentity(userId: userId, userHash: nil, deviceId: "d1")
        })
    }

    private func request(
        campaign: String = "camp",
        trigger: String = "t1",
        test: String? = nil,
        direct: Bool = true,
        busy: Bool = false
    ) -> PlayRequest {
        PlayRequest(campaignKey: campaign, triggerId: trigger, testInvocationId: test,
                    direct: direct, isGameBusy: { busy })
    }

    @Test("10k admit sequences match the guard model")
    func fuzzAdmit() {
        var rng = InvProofRng(seed: 0x2711)
        var violations: [String] = []
        for i in 0..<10_000 {
            let source = Inv27Source()
            let play = session(source)
            var inFlight = Set<String>()
            var directHeld = false
            let steps = rng.range(1, 7)
            for s in 0..<steps {
                let campaign = "c\(rng.bound(3))"
                let direct = rng.bool()
                let test = rng.bound(6) == 0
                let gameBusy = rng.bool()
                let got = play.admit(campaignKey: campaign, direct: direct,
                                     testSend: test, isGameBusy: { gameBusy })
                let wantBusy: Bool = {
                    if direct, !test, gameBusy { return true }
                    if direct, !test, directHeld { return true }
                    if inFlight.contains(campaign) { return true }
                    return false
                }()
                let gotBusy: Bool = {
                    if case .busy = got { return true }
                    return false
                }()
                if gotBusy != wantBusy {
                    if violations.count < 5 {
                        violations.append("i=\(i).\(s) camp=\(campaign) direct=\(direct) test=\(test) busy=\(gameBusy) wantBusy=\(wantBusy)")
                    }
                    break
                }
                if !wantBusy {
                    inFlight.insert(campaign)
                    if direct, !test { directHeld = true }
                }
            }
        }
        #expect(violations.isEmpty, "INV-27 COUNTEREXAMPLE: \(violations)")
    }

    @Test("admit holds the guards until the request settles")
    func admitHoldsUntilSettled() async {
        let source = Inv27Source()
        source.handler = { _ in .granted(GrantedChance(chanceId: "c1", expiresAt: nil, show: true)) }
        let play = session(source)
        #expect({
            if case .open = play.admit(campaignKey: "camp", direct: true, testSend: false, isGameBusy: { false }) {
                return true
            }
            return false
        }())
        // The held campaign drops busy without touching the backend.
        let busy = await play.request(request())
        #expect(busy == .drop(reason: PlayDropReason.busy, denyReason: nil, events: []))
        #expect(source.calls == 0)
    }

    @Test("grant shapes map to their documented decisions")
    func grantMapping() async {
        // Granted with show on direct opens.
        do {
            let source = Inv27Source()
            source.handler = { _ in .granted(GrantedChance(chanceId: "c1", expiresAt: "e", show: true)) }
            let decision = await session(source).request(request())
            #expect(decision == .open(GrantedChance(chanceId: "c1", expiresAt: "e", show: true)))
        }
        // Granted without show on direct is not_shown.
        do {
            let source = Inv27Source()
            source.handler = { _ in .granted(GrantedChance(chanceId: "c1", expiresAt: nil, show: false)) }
            let decision = await session(source).request(request())
            #expect(decision == .drop(reason: PlayDropReason.notShown, denyReason: nil, events: []))
        }
        // Non-direct entries show whenever granted, with or without show.
        for show in [true, false] {
            let source = Inv27Source()
            source.handler = { _ in .granted(GrantedChance(chanceId: "c1", expiresAt: nil, show: show)) }
            let decision = await session(source).request(request(direct: false))
            #expect(decision == .showEntry(GrantedChance(chanceId: "c1", expiresAt: nil, show: show)))
        }
        // Denials carry the server reason.
        do {
            let source = Inv27Source()
            source.handler = { _ in .denied(reason: "capReached") }
            let decision = await session(source).request(request())
            #expect(decision == .drop(reason: PlayDropReason.denied, denyReason: "capReached", events: []))
        }
        // Failures map by kind; timeouts stay distinct from network.
        let failures: [(GameOutcomeError, String)] = [
            (.transport("boom", timedOut: true), PlayDropReason.timeout),
            (.transport("boom", timedOut: false), PlayDropReason.network),
            (.httpStatus(500), PlayDropReason.network),
            (.invalidResponse("bad"), PlayDropReason.invalidResponse),
        ]
        for (error, reason) in failures {
            let source = Inv27Source()
            source.handler = { _ in .failure(error) }
            let decision = await session(source).request(request())
            #expect(decision == .drop(reason: reason, denyReason: nil, events: []), "error=\(error)")
        }
    }

    @Test("missing identity or triggerId drops without touching the backend")
    func missingConfig() async {
        let noIdentity = Inv27Source()
        let d1 = await session(noIdentity, userId: nil).request(request())
        #expect(d1 == .drop(reason: PlayDropReason.missingConfig, denyReason: nil, events: []))
        let blankUser = Inv27Source()
        let d2 = await session(blankUser, userId: "  ").request(request())
        #expect(d2 == .drop(reason: PlayDropReason.missingConfig, denyReason: nil, events: []))
        let blankTrigger = Inv27Source()
        let d3 = await session(blankTrigger).request(request(trigger: "   "))
        #expect(d3 == .drop(reason: PlayDropReason.missingConfig, denyReason: nil, events: []))
        #expect(noIdentity.calls == 0)
        #expect(blankUser.calls == 0)
        #expect(blankTrigger.calls == 0)
    }

    @Test("live tests bypass busy and carry invocation plus device id")
    func liveTest() async {
        let source = Inv27Source()
        var seen: GrantChanceRequest?
        source.handler = {
            seen = $0
            return .granted(GrantedChance(chanceId: "c1", expiresAt: nil, show: true))
        }
        let decision = await session(source).request(request(test: "inv-1", busy: true))
        #expect(decision == .open(GrantedChance(chanceId: "c1", expiresAt: nil, show: true)))
        #expect(seen?.testInvocationId == "inv-1")
        #expect(seen?.deviceId == "d1")
        #expect(seen?.triggerId == "t1")
        #expect(seen?.userId == "u1")

        let organic = Inv27Source()
        var seenOrganic: GrantChanceRequest?
        organic.handler = {
            seenOrganic = $0
            return .granted(GrantedChance(chanceId: "c1", expiresAt: nil, show: true))
        }
        _ = await session(organic).request(request())
        #expect(seenOrganic?.testInvocationId == nil)
        #expect(seenOrganic?.deviceId == nil)
    }
}
