import Foundation
import Testing

@testable import DigiaEngage

/// What the orchestrator does with a play decision: which presentation outcome the campaign settles
/// with, and which health event (if any) reaches analytics. Expected drops (denied, not shown) must
/// stay silent; only a failed grant call or a client-side failure may report.
@MainActor
@Suite("Gamification orchestrator play decisions", .tags(.unit, .gamification))
struct GamificationOrchestratorTests {
    private static let key = "bill_pay_spin"

    private final class ScriptedSource: GameOutcomeSource, @unchecked Sendable {
        let grant: GrantChanceResult
        init(_ grant: GrantChanceResult) { self.grant = grant }
        func grantChance(_ request: GrantChanceRequest) async -> GrantChanceResult { grant }
        func state(campaignKey: String, testInvocationId: String?, chanceId: String?) async -> ChanceStateResult { .none }
        func getRewards() async -> Result<GameRewardsResponse, GameOutcomeError> { .failure(.transport("unused")) }
    }

    private struct Rig {
        let sdk: SDKInstance
        let recorder: PresentationRecorder
        let payload: CEPTriggerPayload
    }

    private func rig(userId: String? = "u1", grant: GrantChanceResult) async throws -> Rig {
        let suite = { UserDefaults(suiteName: "digia.test.\(UUID().uuidString)")! }
        let sdk = SDKInstance(
            defaults: suite(), legacyDefaults: suite(), makeNetworkClient: { _ in MockNetworkClient() })
        try await sdk.initialize(DigiaConfig(apiKey: "test_key"))
        if let userId { sdk.setUserId(userId) }
        sdk.gamification.playSession = PlaySession(
            source: ScriptedSource(grant),
            identity: { PlayIdentity(userId: userId ?? "", userHash: nil, deviceId: "d1") })
        let payload = CEPTriggerPayload(cepCampaignId: "msg-1", campaignKey: Self.key, cepMetadata: [:])
        let controller = sdk.coordinator.open(payload, owner: "test")
        sdk.coordinator.accept(controller, kind: .inline)
        let recorder = PresentationRecorder(controller.presentation)
        return Rig(sdk: sdk, recorder: recorder, payload: recorder.payload)
    }

    private func request(_ rig: Rig, driver: CampaignDriver?) async throws -> [[String: Any]] {
        let config = try #require(GamificationConfig.fromJson([
            "skinId": "wheel", "skinVersion": 2,
            "bundleUrl": "https://cdn.example.com/skins/wheel/2/index.html",
            "templateType": "spinWheel", "config": [String: Any](),
        ]))
        // No entry block: not a direct entry, so no warm game is started.
        #expect(config.entryKind != .direct)
        let campaign = CampaignModel(
            id: "camp-1", campaignKey: Self.key, campaignType: "gamification",
            config: .gamification(config), targetScreenNames: [])
        rig.sdk.gamification.requestGameChance(
            campaign: campaign, config: config, payload: rig.payload, direct: false, driver: driver)
        // The decision is applied on a main-actor task; wait for it to settle the presentation.
        for _ in 0..<150 where !rig.recorder.isSettled {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        return await (try #require(rig.sdk.services?.analyticsService)).queue.peek(maxCount: 100).map(\.payload)
    }

    private func names(_ events: [[String: Any]]) -> [String] {
        events.compactMap { $0["event_name"] as? String }.filter { $0.hasPrefix("game_") }
    }

    private func properties(_ name: String, in events: [[String: Any]]) -> [String: Any]? {
        events.first { $0["event_name"] as? String == name }?["properties"] as? [String: Any]
    }

    // Fails if the `PlayDropReason.denied` arm stops mapping through `PlaySession.dropReason` (the
    // CEP would read a generic error), or if a denied grant starts emitting a health event: a cap
    // is an expected drop, not a failure.
    @Test("a capped grant drops as frequency_capped and stays silent")
    func cappedGrantDropsSilently() async throws {
        let rig = try await rig(grant: .denied(reason: "capReached"))
        let events = try await request(rig, driver: CepDriver(pluginId: "test"))
        #expect(rig.recorder.dropReason == .frequencyCapped)
        #expect(names(events).isEmpty)
    }

    // Fails if the failure-code branch (`network || timeout || invalidResponse`) is changed: each
    // failed grant call must report `game_grant_failed` with its own code and must not also report
    // `game_open_failed`, because nothing was offered to open.
    @Test(
        "a failed grant call reports game_grant_failed with its own code only",
        arguments: [
            (GrantChanceResult.failure(.transport("offline")), "network"),
            (GrantChanceResult.failure(.transport("slow", timedOut: true)), "timeout"),
            (GrantChanceResult.failure(.httpStatus(503)), "network"),
            (GrantChanceResult.failure(.invalidResponse("bad json")), "invalid_response"),
        ])
    func failedGrantReportsGrantFailed(grant: GrantChanceResult, code: String) async throws {
        let rig = try await rig(grant: grant)
        let events = try await request(rig, driver: CepDriver(pluginId: "test"))
        #expect(names(events) == ["game_grant_failed"])
        let props = try #require(properties("game_grant_failed", in: events))
        #expect(props["code"] as? String == code)
        #expect(props["campaignId"] as? String == "camp-1")
        #expect(props["skinId"] as? String == "wheel")
        #expect(rig.recorder.dropReason == .error)
    }

    // Fails if the `else if dropReason == .error` arm stops emitting the open failure for a client
    // failure: with no signed-in user the request never reaches the server, and the drop must say
    // `missing_config` at the grant stage.
    @Test("no signed-in user reports game_open_failed missing_config at the grant stage")
    func missingUserReportsOpenFailed() async throws {
        let rig = try await rig(userId: nil, grant: .denied(reason: nil))
        let events = try await request(rig, driver: CepDriver(pluginId: "test"))
        #expect(names(events) == ["game_open_failed"])
        let props = try #require(properties("game_open_failed", in: events))
        #expect(props["reason"] as? String == PlayDropReason.missingConfig)
        #expect(props["stage"] as? String == GameOpenTiming.stageGrant)
        #expect(rig.recorder.dropReason == .error)
    }

    // Fails if the `guard let driver` in the `.showEntry` arm is removed: a granted entry with no
    // driver has nothing to render in and must settle the campaign as dropped, not hang open.
    @Test("a granted entry with no driver settles the campaign as dropped")
    func grantedEntryWithoutDriverDrops() async throws {
        let rig = try await rig(grant: .granted(GrantedChance(chanceId: "ch-1", expiresAt: nil, show: true)))
        _ = try await request(rig, driver: nil)
        #expect(rig.recorder.dropReason == .error)
    }

    // MARK: - Rewards

    private final class RewardsServer: @unchecked Sendable {
        var status = 200
        var body = #"{"isSuccess":true,"data":{"response":{"chances":[],"campaigns":[],"page":{"url":"https://rewards.example.com/p"}}}}"#
    }

    private func rewardsRig(userId: String? = "u1") async throws -> (SDKInstance, MockNetworkClient, RewardsServer) {
        let suite = { UserDefaults(suiteName: "digia.test.\(UUID().uuidString)")! }
        let sdk = SDKInstance(
            defaults: suite(), legacyDefaults: suite(), makeNetworkClient: { _ in MockNetworkClient() })
        try await sdk.initialize(DigiaConfig(apiKey: "test_key"))
        if let userId { sdk.setUserId(userId) }
        let client = try #require(sdk.networkClient as? MockNetworkClient)
        let server = RewardsServer()
        client.setResponseFactory { request in
            guard request.url.absoluteString.hasSuffix("/gamification/getRewards") else { return nil }
            return NetworkResponse(
                statusCode: server.status, headers: [:], body: server.body.data(using: .utf8))
        }
        return (sdk, client, server)
    }

    private func rewardsCalls(_ client: MockNetworkClient) -> Int {
        client.recordedRequests.filter { $0.url.absoluteString.hasSuffix("/gamification/getRewards") }.count
    }

    private func settle(_ sdk: SDKInstance, until done: () -> Bool) async {
        for _ in 0..<150 where !done() { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    // Fails if a failed refresh drops what was already loaded: the `.failure` arm of `refreshRewards`
    // must log and keep the last response, so the page shows previous content instead of nothing.
    @Test("a failed refresh keeps the previous rewards")
    func failedRefreshKeepsPreviousRewards() async throws {
        let (sdk, client, server) = try await rewardsRig()
        sdk.gamification.refreshRewards()
        await settle(sdk) { sdk.gamification.rewardsResponse != nil }
        #expect(sdk.gamification.rewardsResponse?.pageUrl == "https://rewards.example.com/p")

        server.status = 500
        let before = rewardsCalls(client)
        sdk.gamification.refreshRewards()
        await settle(sdk) { rewardsCalls(client) > before }
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(sdk.gamification.rewardsResponse?.pageUrl == "https://rewards.example.com/p")
    }

    // Fails if the in-flight guard in `refreshRewards` is removed: two calls while one fetch is
    // running must make one request (the page and the widget both ask on open).
    @Test("overlapping refreshes make one request")
    func overlappingRefreshesCoalesce() async throws {
        let (sdk, client, _) = try await rewardsRig()
        sdk.gamification.refreshRewards()
        sdk.gamification.refreshRewards()
        sdk.gamification.refreshRewards()
        await settle(sdk) { sdk.gamification.rewardsResponse != nil }
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(rewardsCalls(client) == 1)
    }

    // Fails if the user-id guard in `refreshRewards` is removed: with no signed-in user there is
    // nothing to fetch, and an anonymous call must not reach the server.
    @Test("with no user, a refresh makes no request")
    func noUserMakesNoRequest() async throws {
        let (sdk, client, _) = try await rewardsRig(userId: nil)
        sdk.gamification.refreshRewards()
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(rewardsCalls(client) == 0)
        #expect(sdk.gamification.rewardsResponse == nil)
    }

    // Fails if `refreshRewardsIfLoaded` loses its guard: a game close must not pay for a fetch the
    // app never asked for.
    @Test("a game close refreshes rewards only when they were loaded before")
    func refreshIfLoadedNeedsAPriorLoad() async throws {
        let (sdk, client, _) = try await rewardsRig()
        sdk.gamification.refreshRewardsIfLoaded()
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(rewardsCalls(client) == 0)

        sdk.gamification.refreshRewards()
        await settle(sdk) { sdk.gamification.rewardsResponse != nil }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let loaded = rewardsCalls(client)
        sdk.gamification.refreshRewardsIfLoaded()
        await settle(sdk) { rewardsCalls(client) > loaded }
        #expect(rewardsCalls(client) == loaded + 1)
    }

    // Fails if `rewardsPageURL` stops using the refreshed `page.url` or the environment default: the
    // page must open on the backend's address when the refresh answers and on the default when it
    // does not.
    @Test("the rewards page opens on page.url, else the environment default")
    func pageURLResolution() async throws {
        let (sdk, _, server) = try await rewardsRig()
        #expect(await sdk.gamification.rewardsPageURL() == URL(string: "https://rewards.example.com/p"))

        let (failing, _, failingServer) = try await rewardsRig()
        failingServer.status = 500
        #expect(await failing.gamification.rewardsPageURL() == RewardsPageURL.productionDefault)
        _ = server
    }
}
