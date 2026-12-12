import Foundation
import Testing

@testable import DigiaEngage

// INV-01 — Pre-ready triggers always drop with the state-exact reason.
//
// Evidence: Sources/DigiaEngage/api/internal/sdk_state.swift:5-9 (four states),
//   SDKInstance.swift:968-983 (`routeOrDrop`: ready routes, otherwise settles
//   dropped with notInitialized / notReady / initializationFailed).
//
// Claim: for every trigger, in every non-ready SDK state, `routeOrDrop`
//   returns `.dropped` (never `.accepted`), the settled presentation outcome
//   agrees, and the reason names the exact state. A ready SDK with an empty
//   store still never accepts (drops `unknown_campaign_key`).
// Proof: model check over the full 4-state space on real SDK instances ×
//   10,000 fuzz campaign keys (both CEP and host drivers) + verdict/outcome
//   agreement on every case.
// Verdict: PROVEN (machine check below).

@MainActor
@Suite("INV-01 pre-ready triggers drop with the state-exact reason", .serialized, .tags(.invariant, .unit, .sdk))
struct Inv01SdkGate {
    private static let casesPerState = 2_500

    private static let alphabet = [
        "a", "Z", "0", "_", "-", ".", " ", "\t", "\n", "e", "x", "u", ":", "/", "{", "\"", "\\",
        "campaign", "nudge_1", "UPPER", "MiXeD",
    ]

    private func fuzzKeys(seed: UInt64, count: Int) -> [String] {
        var rng = InvProofRng(seed: seed)
        return (0..<count).map { _ in
            let n = rng.bound(24)
            return (0..<n).map { _ in rng.pick(Self.alphabet) }.joined()
        }
    }

    /// Routes one trigger and returns (verdict reason or nil if accepted,
    /// settled-outcome reason or nil if not dropped).
    private func routeOnce(_ sdk: SDKInstance, key: String, id: String, cep: Bool) -> (DropReason?, DropReason?) {
        let controller = sdk.coordinator.open(invProofTrigger(key: key, id: id), owner: "inv-proof")
        let verdict: RoutingVerdict
        if cep {
            verdict = sdk.routeOrDrop(controller, driver: CepDriver(pluginId: "inv-proof-plugin"))
        } else {
            verdict = sdk.routeOrDrop(controller, driver: HostDriver())
        }
        var verdictReason: DropReason?
        if case .dropped(let reason, _, _, _, _) = verdict {
            verdictReason = reason
        }
        var settledReason: DropReason?
        if case .dropped(let reason, _)? = controller.presentation.outcome.settledValue {
            settledReason = reason
        }
        return (verdictReason, settledReason)
    }

    /// 2,500 fuzz triggers must all drop with `expected`, verdict and settled
    /// outcome agreeing. Returns the violation traces (empty on success).
    private func checkState(_ sdk: SDKInstance, expected: DropReason, seed: UInt64) -> [String] {
        var violations: [String] = []
        var checked = 0
        for (i, key) in fuzzKeys(seed: seed, count: Self.casesPerState).enumerated() {
            let (verdictReason, settledReason) = routeOnce(sdk, key: key, id: "proof-\(seed)-\(i)", cep: i % 2 == 0)
            checked += 1
            if verdictReason != expected || settledReason != expected {
                if violations.count < 5 {
                    violations.append(
                        "key=\(key.debugDescription) verdict=\(String(describing: verdictReason)) " +
                        "settled=\(String(describing: settledReason)) expected=\(expected)")
                }
            }
        }
        if checked != Self.casesPerState {
            violations.append("only checked \(checked)/\(Self.casesPerState) triggers")
        }
        return violations
    }

    @Test("fresh SDK is notInitialized and drops not_initialized")
    func freshDropsNotInitialized() async throws {
        let sdk = invProofSDK(network: MockNetworkClient())
        defer { sdk.resetForTesting() }
        #expect(sdk.sdkState == .notInitialized)
        #expect(!sdk.isReady)
        let violations = checkState(sdk, expected: .notInitialized, seed: 0x0101)
        #expect(violations.isEmpty, "INV-01/notInitialized counterexample: \(violations)")
    }

    @Test("initializing SDK drops not_ready")
    func initializingDropsNotReady() async throws {
        let network = InvProofHeldClient()
        let sdk = invProofSDK(network: network)
        defer { sdk.resetForTesting() }
        let initTask = Task { try await sdk.initialize(DigiaConfig(apiKey: "inv-proof-key")) }
        try await invProofPoll(500, sdk.sdkState == .initializing)
        #expect(sdk.sdkState == .initializing)
        #expect(!sdk.isReady)
        let violations = checkState(sdk, expected: .notReady, seed: 0x0102)
        #expect(violations.isEmpty, "INV-01/initializing counterexample: \(violations)")
        network.release(.success(invProofBundle200()))
        try await initTask.value
        #expect(sdk.sdkState == .ready)
    }

    @Test("failed SDK drops initialization_failed")
    func failedDropsInitializationFailed() async throws {
        let (sdk, _) = try await invProofFailedSDK()
        defer { sdk.resetForTesting() }
        #expect(sdk.sdkState == .failed)
        #expect(!sdk.isReady)
        let violations = checkState(sdk, expected: .initializationFailed, seed: 0x0103)
        #expect(violations.isEmpty, "INV-01/failed counterexample: \(violations)")
    }

    @Test("ready SDK with an empty store never accepts")
    func readyEmptyStoreNeverAccepts() async throws {
        let network = InvProofHeldClient()
        let sdk = try await invProofReadySDK(network: network)
        defer { sdk.resetForTesting() }
        #expect(sdk.sdkState == .ready)
        #expect(sdk.isReady)
        #expect(sdk.campaignStore.isEmpty)
        let violations = checkState(sdk, expected: .unknownCampaignKey, seed: 0x0104)
        #expect(violations.isEmpty, "INV-01/ready-empty counterexample: \(violations)")
    }
}
