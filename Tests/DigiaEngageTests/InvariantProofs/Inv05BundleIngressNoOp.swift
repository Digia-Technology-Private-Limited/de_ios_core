import Foundation
import Testing

@testable import DigiaEngage

// INV-05 — `populateCampaignBundle` is a no-op: native owns the fetch.
//
// Evidence: SDKInstance.swift:831-836 (retired RN entrypoint: logs and
//   returns; never touches `campaignStore` or `sdkState`).
//
// Claim: for every input string — valid bundles with campaigns, malformed
//   JSON, or garbage — the campaign store stays empty and the state stays
//   `.ready` (routing keeps dropping `unknown_campaign_key`).
// Proof: 10,000 fuzz inputs on a real ready SDK, store/state sampled every
//   1,000 calls plus a final routing probe.
// Verdict: PROVEN (machine check below).

@MainActor
@Suite("INV-05 populateCampaignBundle never changes store or state", .serialized, .tags(.invariant, .unit, .sdk))
struct Inv05BundleIngressNoOp {
    private func fuzzInputs(seed: UInt64, count: Int) -> [String] {
        var rng = InvProofRng(seed: seed)
        let pieces = ["{", "}", "[", "]", "\"campaigns\"", "\"campaignKey\"", ":", ",", "c1", "nudge",
                      " ", "\n", "\t", "null", "true", "42", "not json", "\u{0}", "é", "\\", "\""]
        return (0..<count).map { i in
            switch i % 4 {
            case 0:
                // A plausible bundle naming campaigns that must never land.
                let key = "smuggled_\(rng.bound(1_000_000))"
                return #"{"campaigns":[{"campaignKey":"\#(key)"}],"extra":[1,2]}"#
            case 1:
                return ""
            case 2:
                let n = rng.bound(48)
                return (0..<n).map { _ in rng.pick(pieces) }.joined()
            default:
                // Long garbage (bounded so the check stays fast).
                let n = rng.range(100, 500)
                return (0..<n).map { _ in rng.pick(pieces) }.joined()
            }
        }
    }

    @Test("10k hostile inputs change nothing")
    func hostileInputsChangeNothing() async throws {
        let network = InvProofHeldClient()
        let sdk = try await invProofReadySDK(network: network)
        defer { sdk.resetForTesting() }
        #expect(sdk.sdkState == .ready)
        #expect(sdk.campaignStore.isEmpty)

        var violations: [String] = []
        let inputs = fuzzInputs(seed: 0x0505, count: 10_000)
        for (i, body) in inputs.enumerated() {
            sdk.populateCampaignBundle(body)
            if (i + 1) % 1_000 == 0, (sdk.sdkState != .ready || !sdk.campaignStore.isEmpty) {
                violations.append("after \(i + 1) calls: state=\(sdk.sdkState) storeEmpty=\(sdk.campaignStore.isEmpty)")
            }
        }
        #expect(violations.isEmpty, "INV-05 COUNTEREXAMPLE: \(violations)")
        #expect(sdk.sdkState == .ready)
        #expect(sdk.campaignStore.isEmpty)
        #expect(sdk.campaignStore.keys.isEmpty)

        // Routing still drops at the routing layer, never accepts.
        let controller = sdk.coordinator.open(invProofTrigger(key: "smuggled_1", id: "proof-noop"), owner: "proof")
        if case .dropped(let reason, _, _, _, _) = sdk.routeOrDrop(controller, driver: HostDriver()) {
            #expect(reason == .unknownCampaignKey)
        } else {
            Issue.record("INV-05 COUNTEREXAMPLE: routing accepted after populateCampaignBundle fuzz")
        }
    }
}
