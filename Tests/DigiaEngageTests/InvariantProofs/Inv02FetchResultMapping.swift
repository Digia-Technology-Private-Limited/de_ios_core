import Foundation
import Testing

@testable import DigiaEngage

// INV-02 — The fetch result maps totally onto the SDK state, and a failed
// initialization is retryable without losing services.
//
// Evidence: SDKInstance.swift:639-663 (`applyFetchResult`: success populates
//   and readies; failure leaves `failed` + closes the engine), :452-460
//   (retry from `failed` reuses config/services, SP4).
//
// Claim:
//   (a) success (even the empty bundle) ⇒ `.ready`;
//   (b) transport error, HTTP 5xx, and malformed 200 bodies ⇒ `.failed`, and
//       `initialize` still returns normally (never throws on fetch failure);
//   (c) from `.failed`, `initialize()` again retries the fetch only: the same
//       services/deviceId survive and success ⇒ `.ready` with live routing.
// Proof: 4 real instances for the (a)/(b) mapping + 1 retry instance;
//   verdict checks per instance.
// Verdict: PROVEN (machine check below).

@MainActor
@Suite("INV-02 fetch result maps totally onto SDK state; failed init retries", .serialized, .tags(.invariant, .unit, .sdk))
struct Inv02FetchResultMapping {
    @Test("empty-bundle success readies the SDK")
    func successReadies() async throws {
        let network = InvProofHeldClient()
        let sdk = try await invProofReadySDK(network: network)
        defer { sdk.resetForTesting() }
        #expect(sdk.sdkState == .ready)
        #expect(sdk.isReady)
    }

    @Test("transport error fails without throwing")
    func transportErrorFails() async throws {
        let network = MockNetworkClient()
        network.simulateTransportError(URLError(.notConnectedToInternet))
        let sdk = invProofSDK(network: network)
        defer { sdk.resetForTesting() }
        try await sdk.initialize(DigiaConfig(apiKey: "inv-proof-key"))
        #expect(sdk.sdkState == .failed)
        #expect(!sdk.isReady)
        let controller = sdk.coordinator.open(invProofTrigger(key: "any", id: "proof-t"), owner: "proof")
        if case .dropped(let reason, _, _, _, _) = sdk.routeOrDrop(controller, driver: HostDriver()) {
            #expect(reason == .initializationFailed)
        } else {
            Issue.record("INV-02 COUNTEREXAMPLE: transport-error SDK accepted a trigger")
        }
    }

    @Test("HTTP 500 fails without throwing")
    func http500Fails() async throws {
        let network = MockNetworkClient()
        network.setResponseFactory { _ in
            NetworkResponse(statusCode: 500, headers: [:], body: Data("boom".utf8), isSuccessful: false)
        }
        let sdk = invProofSDK(network: network)
        defer { sdk.resetForTesting() }
        try await sdk.initialize(DigiaConfig(apiKey: "inv-proof-key"))
        #expect(sdk.sdkState == .failed)
    }

    @Test("malformed 200 body fails without throwing")
    func malformedBodyFails() async throws {
        let network = MockNetworkClient()
        network.setResponseFactory { request in
            if request.url.absoluteString.hasSuffix("/getCampaignBundle") {
                return NetworkResponse(statusCode: 200, headers: [:], body: Data("not json{{{".utf8), isSuccessful: true)
            }
            return NetworkResponse(statusCode: 200, headers: [:], body: Data("{}".utf8), isSuccessful: true)
        }
        let sdk = invProofSDK(network: network)
        defer { sdk.resetForTesting() }
        try await sdk.initialize(DigiaConfig(apiKey: "inv-proof-key"))
        #expect(sdk.sdkState == .failed)
    }

    @Test("retry from failed reuses services and reaches ready with live routing")
    func retryReusesServicesAndReadies() async throws {
        let network = MockNetworkClient()
        // Phase 1: every fetch 404s (bundle and everything else).
        network.setResponseFactory { _ in
            NetworkResponse(statusCode: 404, headers: [:], body: Data(), isSuccessful: false)
        }
        let sdk = invProofSDK(network: network)
        defer { sdk.resetForTesting() }
        try await sdk.initialize(DigiaConfig(apiKey: "inv-proof-key"))
        #expect(sdk.sdkState == .failed)
        let servicesBefore = try #require(sdk.services)
        let deviceBefore = servicesBefore.identityManager.deviceId

        // Phase 2: the bundle answers; everything else keeps 404ing.
        network.setResponseFactory { request in
            if request.url.absoluteString.hasSuffix("/getCampaignBundle") {
                return invProofBundle200()
            }
            return NetworkResponse(statusCode: 404, headers: [:], body: Data(), isSuccessful: false)
        }
        try await sdk.initialize(DigiaConfig(apiKey: "inv-proof-key"))
        #expect(sdk.sdkState == .ready)
        #expect(sdk.isReady)
        // Same services graph (SP4 keeps identity): deviceId stable, same object.
        #expect(sdk.services === servicesBefore)
        #expect(sdk.services?.identityManager.deviceId == deviceBefore)
        // Routing is live, not stuck: unknown keys drop at routing, not at the gate.
        let controller = sdk.coordinator.open(invProofTrigger(key: "missing", id: "proof-r"), owner: "proof")
        if case .dropped(let reason, _, _, _, _) = sdk.routeOrDrop(controller, driver: HostDriver()) {
            #expect(reason == .unknownCampaignKey)
        } else {
            Issue.record("INV-02 COUNTEREXAMPLE: retried SDK accepted an unknown key")
        }
    }
}
