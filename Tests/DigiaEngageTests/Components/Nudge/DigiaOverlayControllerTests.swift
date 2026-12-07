import Foundation
import Testing
import UIKit
@testable import DigiaEngage

@Suite("Digia overlay controller", .serialized, .tags(.nudge, .unit))
struct DigiaOverlayControllerTests {

    private func makeNudgePresentation(
        id: String,
        autoDismissAfterMs: Int = 0
    ) -> DigiaNudgePresentation {
        guard let fixture = FixtureLoader.loadFixture(campaignType: "nudge_dialog", fileName: "nudge_dialog"),
              var templateConfig = fixture["templateConfig"] as? [String: Any] else {
            fatalError("Failed to load nudge_dialog fixture")
        }
        var container = templateConfig["container"] as? [String: Any] ?? [:]
        container["autoDismissAfterMs"] = autoDismissAfterMs
        templateConfig["container"] = container
        guard let config = try? NudgeConfig.fromJson(templateConfig) else {
            fatalError("Failed to parse nudge config")
        }
        return DigiaNudgePresentation(
            config: config,
            payload: CEPTriggerPayload(cepCampaignId: id, campaignKey: "campaign_1", cepMetadata: [:]),
            variables: nil
        )
    }

    @Test("showNudge and dismissNudge update activeNudge state") @MainActor
    func testShowAndDismissNudge() {
        let controller = DigiaOverlayController()
        let presentation = makeNudgePresentation(id: "ctrl_test_1")

        controller.showNudge(presentation)
        #expect(controller.activeNudge?.id == "ctrl_test_1")

        controller.dismissNudge()
        #expect(controller.activeNudge == nil)
    }

    @Test("forceNudgeDismiss clears activeNudge instantly") @MainActor
    func testForceNudgeDismiss() {
        let controller = DigiaOverlayController()
        let presentation = makeNudgePresentation(id: "ctrl_test_2")

        controller.showNudge(presentation)
        #expect(controller.activeNudge?.id == "ctrl_test_2")

        controller.forceNudgeDismiss()
        #expect(controller.activeNudge == nil)
    }

    @Test("startNudgeAutoDismiss fires after configured delay") @MainActor
    func testAutoDismissFires() async throws {
        let controller = SDKInstance.shared.controller
        let presentation = makeNudgePresentation(id: "ctrl_test_auto", autoDismissAfterMs: 30)

        controller.showNudge(presentation)
        #expect(controller.activeNudge?.id == "ctrl_test_auto")

        controller.startNudgeAutoDismiss()
        #expect(controller.activeNudge?.id == "ctrl_test_auto")

        // Wait for 30ms auto-dismiss task to fire and dismiss (poll up to 1s)
        for _ in 0..<50 {
            if controller.activeNudge == nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(controller.activeNudge == nil)
    }

    @Test("startNudgeAutoDismiss does not fire when autoDismissAfterMs is zero or negative") @MainActor
    func testAutoDismissZeroIgnored() async throws {
        let controller = DigiaOverlayController()
        let presentation = makeNudgePresentation(id: "ctrl_test_zero", autoDismissAfterMs: 0)

        controller.showNudge(presentation)
        #expect(controller.activeNudge?.id == "ctrl_test_zero")

        controller.startNudgeAutoDismiss()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(controller.activeNudge?.id == "ctrl_test_zero")

        controller.forceNudgeDismiss()
    }

    // Fails if `takeNudgeCtaTap` stops refusing a tap after one has started closing the nudge (a
    // quick double tap on a CTA reports two clicks again), refuses a tap on a CTA that leaves the
    // nudge up, or lets the refusal outlive the nudge it was for (the next nudge's CTA would do
    // nothing).
    @Test("a nudge takes one tap on a CTA that closes it, and every tap on one that does not") @MainActor
    func testCtaTapTakenOnceWhenItClosesTheNudge() {
        let controller = DigiaOverlayController()
        controller.showNudge(makeNudgePresentation(id: "ctrl_test_cta"))

        // A CTA that leaves the nudge up counts every time it is tapped.
        #expect(controller.takeNudgeCtaTap([.openUrl("https://example.com")]))
        #expect(controller.takeNudgeCtaTap([.openUrl("https://example.com")]))

        // One that closes it counts once. Its close is deferred, so the nudge is
        // still on screen when the second tap lands.
        #expect(controller.takeNudgeCtaTap([.dismiss]))
        #expect(controller.activeNudge != nil)
        #expect(!controller.takeNudgeCtaTap([.dismiss]))
        #expect(!controller.takeNudgeCtaTap([.openUrl("https://example.com")]))

        // The refusal ends with that nudge: the next nudge's CTA is taken again.
        controller.dismissNudge()
        controller.showNudge(makeNudgePresentation(id: "ctrl_test_cta_next"))
        #expect(controller.takeNudgeCtaTap([.dismiss]))
    }

    // Fails if: `showStoryOverlay` records the story as open when the present did not happen, or stops
    // recording it when it did. A headless test may have no screen to present from; either way the
    // answer and the recorded state must agree.
    @Test("showStoryOverlay records the story only when it was shown, and dismissStoryOverlay clears it") @MainActor
    func testStoryOverlayState() {
        let controller = DigiaOverlayController()
        let config = InlineStoryConfig(slotKey: "test_slot", items: [])
        let payload = CEPTriggerPayload(cepCampaignId: "story_campaign", campaignKey: "campaign_1", cepMetadata: [:])

        let shown = controller.showStoryOverlay(config: config, initialIndex: 0, payload: payload)
        #expect((controller.activeStoryOverlay != nil) == shown)
        if shown {
            #expect(controller.activeStoryOverlay?.config.slotKey == "test_slot")
            #expect(controller.activeStoryOverlay?.payload.cepCampaignId == "story_campaign")
        }

        controller.dismissStoryOverlay()
        #expect(controller.activeStoryOverlay == nil)
    }
}
