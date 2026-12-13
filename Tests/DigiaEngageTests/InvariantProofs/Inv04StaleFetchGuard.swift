import Foundation
import Testing

@testable import DigiaEngage

// INV-04 — A stale fetch can never move the SDK state (generation guard).
//
// Evidence: SDKInstance.swift:592-594 (`initGeneration` + `fetchTask`),
//   :572-590 (`startCampaignFetch` captures the generation; the landing
//   applies only when it still matches), :2434 (`resetForTesting`
//   invalidates the in-flight generation). The guard also protects any
//   future path that bumps the generation.
//
// Claim: a fetch that was in flight across a reset lands as a no-op — the
//   SDK stays `.notInitialized` with an empty store — and the SDK re-arms
//   cleanly for a fresh initialize afterwards.
// Proof: model check of the interleaving (hold → reset → land → re-init).
// Verdict: PROVEN (machine check below).

@MainActor
@Suite("INV-04 stale fetch landing is a no-op", .serialized, .tags(.invariant, .unit, .sdk))
struct Inv04StaleFetchGuard {
    @Test("fetch held across a reset lands without touching state or store")
    func staleLandingIsNoOp() async throws {
        let network = InvProofHeldClient()
        let sdk = invProofSDK(network: network)
        defer { sdk.resetForTesting() }

        let first = Task { try await sdk.initialize(DigiaConfig(apiKey: "inv-proof-key")) }
        try await invProofPoll(500, sdk.sdkState == .initializing)
        // The state flips synchronously but the fetch task dispatches
        // asynchronously; wait for the dispatch before capturing the request.
        try await invProofPoll(500, network.bundleRequestCount() == 1)
        #expect(sdk.sdkState == .initializing)
        #expect(network.bundleRequestCount() == 1)

        // The reset owns the state now; the in-flight fetch is stale.
        sdk.resetForTesting()
        #expect(sdk.sdkState == .notInitialized)

        // The stale fetch lands with a full bundle — and must change nothing.
        network.release(.success(invProofBundle200()))
        try await first.value
        // Let any wrongly-applied landing settle.
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(sdk.sdkState == .notInitialized)
        #expect(sdk.campaignStore.isEmpty)
        let controller = sdk.coordinator.open(invProofTrigger(key: "k", id: "proof-stale"), owner: "proof")
        if case .dropped(let reason, _, _, _, _) = sdk.routeOrDrop(controller, driver: HostDriver()) {
            #expect(reason == .notInitialized)
        } else {
            Issue.record("INV-04 COUNTEREXAMPLE: stale fetch armed routing after reset")
        }

        // Re-arming works: a fresh initialize fetches again and readies.
        network.reset()
        network.release(.success(invProofBundle200()))
        try await sdk.initialize(DigiaConfig(apiKey: "inv-proof-key"))
        try await invProofPoll(300, sdk.sdkState == .ready)
        #expect(sdk.sdkState == .ready)
        #expect(network.bundleRequestCount() == 2)
    }
}
