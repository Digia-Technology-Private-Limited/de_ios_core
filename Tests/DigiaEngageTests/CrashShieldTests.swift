import Foundation
import Testing
@testable import DigiaEngage

/// CrashShield end-to-end: one failure takes only the implicated campaign off
/// the screen, through the real surfaces, coordinator and emitter.
///
/// The harness mirrors `SurfaceRound3Tests.makeSdk`: a real `SDKInstance` with
/// a mock network client, campaigns delivered through `deliver`, impressions
/// reported the way the renderers report them. `CrashShield.sdkOverride`
/// points the shield at the test instance; `resetForTesting()` clears it.
///
/// The dismissal is posted to the main queue, so tests await it with `posted()`.
@MainActor
@Suite("CrashShield dismissal", .serialized)
struct CrashShieldTests {
    private struct TestCrashError: Error {}

    private func posted() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func fail(_ cepCampaignId: String, source: ShieldSource = .render) {
        CrashShield.handleFailure(
            source: source, error: TestCrashError(),
            campaign: ShieldCampaign(cepCampaignId: cepCampaignId))
    }

    private func deliver(_ sdk: SDKInstance, _ id: String, _ key: String) -> PresentationRecorder {
        PresentationRecorder(sdk.deliver(
            CEPTriggerPayload(cepCampaignId: id, campaignKey: key, cepMetadata: [:])))
    }

    private func makeSdk(_ campaigns: [[String: Any]]) async throws -> SDKInstance {
        let suite = { UserDefaults(suiteName: "digia.test.\(UUID().uuidString)")! }
        let sdk = {
            let instance = SDKInstance(
                defaults: suite(), legacyDefaults: suite(), makeNetworkClient: { _ in MockNetworkClient() }
            )
            instance.onHostMounted(SDKInstance.testHostId)
            return instance
        }()
        try await sdk.initialize(DigiaConfig(apiKey: "test_key"))
        sdk.setCampaignsForTesting(try campaigns.map { try #require(try CampaignModel.fromJson($0)) })
        CrashShield.sdkOverride = sdk
        return sdk
    }

    private func digiaEvents(_ sdk: SDKInstance, named name: String) async throws -> [[String: Any]] {
        try? await Task.sleep(nanoseconds: 100_000_000)
        let analytics = try #require(sdk.services?.analyticsService)
        return await analytics.queue.peek(maxCount: 100).compactMap { entry in
            guard let eventName = entry.payload["event_name"] as? String, eventName == name else { return nil }
            return entry.payload["properties"] as? [String: Any]
        }
    }

    // Production lines: `handleFailure`'s posted `dismissCampaignsForFailure`
    // and that method's per-surface loop, `cancelCampaign` and `resetImpression`.
    @Test("a failure closes that campaign after the current turn and leaves the other alone")
    func closesOnlyThatCampaign() async throws {
        let sdk = try await makeSdk([nudgeJson("n1"), inlineJson("i1")])
        defer { CrashShield.resetForTesting() }
        let nudge = deliver(sdk, "cep-n", "n1")
        sdk.nudgeOrchestrator.reportNudgeImpression()
        let inline = deliver(sdk, "cep-i", "i1")
        let inlinePayload = try #require(
            sdk.inlineController.slotOccupants.first { $0.payload.cepCampaignId == "cep-i" }?.payload)
        sdk.inlineReporter.reportSlotFirstRender(inlinePayload)

        var seen: [ShieldFailure] = []
        // Set again before each failure: a parallel suite initializing an SDK
        // reinstalls the sink while this test is suspended.
        CrashShield.recordSink = { seen.append($0) }
        fail("cep-n")
        // Never inside the caller, which may be a `body`.
        #expect(sdk.controller.activeNudge != nil)
        await posted()

        #expect(sdk.controller.activeNudge == nil)
        #expect(nudge.dismissReason == .cancelled)
        #expect(sdk.dwellTracker.elapsedMs("cep-n") == nil)
        #expect(sdk.events.hasImpressed("cep-i"))
        #expect(inline.outcome == nil)

        CrashShield.recordSink = { seen.append($0) }
        fail("cep-i")
        await posted()
        #expect(!sdk.events.hasImpressed("cep-i"))
        #expect(inline.dismissReason == .cancelled)

        // The dashboard key, never the delivery id.
        #expect(seen.map(\.campaignKey) == ["n1", "i1"])
        #expect(seen.map(\.surfaceType) == ["nudge", "inline"])
        #expect(seen.allSatisfy { $0.attribution == "hint" && $0.source == .render })
        let clicked = try await digiaEvents(sdk, named: "Digia Experience Clicked")
        #expect(clicked.isEmpty)
    }

    // Production line: the `replaced` check in `dismissCampaignsForFailure`.
    @Test("a delivery that replaced the failed one before the dismissal ran stays")
    func replacementStays() async throws {
        let sdk = try await makeSdk([inlineJson("i1")])
        defer { CrashShield.resetForTesting() }
        _ = deliver(sdk, "cep-i", "i1")
        let first = try #require(sdk.inlineController.slotOccupants.first?.payload)
        CrashShield.recordSink = { _ in }
        CrashShield.handleFailure(source: .render, error: TestCrashError(), campaign: ShieldCampaign(first))
        let second = deliver(sdk, "cep-i", "i1")
        await posted()
        #expect(second.outcome == nil)
        #expect(!sdk.inlineController.slotOccupants.isEmpty)
    }

    // Production lines: `SurveySurface.dismissForFailure` → `end(...,
    // .cancelled)` → `markSurveyDismissed` (not the silent `dismiss()`).
    // Break-once: routing `dismissForFailure` through `surveyOrchestrator.dismiss()`
    // leaves the presentation unsettled (this test's outcome assertion fails)
    // and emits no Dismissed event (the props assertions fail).
    @Test("a crashed survey ends through its close path")
    func crashedSurveyEndsThroughClosePath() async throws {
        let sdk = try await makeSdk([surveyJson("s1")])
        defer { CrashShield.resetForTesting() }
        let survey = PresentationRecorder(sdk.deliver(
            CEPTriggerPayload(cepCampaignId: "cep-s", campaignKey: "s1", cepMetadata: [:])))
        let token = try #require(sdk.surveyOrchestrator.state?.token)
        sdk.surveyOrchestrator.bindProgress(token: token) { (2, 1) }
        sdk.surveyReporter.reportSurveyStarted()

        CrashShield.recordSink = { _ in }
        fail("cep-s")
        await posted()

        #expect(sdk.surveyOrchestrator.state == nil)
        #expect(survey.dismissReason == .cancelled)
        let dismissed = try await digiaEvents(sdk, named: "Digia Experience Dismissed")
        #expect(dismissed.count == 1)
        #expect(dismissed.first?["dismiss_reason"] as? String == "cancelled")
        #expect(dismissed.first?["abandoned_at_item"] as? Int == 2)
        #expect(dismissed.first?["answered_count"] as? Int == 1)
        let clicked = try await digiaEvents(sdk, named: "Digia Experience Clicked")
        #expect(clicked.isEmpty)
    }

    // Production line: `coordinator.cancelCampaign` in
    // `dismissCampaignsForFailure` — the backstop for a delivery whose surface
    // already tore down (or never started).
    // Break-once: removing the `cancelCampaign` call leaves the presentation
    // pending (it would hang until the acceptance watchdog fires).
    @Test("a failure with no occupant still settles the live presentation")
    func failureWithNoOccupantSettlesPresentation() async throws {
        let sdk = try await makeSdk([nudgeJson("n1")])
        defer { CrashShield.resetForTesting() }
        let nudge = PresentationRecorder(sdk.deliver(
            CEPTriggerPayload(cepCampaignId: "cep-n", campaignKey: "n1", cepMetadata: [:])))
        // Tear the overlay down out-of-band, with no lifecycle event: the
        // occupant is gone but the presentation is still pending — the shape
        // a crash between routing and first draw leaves behind.
        sdk.controller.dismissNudge()
        #expect(nudge.outcome == nil)

        CrashShield.recordSink = { _ in }
        fail("cep-n")
        await posted()

        #expect(nudge.dropReason == .cancelled)
    }

    // Production lines: `CampaignMark.run` and the `mark:` that `handleFailure` reads.
    @Test("a failure while a campaign is being started names it without a hint")
    func campaignMarkAttributes() async throws {
        let sdk = try await makeSdk([nudgeJson("n1")])
        defer { CrashShield.resetForTesting() }
        var seen: ShieldFailure?
        CrashShield.recordSink = { seen = $0 }
        CampaignMark.run(ShieldCampaign(cepCampaignId: "cep-n", campaignKey: "n1")) {
            CrashShield.handleFailure(source: .callback, error: TestCrashError())
        }
        #expect(seen?.attribution == "context")
        #expect(seen?.campaignKey == "n1")
        #expect(CampaignMark.current == nil)
        await posted()
        _ = sdk
    }

    // Production lines: `leaf`'s `ObjCGuard.run` and its `handleFailure`.
    @Test("an NSException in a leaf call is reported and closes the campaign")
    func leafException() async throws {
        let sdk = try await makeSdk([nudgeJson("n1")])
        defer { CrashShield.resetForTesting() }
        let nudge = deliver(sdk, "cep-n", "n1")
        sdk.nudgeOrchestrator.reportNudgeImpression()
        var seen: ShieldFailure?
        CrashShield.recordSink = { seen = $0 }
        let completed = CrashShield.leaf(.callback, surface: .nudge) {
            NSException(name: .init("TestRaise"), reason: nil, userInfo: nil).raise()
        }
        await posted()
        #expect(!completed)
        #expect(seen?.errorName == "NSException.TestRaise")
        #expect(nudge.dismissReason == .cancelled)
    }

    // Production lines: `ShieldPoint.pass` and `DigiaFault.parse`/`consume`.
    @Test("an armed fault fails its entry point as often as counted, for its campaign only")
    func faultPoint() async throws {
        let sdk = try await makeSdk([nudgeJson("fault_nudge")])
        defer {
            DigiaFault.arm("")
            CrashShield.resetForTesting()
        }
        let nudge = deliver(sdk, "cep-n", "fault_nudge")
        sdk.nudgeOrchestrator.reportNudgeImpression()
        let payload = try #require(sdk.controller.activeNudge?.payload)
        var seen: [ShieldFailure] = []
        CrashShield.recordSink = { seen.append($0) }

        DigiaFault.arm("nudge.callback@another#1, nudge.timer@fault_nudge#1:objc")
        #expect(ShieldPoint.pass(.nudge, .callback, payload))
        #expect(!ShieldPoint.pass(.nudge, .timer, payload))
        #expect(ShieldPoint.pass(.nudge, .timer, payload))
        await posted()

        #expect(seen.map(\.errorName) == ["NSException.DigiaInjectedFault"])
        #expect(seen.map(\.source) == [.timer])
        #expect(nudge.dismissReason == .cancelled)
    }

    // Production line: `install`'s `recordSink` assignment.
    @Test("install arms persistence and reset disarms it")
    func installArmsPersistence() {
        CrashShield.install(healthSink: HealthSink())
        defer { CrashShield.resetForTesting() }
        #expect(CrashShield.recordSink != nil)
        CrashShield.resetForTesting()
        #expect(CrashShield.recordSink == nil)
    }
}
