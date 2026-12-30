import Foundation
import Testing

@testable import DigiaEngage

/// The person's own X on a floating game entry hides it for the rest of the app session. A live
/// test shares its campaign key with the published campaign, so its X must hide nothing. The
/// end-to-end case (the next trigger drops as `frequency_capped`, a new user brings it back) is
/// the shared YAML test `gm26_floating_x_hides_for_the_session`.
@MainActor
@Suite("Gamification floating close hides for the session", .tags(.unit, .gamification))
struct GamificationFloatingCloseHidesForSessionTests {
    private static let key = "bill_pay_spin"
    private static let published = CEPTriggerPayload(cepCampaignId: "cep-1", campaignKey: key, cepMetadata: [:])
    private static let liveTest = CEPTriggerPayload(
        cepCampaignId: liveTestCepId("inv-1"), campaignKey: key, cepMetadata: [:])

    private func sdk() async throws -> SDKInstance {
        let suite = { UserDefaults(suiteName: "digia.test.\(UUID().uuidString)")! }
        let sdk = SDKInstance(
            defaults: suite(), legacyDefaults: suite(), makeNetworkClient: { _ in MockNetworkClient() })
        try await sdk.initialize(DigiaConfig(apiKey: "test_key"))
        return sdk
    }

    /// Records the entry's campaign, as `showEntry` does for a shown entry (the direct arm then
    /// drops without rendering).
    private func rememberEntry(_ sdk: SDKInstance, _ payload: CEPTriggerPayload) throws {
        let config = try #require(GamificationConfig.fromJson([
            "skinId": "wheel", "skinVersion": 2,
            "bundleUrl": "https://cdn.example.com/skins/wheel/2/index.html",
            "templateType": "spinWheel", "config": [String: Any](),
            "entry": ["kind": "direct"],
        ]))
        let campaign = CampaignModel(
            id: "gamification", campaignKey: Self.key, campaignType: "gamification",
            config: .gamification(config), targetScreenNames: [])
        let controller = sdk.coordinator.open(payload, owner: "test")
        sdk.coordinator.accept(controller, kind: .floating)
        sdk.gamificationSurface.showEntry(
            campaign: campaign, config: config, payload: payload,
            chance: GrantedChance(chanceId: "ch-1", expiresAt: nil, show: true),
            driver: CepDriver(pluginId: "test"))
    }

    /// Puts the floater window on screen for `payload`.
    private func showFloater(_ sdk: SDKInstance, _ payload: CEPTriggerPayload) {
        #expect(sdk.floaterStoryOrchestrator.start(Self.floaterCampaign(), payload: payload, screenName: nil))
    }

    // Fails if SDKInstance's floater-story `onDismissed` stops calling `gamificationSurface.entryClosed`
    // for `.userClose`, or `entryClosed` stops recording the campaign key `start` reads.
    @Test("the person's own close on a floating entry hides its campaign for the session")
    func closeHidesTheEntry() async throws {
        let sdk = try await sdk()
        try rememberEntry(sdk, Self.published)
        showFloater(sdk, Self.published)

        sdk.floaterStoryOrchestrator.dismiss(.userClose)

        #expect(sdk.gamificationSurface.hiddenEntries == [Self.key])
    }

    // Fails if `GamificationSurface.entryClosed` loses its `isLiveTestCepId(...)` guard: a developer's
    // test send closed with its X would hide the published entry that shares its campaign key.
    @Test("a live test's own close does not hide the published entry")
    func liveTestCloseHidesNothing() async throws {
        let sdk = try await sdk()
        // The published entry is known (it was shown earlier); the test send then shows beside it.
        try rememberEntry(sdk, Self.published)
        try rememberEntry(sdk, Self.liveTest)
        showFloater(sdk, Self.liveTest)

        sdk.floaterStoryOrchestrator.dismiss(.userClose)

        #expect(sdk.gamificationSurface.hiddenEntries.isEmpty)
    }

    private static func floaterCampaign() -> CampaignModel {
        let canvas = CampaignCanvas(
            version: 2, width: 100, height: 100, background: .none, children: [])
        let window = FloaterStoryWindowConfig(
            widthFraction: 0.32, aspectRatio: 0.72, position: .bottomRight,
            margin: FloaterMargin(left: 16, top: 16, right: 16, bottom: 16),
            cornerRadiusDp: 16, borderWidthDp: 0, borderColor: nil, shadow: true,
            entryAnimation: FloaterEntryAnimation(type: .appear, from: .right, durationMs: 200),
            exitAnimation: FloaterExitAnimation(type: .none, to: .right, durationMs: 0))
        let config = FloaterStoryConfig(
            canvas: canvas, story: nil, designWidth: 100, window: window,
            controls: FloaterStoryControlsConfig(
                draggable: true, snapToCorner: true, showClose: true,
                iconSize: 24, margin: FloaterMargin(left: 8, top: 8, right: 8, bottom: 8)),
            behavior: FloaterStoryBehaviorConfig(
                onStoryEnd: .collapse, startExpanded: false,
                expandTransition: .sdkExpand, collapseTransition: .sdkCollapse,
                autoDismissAfterMs: nil, reshowOnReturn: false, pauseWhenObscured: false),
            variableSchemas: [])
        return CampaignModel(
            id: "floater-test", campaignKey: key, campaignType: "floater",
            config: .floaterStory(config), targetScreenNames: [])
    }
}
