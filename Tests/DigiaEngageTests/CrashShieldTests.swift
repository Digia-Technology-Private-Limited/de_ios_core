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
/// Break-once validation per test is noted on each test; breaking the named
/// production line makes that test fail, restoring it passes again.
@MainActor
@Suite("CrashShield dismissal", .serialized)
struct CrashShieldTests {
    private struct TestCrashError: Error {}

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

    // Production lines: `dismissCampaignsForFailure`'s per-surface loop with
    // `dismissForFailure(cepCampaignId:)`, `coordinator.cancelCampaign` and
    // `events.resetImpression`, reached through `handleFailure`'s hint
    // short-circuit (no frame evidence needed).
    // Break-once: `NudgeCampaignSurface.dismissForFailure` calling `end` with
    // `.userClose` instead of `.cancelled` fails the reason assertions;
    // `dismissCampaignsForFailure` skipping `resetImpression` fails the
    // re-armed-impression assertion; matching by `campaignKey` instead of
    // `cepCampaignId` dismisses nothing here (key "n1" != id "cep-n").
    @Test("a hinted failure dismisses that campaign and leaves the other alone")
    func hintedFailureDismissesOnlyThatCampaign() async throws {
        let sdk = try await makeSdk([nudgeJson("n1"), inlineJson("i1")])
        defer { CrashShield.resetForTesting() }
        let nudge = PresentationRecorder(sdk.deliver(
            CEPTriggerPayload(cepCampaignId: "cep-n", campaignKey: "n1", cepMetadata: [:])))
        sdk.nudgeOrchestrator.reportNudgeImpression()
        let inline = PresentationRecorder(sdk.deliver(
            CEPTriggerPayload(cepCampaignId: "cep-i", campaignKey: "i1", cepMetadata: [:])))
        let inlinePayload = try #require(
            sdk.inlineController.slotOccupants.first { $0.payload.cepCampaignId == "cep-i" }?.payload)
        sdk.inlineReporter.reportSlotFirstRender(inlinePayload)
        #expect(sdk.dwellTracker.elapsedMs("cep-n") != nil)
        #expect(sdk.events.hasImpressed("cep-i"))

        var seen: [ShieldFailure] = []
        CrashShield.recordSink = { seen.append($0) }
        CrashShield.handleFailure(source: .surface, error: TestCrashError(), campaignHint: "cep-n")

        #expect(sdk.controller.activeNudge == nil)
        #expect(nudge.dismissReason == .cancelled)
        // The nudge's dwell is consumed, so a re-trigger impresses afresh.
        #expect(sdk.dwellTracker.elapsedMs("cep-n") == nil)
        // The inline occupant is untouched: still slotted, still impressed,
        // presentation still live.
        #expect(sdk.inlineController.slotOccupants.contains { $0.payload.cepCampaignId == "cep-i" })
        #expect(sdk.events.hasImpressed("cep-i"))
        #expect(inline.outcome == nil)

        // A second failure names the other campaign: nothing is blocklisted,
        // so it dismisses exactly the same way, and its impression mark is
        // forgotten so a re-trigger impresses afresh.
        CrashShield.handleFailure(source: .surface, error: TestCrashError(), campaignHint: "cep-i")
        #expect(!sdk.inlineController.slotOccupants.contains { $0.payload.cepCampaignId == "cep-i" })
        #expect(!sdk.events.hasImpressed("cep-i"))
        #expect(inline.dismissReason == .cancelled)

        #expect(seen.map(\.campaignIds) == [["cep-n"], ["cep-i"]])
        #expect(seen.allSatisfy { !$0.isThirdParty && $0.source == .surface })
        #expect(seen.allSatisfy { $0.errorName.contains("TestCrashError") && $0.sdkFrames.count <= 10 })

        let dismissed = try await digiaEvents(sdk, named: "Digia Experience Dismissed")
        #expect(dismissed.count == 1)
        #expect(dismissed.first?["dismiss_reason"] as? String == "cancelled")
        let clicked = try await digiaEvents(sdk, named: "Digia Experience Clicked")
        #expect(clicked.isEmpty)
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
        CrashShield.handleFailure(source: .surface, error: TestCrashError(), campaignHint: "cep-s")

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
        CrashShield.handleFailure(source: .surface, error: TestCrashError(), campaignHint: "cep-n")

        #expect(nudge.dropReason == .cancelled)
    }

    // Production line: the `guard !handling else { return }` re-entrancy guard
    // in `handleFailure`. (Not break-validated by edit: removing the guard
    // diverges instead of failing — the sink re-enters without bound. The
    // `calls == 1` assertion below pins the guard: without it the sink runs
    // again for the re-entrant failure, and again, until the stack gives out.)
    @Test("a failing record sink does not loop")
    func failingRecordSinkDoesNotLoop() async throws {
        let sdk = try await makeSdk([nudgeJson("n1")])
        defer { CrashShield.resetForTesting() }
        _ = PresentationRecorder(sdk.deliver(
            CEPTriggerPayload(cepCampaignId: "cep-n", campaignKey: "n1", cepMetadata: [:])))
        sdk.nudgeOrchestrator.reportNudgeImpression()

        var calls = 0
        CrashShield.recordSink = { _ in
            calls += 1
            CrashShield.handleFailure(source: .task, error: TestCrashError())
        }
        CrashShield.handleFailure(source: .surface, error: TestCrashError(), campaignHint: "cep-n")
        #expect(calls == 1)
        #expect(sdk.controller.activeNudge == nil)
    }

    // Production lines: `CrashShield.install`'s hook assignment reached via
    // `EngageShield.report(_:_:campaign:)`.
    // Break-once: assigning `defaultFailureLog` in `install` leaves the nudge
    // up and the presentation unsettled.
    @Test("install wires reports to dismissal")
    func installWiresReportsToDismissal() async throws {
        let sdk = try await makeSdk([nudgeJson("n1")])
        defer { CrashShield.resetForTesting() }
        let nudge = PresentationRecorder(sdk.deliver(
            CEPTriggerPayload(cepCampaignId: "cep-n", campaignKey: "n1", cepMetadata: [:])))
        sdk.nudgeOrchestrator.reportNudgeImpression()

        CrashShield.install()
        EngageShield.report(.surface, TestCrashError(), campaign: "cep-n")

        #expect(sdk.controller.activeNudge == nil)
        #expect(nudge.dismissReason == .cancelled)
    }

    // Production lines: `handleFailure`'s `failureFrames` ObjC branch and the
    // `source == .cepCallback` third-party bit.
    // Break-once: always reading `Thread.callStackSymbols` fails the frames
    // assertion; deriving `isThirdParty` any other way fails that assertion.
    @Test("an ObjC failure carries its own frames and the third-party bit")
    func objcFailureCarriesOwnFramesAndThirdPartyBit() async throws {
        _ = try await makeSdk([nudgeJson("n1")])
        defer { CrashShield.resetForTesting() }
        var seen: ShieldFailure?
        CrashShield.recordSink = { seen = $0 }
        CrashShield.handleFailure(
            source: .cepCallback,
            error: ObjCExceptionFailure(
                name: "TestRaise",
                frames: [
                    "$s11DigiaEngage16NudgeOrchestratorC11reportNudgeyyF",
                    "CrashShield.handleFailure",
                ]),
            campaignHint: nil)
        let failure = try #require(seen)
        #expect(failure.errorName == "NSException.TestRaise")
        #expect(failure.isThirdParty)
        // The exception's own frames, minus the shield's own.
        #expect(failure.sdkFrames == ["$s11DigiaEngage16NudgeOrchestratorC11reportNudgeyyF"])
        // Nothing on screen carries the (nil) hint, so nothing is dismissed.
        #expect(failure.campaignIds.isEmpty)
    }
}
