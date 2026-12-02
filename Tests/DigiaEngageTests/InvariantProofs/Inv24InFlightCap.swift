import Foundation
import Testing

@testable import DigiaEngage

// INV-24 — At most eight skin http calls fly at once; reused ids never re-run.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/GameHttpBridge.swift:80-95
//   (maxHttpInFlight is 8; inFlightRejection answers a reused id or a call past
//   the cap with bad_request and no status — the call never runs),
//   :97-107 (rejectedCall/failedCall health legs).
//
// Claim: maxHttpInFlight is 8; inFlightRejection is non-nil exactly when the id
//   is already in flight or eight or more ids are; every rejection equals
//   rejectedCall(method:path:badRequest) with a nil status; anything else runs.
// Proof: literal cap pin + duplicate/ninth deterministic pins + 10,000-case
//   fuzz over (id × in-flight set) against the documented predicate.
// Verdict: PROVEN (machine check below).

@Suite("INV-24 skin http in-flight cap and dedup", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv24InFlightCap {
    @Test("the cap is eight")
    func capLiteral() {
        #expect(GameHttpBridge.maxHttpInFlight == 8)
    }

    @Test("a reused id and a ninth call reject; a fresh id under the cap runs")
    func duplicateAndNinth() {
        let full = Set((0..<8).map { "h\($0)" })
        guard let duplicate = GameHttpBridge.inFlightRejection(
            id: "h0", method: "POST", path: "play", inFlightIds: ["h0"]),
            let ninth = GameHttpBridge.inFlightRejection(
                id: "h8", method: "POST", path: "play", inFlightIds: full)
        else {
            Issue.record("in-flight rejection missing")
            return
        }
        #expect(duplicate == ninth)
        for failed in [duplicate, ninth] {
            #expect(failed.code == .badRequest)
            #expect(failed.status == nil)
            #expect(failed == GameHttpBridge.rejectedCall(method: "POST", path: "play", code: .badRequest))
        }
        let seventh = Set((0..<7).map { "h\($0)" })
        #expect(GameHttpBridge.inFlightRejection(
            id: "h7", method: "POST", path: "play", inFlightIds: seventh) == nil)
        #expect(GameHttpBridge.inFlightRejection(
            id: "h0", method: "POST", path: "play", inFlightIds: []) == nil)
    }

    @Test("10k id/set pairs match the cap predicate exactly")
    func fuzzCap() {
        var rng = InvProofRng(seed: 0x2411)
        var violations: [String] = []
        for i in 0..<10_000 {
            let id = "r\(rng.bound(5))"
            let size = rng.bound(12)
            var ids = Set<String>()
            for _ in 0..<size { ids.insert("r\(rng.bound(5))") }
            let got = GameHttpBridge.inFlightRejection(
                id: id, method: "POST", path: "play", inFlightIds: ids)
            let wantReject = ids.contains(id) || ids.count >= GameHttpBridge.maxHttpInFlight
            if (got != nil) != wantReject {
                if violations.count < 5 {
                    violations.append("i=\(i) id=\(id) ids=\(ids.sorted()) wantReject=\(wantReject)")
                }
                continue
            }
            if wantReject {
                let want = GameHttpBridge.rejectedCall(method: "POST", path: "play", code: .badRequest)
                if got != want {
                    if violations.count < 5 { violations.append("i=\(i): rejection != rejectedCall") }
                }
            }
        }
        #expect(violations.isEmpty, "INV-24 COUNTEREXAMPLE: \(violations)")
    }

    @Test("reject and failure health legs keep their status contract")
    func healthLegs() {
        for code in [GameBridgeError.badRequest, .network, .timeout, .server] {
            let rejected = GameHttpBridge.rejectedCall(method: "POST", path: "play", code: code)
            #expect(rejected.code == code)
            #expect(rejected.status == nil)
            #expect(rejected.method == "POST")
            #expect(rejected.path == "play")
        }
        let withStatus = GameHttpBridge.failedCall(
            method: "GET", path: "rewards",
            failure: GameHttpBridge.Failure(code: .server, status: 500))
        #expect(withStatus.status == 500)
        let transport = GameHttpBridge.failedCall(
            method: "GET", path: "rewards",
            failure: GameHttpBridge.Failure(code: .network, status: nil))
        #expect(transport.status == nil)
    }
}
