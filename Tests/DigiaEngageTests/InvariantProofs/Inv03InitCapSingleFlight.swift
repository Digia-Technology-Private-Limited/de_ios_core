import Foundation
import Testing

@testable import DigiaEngage

// INV-03 — Initialization is capped and single-flight.
//
// Evidence: SDKInstance.swift:442-446 + :545-569 (the 2s `initializeCap`,
//   `awaitCampaignFetch`: the wait ends at the cap while the fetch runs on),
//   :462-465 (second `initialize()` with a config present is ignored).
//
// Claim:
//   (a) `initialize()` returns even when the fetch never answers, while the
//       SDK stays `.initializing` (the wait ends at the cap; the fetch
//       continues in the background and still lands when released);
//   (b) a second `initialize()` while initializing starts no second fetch and
//       keeps the first config.
// Proof: held-bundle instance; wall-clock bound on the capped wait (generous
//   slack around the 2s cap) + bundle request counting + config preservation +
//   eventual readiness after release.
// Verdict: PROVEN (machine check below).

@MainActor
@Suite("INV-03 initialize is capped and single-flight", .serialized, .tags(.invariant, .unit, .sdk))
struct Inv03InitCapSingleFlight {
    @Test("initialize returns at the cap with the fetch still in flight, then lands on release", .tags(.slow))
    func cappedWaitThenLands() async throws {
        let network = InvProofHeldClient()
        let sdk = invProofSDK(network: network)
        defer { sdk.resetForTesting() }

        let started = Date()
        try await sdk.initialize(DigiaConfig(apiKey: "inv-proof-key"))
        let waited = Date().timeIntervalSince(started)

        // The cap is 2s: the wait must end without the fetch (slack both ways
        // for loaded CI runners — the property is "returns while initializing",
        // not the exact nanosecond).
        #expect(sdk.sdkState == .initializing)
        #expect(!sdk.isReady)
        #expect(waited >= 1.0, "INV-03 COUNTEREXAMPLE: initialize returned in \(waited)s without waiting out the cap")
        #expect(waited < 30.0, "INV-03 COUNTEREXAMPLE: initialize hung \(waited)s past the cap")

        // The fetch was never cut short: releasing it still readies the SDK.
        network.release(.success(invProofBundle200()))
        try await invProofPoll(300, sdk.sdkState == .ready)
        #expect(sdk.sdkState == .ready)
    }

    @Test("a second initialize while initializing starts no second fetch")
    func secondInitializeIsIgnored() async throws {
        let network = InvProofHeldClient()
        let sdk = invProofSDK(network: network)
        defer { sdk.resetForTesting() }

        let first = Task { try await sdk.initialize(DigiaConfig(apiKey: "first-key")) }
        try await invProofPoll(500, sdk.sdkState == .initializing)
        // The state flips synchronously but the fetch task dispatches
        // asynchronously; wait for the dispatch before asserting single-flight.
        try await invProofPoll(500, network.bundleRequestCount() == 1)
        #expect(sdk.sdkState == .initializing)
        #expect(network.bundleRequestCount() == 1)

        // Second call while the first fetch is held: ignored, returns promptly.
        try await sdk.initialize(DigiaConfig(apiKey: "second-key"))
        #expect(network.bundleRequestCount() == 1)
        #expect(sdk.config?.apiKey == "first-key")
        #expect(sdk.sdkState == .initializing)

        network.release(.success(invProofBundle200()))
        try await first.value
        try await invProofPoll(300, sdk.sdkState == .ready)
        #expect(sdk.sdkState == .ready)
        #expect(sdk.config?.apiKey == "first-key")
    }
}
