import Foundation
import Testing
@testable import DigiaEngage

/// How a story floater, and a floating reels entry that rides on it, ends. The exit animation draws
/// the window, so a window that never painted must not get one: its exit would be the first time it
/// is drawn, and `markVisible` would send a Viewed after the drop (YB2 / F22).
///
/// Fixture: `floater/floater_story_video`, with a fade-out exit animation set on the loaded copy.
/// `disableExitAnimationForTesting` is left off: the tests exist to see the animation.
@Suite("Media floater: story floater cancelled before it shows", .tags(.unit, .floater))
@MainActor
struct MediaFloaterStoryCancelBeforeShownTests {

    private final class Recorded {
        var visible = 0
        var dismissed: (reason: FloaterDismissReason, wasVisible: Bool)?
    }

    private func started() throws -> (FloaterStoryOrchestrator, Recorded) {
        var json = try fixture("floater/floater_story_video")
        var template = try #require(json["templateConfig"] as? [String: Any])
        var collapsed = template["collapsed"] as? [String: Any] ?? [:]
        collapsed["exitAnimation"] = ["type": "fade_out", "durationMs": 300]
        template["collapsed"] = collapsed
        json["templateConfig"] = template
        let campaign = try #require(try CampaignModel.fromJson(json, designTokens: fixtureTokens(json)))

        let recorded = Recorded()
        let orchestrator = FloaterStoryOrchestrator(
            onDismissed: { _, reason, _, wasVisible in recorded.dismissed = (reason, wasVisible) },
            onCompleted: { _ in },
            onStepViewed: { _ in },
            onStepDismissed: { _ in },
            onVisible: { _ in recorded.visible += 1 }
        )
        let started = orchestrator.start(
            campaign,
            payload: CEPTriggerPayload(
                cepCampaignId: "cancel-before-shown", campaignKey: campaign.campaignKey, cepMetadata: [:]),
            screenName: nil
        )
        try #require(started, "\(orchestrator.lastStartFailureReason ?? "")")
        return (orchestrator, recorded)
    }

    // Fails if: floater_story_orchestrator.swift `dismiss` loses `visible` from the exit-animation
    // `guard`. The window then stays mounted through its exit (the fade is authored), its first
    // frame calls `markVisible` while closing, and a Viewed follows the Dropped.
    @Test("a window that never painted ends at once, with no exit animation")
    func neverPaintedEndsAtOnce() throws {
        let (orchestrator, recorded) = try started()
        defer { orchestrator.dispose() }

        orchestrator.dismiss(.invalidated)

        let dismissed = try #require(recorded.dismissed)
        #expect(!dismissed.wasVisible)
        #expect(!orchestrator.closing)
        #expect(orchestrator.state == nil)
        #expect(recorded.visible == 0)
    }

    @Test("a window that painted animates out before it is gone")
    func paintedAnimatesOut() throws {
        let (orchestrator, recorded) = try started()
        defer { orchestrator.dispose() }
        orchestrator.markVisible(token: try #require(orchestrator.state).token)

        orchestrator.dismiss(.invalidated)

        let dismissed = try #require(recorded.dismissed)
        #expect(dismissed.wasVisible)
        #expect(orchestrator.closing)
        #expect(orchestrator.state != nil)
        #expect(recorded.visible == 1)
    }
}
