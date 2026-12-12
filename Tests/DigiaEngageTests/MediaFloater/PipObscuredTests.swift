import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension RenderedUITests {
/// AV-16b (Scenario 3A): a PiP video pauses whenever anything covers it — a Digia nudge, survey,
/// guide, game or story viewer, or a screen the host app presented — whatever `pauseWhenObscured`
/// says (the default is `false`), and plays again when the cover leaves. A PiP the user paused
/// stays paused (#442). The covers are put up through the production controllers, so
/// `SDKInstance.syncFloatersObscured` is what is under test.
@Suite("PiP window: pauses behind any cover, resumes when it leaves (AV-16b)", .serialized,
       .tags(.integration, .pip, .floater, .media),
       .enabled(if: testkitAvailable, testkitSkipReason))
@MainActor
struct PipObscuredTests {

    private static let size = CGSize(width: 390, height: 844)

    @MainActor
    private struct Showing {
        let orchestrator: FloaterOrchestrator
        let root: UIViewController
        var rate: Float { orchestrator.player?.avPlayer.rate ?? 0 }
    }

    private func show(cleanups: inout [() -> Void], waitForPlay: Bool = true) async throws -> Showing {
        let pool = VideoPlayerPool(maxPlayers: 3, makeItem: { AVPlayerItem(url: $0) })
        MediaServices.override(videoPool: pool)
        cleanups.append { MediaServices.reset() }
        activeFloaterWindowGeometryOverride = (CGRect(origin: .zero, size: Self.size), EdgeInsets())
        cleanups.append { activeFloaterWindowGeometryOverride = nil }

        // `pauseWhenObscured` is left out, so it takes its default (`false`).
        let json = try floaterFixture("pip/pip_mute_toggle", setting: [
            (["media", "loop"], true), (["behavior", "autoDismissAfterMs"], 86_400_000),
        ])
        let campaign = try #require(try CampaignModel.fromJson(json, designTokens: fixtureTokens(json)))
        let orchestrator = try #require(SDKInstance.shared.floaterOrchestrator)
        let started = orchestrator.start(
            campaign,
            payload: CEPTriggerPayload(cepCampaignId: "av16_pip", campaignKey: campaign.campaignKey, cepMetadata: [:]),
            screenName: nil)
        try #require(started, "refused: \(orchestrator.lastStartFailureReason ?? "unknown")")
        #expect(orchestrator.state?.config.behavior.pauseWhenObscured == false)

        let window = ComponentTestHost.makeWindow(frame: CGRect(origin: .zero, size: Self.size))
        let root = UIHostingController(rootView: ZStack { Color.black; FloaterOverlayView() }.ignoresSafeArea())
        window.rootViewController = root
        window.makeKeyAndVisible()
        cleanups.append {
            orchestrator.dispose()
            SDKInstance.shared.syncFloatersObscured()
            ComponentTestHost.drainRunLoop(for: 0.2)
            window.rootViewController = nil
            window.isHidden = true
        }
        if waitForPlay {
            try await waitFor("the video plays") {
                !orchestrator.awaitingMedia && (orchestrator.player?.avPlayer.rate ?? 0) > 0
            }
        }
        return Showing(orchestrator: orchestrator, root: root)
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                Issue.record("Timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Puts `cover` up, expects the PiP paused, takes it down, expects it playing again.
    private func expectPausesBehind(_ name: String, on: () throws -> Void, off: () -> Void) async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let showing = try await show(cleanups: &cleanups)
        try on()
        try await waitFor("the PiP pauses behind \(name)") { showing.rate == 0 }
        #expect(showing.orchestrator.state != nil, "the cover must not dismiss the PiP")
        off()
        try await waitFor("the PiP resumes after \(name) closes") { showing.rate > 0 }
    }

    private var payload: CEPTriggerPayload {
        CEPTriggerPayload(cepCampaignId: "av16_cover", campaignKey: "av16_cover", cepMetadata: [:])
    }

    private func nudge() throws -> DigiaNudgePresentation {
        let json = try #require(FixtureLoader.loadFixture(campaignType: "nudge_dialog", fileName: "nudge_dialog"))
        let template = try #require(json["templateConfig"] as? [String: Any])
        let config = try #require(try NudgeConfig.fromJson(template))
        return DigiaNudgePresentation(config: config, payload: payload, variables: nil)
    }

    // Fails if `setObscured` goes back to guarding on `pauseWhenObscured`.
    @Test("a playing PiP pauses behind a nudge and resumes when it closes")
    func pausesBehindNudge() async throws {
        let controller = SDKInstance.shared.controller
        let presentation = try nudge()
        try await expectPausesBehind("a nudge", on: { controller.showNudge(presentation) },
                                     off: { controller.dismissNudge() })
    }

    @Test("a playing PiP pauses behind a survey and resumes when it closes")
    func pausesBehindSurvey() async throws {
        let surveys = SDKInstance.shared.surveyOrchestrator
        let json = try #require(FixtureLoader.loadFixture(campaignType: "survey", fileName: "survey_auto_advance"))
        let config = try #require(try CampaignModel.fromJson(json)?.surveyConfig)
        let payload = self.payload
        try await expectPausesBehind("a survey", on: {
            try #require(surveys.start(payload: payload, config: config))
        }, off: { surveys.dismiss() })
    }

    @Test("a playing PiP pauses behind a guide and resumes when it closes")
    func pausesBehindGuide() async throws {
        let guides = SDKInstance.shared.guideOrchestrator
        let json = try #require(FixtureLoader.loadFixture(campaignType: "guide_tooltip", fileName: "guide_tooltip_arrow_top"))
        let campaign = try #require(try CampaignModel.fromJson(json))
        let payload = self.payload
        try await expectPausesBehind("a guide", on: {
            try #require(guides.start(campaign, payload: payload))
        }, off: { guides.dismiss() })
    }

    // Fails if `syncFloatersObscured` leaves the game out.
    @Test("a playing PiP pauses behind a game and resumes when it closes")
    func pausesBehindGame() async throws {
        let controller = SDKInstance.shared.controller
        try await expectPausesBehind("a game", on: { controller.setGameLoading(true) },
                                     off: { controller.setGameLoading(false) })
    }

    // Fails if `syncFloatersObscured` leaves the story viewer out.
    @Test("a playing PiP pauses behind a story viewer and resumes when it closes")
    func pausesBehindStory() async throws {
        let controller = SDKInstance.shared.controller
        let payload = self.payload
        // The package bundle has no window scene to present the story layer from.
        let container = UIViewController()
        storyLayerContainerOverride = container
        defer { storyLayerContainerOverride = nil }
        try await expectPausesBehind("a story", on: {
            try #require(controller.showStoryOverlay(
                config: InlineStoryConfig(slotKey: "av16", items: []), initialIndex: 0, payload: payload))
        }, off: { controller.dismissStoryOverlay() })
    }

    // Fails if nothing watches the host's presentations: a host sheet leaves the PiP playing.
    @Test("a playing PiP pauses behind a host-presented screen and resumes when it is dismissed")
    func pausesBehindHostModal() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let showing = try await show(cleanups: &cleanups)
        // The package bundle has no UIApplication, so UIKit never finishes a real
        // dismissal here; a root that reports a presentation stands in for the host's
        // window (the hosted AV-16 harness drives a real sheet and alert).
        let hostWindow = UIWindow(frame: CGRect(origin: .zero, size: Self.size))
        let hostRoot = PresentingRoot()
        hostWindow.rootViewController = hostRoot
        SDKInstance.shared.hostWindowForTesting = hostWindow
        cleanups.append { SDKInstance.shared.hostWindowForTesting = nil }
        hostRoot.sheet = UIViewController()
        try await waitFor("the PiP pauses behind the host sheet") { showing.rate == 0 }
        hostRoot.sheet = nil
        try await waitFor("the PiP resumes after the host sheet") { showing.rate > 0 }
    }

    private final class PresentingRoot: UIViewController {
        var sheet: UIViewController?
        override var presentedViewController: UIViewController? { sheet }
    }

    // C-1: fails if a cover already up at start holds the video only with `pauseWhenObscured`.
    @Test("a PiP started under a cover starts paused and plays once the cover leaves")
    func startsPausedUnderCover() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let controller = SDKInstance.shared.controller
        controller.setGameLoading(true)
        cleanups.append { controller.setGameLoading(false) }
        let showing = try await show(cleanups: &cleanups, waitForPlay: false)
        #expect(showing.orchestrator.videoHeld, "a cover up at start must hold the PiP's video")
        try await waitFor("the media is ready") { !showing.orchestrator.awaitingMedia }
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(showing.rate == 0, "a PiP started under a cover must not play")
        controller.setGameLoading(false)
        try await waitFor("the PiP plays once the cover leaves") { showing.rate > 0 }
    }

    // Fails if the expanded PiP counted as a cover over itself.
    @Test("an expanded PiP does not pause itself")
    func expandedPipKeepsPlaying() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let showing = try await show(cleanups: &cleanups)
        showing.orchestrator.expand()
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(showing.orchestrator.surface == .expanded)
        #expect(showing.rate > 0, "the expanded PiP must keep playing")
    }

    // #442: the cover leaving must not override the user's pause.
    @Test("a PiP the user paused stays paused when the cover leaves (#442)")
    func userPausedStaysPaused() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let showing = try await show(cleanups: &cleanups)
        showing.orchestrator.togglePlayback()
        try await waitFor("the user's pause") { showing.rate == 0 }
        let controller = SDKInstance.shared.controller
        controller.showNudge(try nudge())
        try await waitFor("the nudge is up") { controller.activeNudge != nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        controller.dismissNudge()
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(showing.rate == 0, "a PiP the user paused must stay paused")
    }

    @Test("a PiP covered while backgrounded resumes once both the cover and the background end")
    func coverAndBackgroundBothEnd() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let showing = try await show(cleanups: &cleanups)
        let controller = SDKInstance.shared.controller
        showing.orchestrator.setAppForegrounded(false)
        controller.setGameLoading(true)
        try await Task.sleep(nanoseconds: 300_000_000)
        showing.orchestrator.setAppForegrounded(true)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(showing.rate == 0, "still covered")
        controller.setGameLoading(false)
        try await waitFor("the PiP resumes") { showing.rate > 0 }
    }
}
}
