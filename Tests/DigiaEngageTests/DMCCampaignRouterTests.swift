import Testing

@testable import DigiaEngage

/// Mirrors Flutter `campaign_router_test.dart`: gate order and the live-test
/// exception, with a fake screen so no orchestrator is involved. The pure
/// matrix is pinned in `SurfaceRuleTests`.
@MainActor
@Suite("DMC campaign router")
struct DMCCampaignRouterTests {
    private final class FakeSurfaces {
        var current: [SurfaceOccupant]
        var superseded: [SurfaceOccupant] = []
        var started: CampaignRequest?

        init(_ occupants: [SurfaceOccupant]) { current = occupants }

        func supersede(_ occupant: SurfaceOccupant) {
            if !superseded.contains(occupant) { superseded.append(occupant) }
            current.removeAll { $0 == occupant }
        }

        func start(_ request: CampaignRequest) -> RoutingVerdict {
            started = request
            return .accepted(payload: request.payload, kind: .modal)
        }
    }

    private func router(
        _ surfaces: FakeSurfaces, screen: String? = nil, capped: Bool = false
    ) -> CampaignRouter {
        CampaignRouter(
            occupants: { surfaces.current },
            supersede: { occupant, _, _ in surfaces.supersede(occupant) },
            start: surfaces.start,
            currentScreen: { screen },
            capReason: { _ in capped ? .maxTotal : nil })
    }

    private func request(
        _ driver: CampaignDriver, _ json: [String: Any], metadata: [String: String] = [:]
    ) throws -> CampaignRequest {
        let campaign = try #require(try CampaignModel.fromJson(json))
        return CampaignRequest(
            driver: driver, campaign: campaign,
            payload: CEPTriggerPayload(
                cepCampaignId: "cep-\(campaign.campaignKey)", campaignKey: campaign.campaignKey,
                cepMetadata: metadata))
    }

    private func occupant(_ kind: SurfaceKind, key: String = "blocker", liveTest: Bool = false)
        -> SurfaceOccupant
    {
        SurfaceOccupant(
            kind: kind, campaignKey: key, cepCampaignId: liveTest ? "live-test-x" : "cep-\(key)",
            isLiveTest: liveTest, hasDisplayed: false)
    }

    private func liveTest() -> LiveTestDriver {
        let context = LiveTestContext(
            testInvocationId: "inv-x",
            reporter: LiveTestAckReporter(sender: MockNetworkClient()),
            onTerminal: {})
        return LiveTestDriver(context: context)
    }

    private func reason(_ verdict: RoutingVerdict) -> DropReason? {
        if case .dropped(let reason, _, _, _, _) = verdict { return reason }
        return nil
    }

    // dmc-case: dmc.gate_order.screen_before_frequency_before_surface
    @Test("the screen gate drops before the frequency gate")
    func screenBeforeFrequency() throws {
        let surfaces = FakeSurfaces([])
        let verdict = router(surfaces, screen: "Home", capped: true)
            .route(try request(CepDriver(pluginId: "p"), nudgeJson("n", targetScreenNames: ["Detail"])))

        #expect(reason(verdict) == .screenNotTargeted)
        #expect(surfaces.started == nil)
    }

    @Test("an inline campaign ignores targetScreenNames on another screen")
    func inlineIgnoresTargetScreens() throws {
        let surfaces = FakeSurfaces([])
        let verdict = router(surfaces, screen: "Home").route(
            try request(CepDriver(pluginId: "p"), inlineJson("b", targetScreenNames: ["Detail"])))

        #expect(verdict.isAccepted)
        #expect(surfaces.started != nil)
    }

    @Test("a non-inline campaign is still dropped on another screen")
    func nonInlineStillScreenGated() throws {
        let surfaces = FakeSurfaces([])
        let verdict = router(surfaces, screen: "Home")
            .route(try request(CepDriver(pluginId: "p"), nudgeJson("n", targetScreenNames: ["Detail"])))

        #expect(reason(verdict) == .screenNotTargeted)
    }

    // dmc-case: dmc.gate_order.screen_before_frequency_before_surface
    @Test("the frequency gate drops before the surface gate")
    func frequencyBeforeSurface() throws {
        let surfaces = FakeSurfaces([occupant(.nudge)])
        let verdict = router(surfaces, screen: "Home", capped: true)
            .route(try request(CepDriver(pluginId: "p"), nudgeJson("n")))

        #expect(reason(verdict) == .frequencyCapped)
        #expect(surfaces.superseded.isEmpty)
        #expect(surfaces.started == nil)
    }

    // dmc-case: dmc.gate_order.live_test_skips_cap_supersedes_occupants
    @Test("a live test skips the cap")
    func liveTestSkipsCap() throws {
        let surfaces = FakeSurfaces([])
        let verdict = router(surfaces, screen: "Home", capped: true)
            .route(try request(liveTest(), nudgeJson("n")))

        #expect(verdict.isAccepted)
        #expect(surfaces.started != nil)
    }

    // dmc-case: dmc.gate_order.live_test_skips_cap_supersedes_occupants
    @Test("a live test supersedes every blocking occupant and shows")
    func liveTestSupersedesAll() throws {
        let real = occupant(.nudge, key: "real")
        let test = occupant(.survey, key: "test", liveTest: true)
        let surfaces = FakeSurfaces([real, test])
        let verdict = router(surfaces, screen: "Home").route(try request(liveTest(), nudgeJson("n")))

        #expect(surfaces.superseded == [real, test])
        #expect(verdict.isAccepted)
    }

    // dmc-case: dmc.gate_order.live_test_skips_cap_supersedes_occupants
    @Test("a real campaign never displaces a live test")
    func realNeverDisplacesLiveTest() throws {
        let test = occupant(.nudge, key: "test", liveTest: true)
        let surfaces = FakeSurfaces([test])
        let verdict = router(surfaces, screen: "Home")
            .route(try request(CepDriver(pluginId: "p"), nudgeJson("n")))

        #expect(surfaces.superseded.isEmpty)
        #expect(reason(verdict) == .surfaceBusy)
    }

    // dmc-case: dmc.gate_order.template_config_gate_drops_invalid_config
    @Test("the template gate drops an inline CleverTap custom template")
    func templateGateDropsInlineCustomTemplate() throws {
        let surfaces = FakeSurfaces([])
        let verdict = router(surfaces, screen: "Home").route(
            try request(
                CepDriver(pluginId: "p"), inlineJson("home_banner"),
                metadata: ["templateName": "DigiaTemplate"]))

        #expect(reason(verdict) == .invalidConfig)
    }

    // MARK: - Reels

    private func reelsJson(_ key: String, entry: String, extra: [String: Any] = [:]) -> [String: Any] {
        var template: [String: Any] = [
            "templateType": "reels",
            "entry": ["kind": entry == "direct" || entry == "floating" ? entry : "inline",
                      "inlineStyle": entry] as [String: Any],
            "reels": [["id": "r1", "videoUrl": "https://cdn.test/r1.mp4"]],
        ]
        template["slotKey"] = "reels_slot"
        template["teaser"] = [
            "designWidth": 360,
            "canvas": ["version": 2, "canvasWidth": 360, "canvasHeight": 200, "children": [Any]()] as [String: Any],
        ] as [String: Any]
        template["card"] = [
            "designWidth": 360,
            "canvas": ["version": 2, "canvasWidth": 360, "canvasHeight": 200, "children": [Any]()] as [String: Any],
        ] as [String: Any]
        for (name, value) in extra { template[name] = value }
        return ["id": "\(key)-id", "campaignKey": key, "campaignType": "reels", "templateConfig": template]
    }

    private func invalidReelsJson(_ key: String) -> [String: Any] {
        reelsJson(key, entry: "direct", extra: ["reels": [Any]()])
    }

    // Pins `surfaceArrival` for a reels campaign: each entry claims the surface its sibling types claim.
    @Test("a reels entry is routed by its kind", arguments: [
        ("direct", SurfaceKind.reels),
        ("floating", .floaterCollapsed),
        ("inSlot", .inline(slot: "reels_slot")),
        ("canvas", .inline(slot: "reels_slot")),
    ])
    func reelsArrival(entry: String, expected: SurfaceKind) throws {
        let campaign = try #require(try CampaignModel.fromJson(reelsJson("rl", entry: entry)))
        #expect(campaign.surfaceArrival == expected)
    }

    @Test("a direct reels campaign is busy under a nudge and shows over a collapsed floater")
    func directReelsAgainstOccupants() throws {
        let nudge = FakeSurfaces([occupant(.nudge)])
        let busy = router(nudge, screen: "Home")
            .route(try request(CepDriver(pluginId: "p"), reelsJson("rl", entry: "direct")))
        #expect(reason(busy) == .surfaceBusy)
        #expect(nudge.started == nil)

        let floater = FakeSurfaces([occupant(.floaterCollapsed)])
        let shown = router(floater, screen: "Home")
            .route(try request(CepDriver(pluginId: "p"), reelsJson("rl", entry: "direct")))
        #expect(shown.isAccepted)
    }

    // The inline entries replace nothing that was displayed: a displayed occupant of the slot blocks them.
    @Test("an inline reels entry is busy against a displayed occupant of its slot", arguments: ["inSlot", "canvas"])
    func inlineReelsAgainstSlotOccupant(style: String) throws {
        let held = SurfaceOccupant(
            kind: .inline(slot: "reels_slot"), campaignKey: "held", cepCampaignId: "cep-held",
            isLiveTest: false, hasDisplayed: true)
        let surfaces = FakeSurfaces([held])
        let verdict = router(surfaces, screen: "Home")
            .route(try request(CepDriver(pluginId: "p"), reelsJson("rl", entry: style)))
        #expect(reason(verdict) == .surfaceBusy)
    }

    // An unrenderable reels campaign has no surface, so the cap and the surface rule leave it alone and the
    // trigger reports the real cause (`invalid_reels`) instead of `frequency_capped` or `surface_busy`.
    @Test("an unrenderable reels campaign reaches start past the cap, the suppression and a blocker")
    func invalidReelsIsExemptFromGates() throws {
        let surfaces = FakeSurfaces([occupant(.nudge)])
        var gates = router(surfaces, screen: "Home", capped: true)
        gates.campaignsSuppressed = { true }
        let verdict = gates.route(try request(CepDriver(pluginId: "p"), invalidReelsJson("bad")))

        #expect(verdict.isAccepted)
        #expect(surfaces.started?.campaign.campaignKey == "bad")
        // A valid one is stopped by the same gates.
        let capped = router(FakeSurfaces([]), screen: "Home", capped: true)
            .route(try request(CepDriver(pluginId: "p"), reelsJson("rl", entry: "direct")))
        #expect(reason(capped) == .frequencyCapped)
    }
}
