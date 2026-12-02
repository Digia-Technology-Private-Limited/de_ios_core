import Foundation
import SDWebImage
import SnapshotTesting
import SwiftUI
import Testing
import UIKit
@testable import DigiaEngage

extension RenderedUITests {
/// Pixel goldens for the pre-canvas survey shape iOS still renders: legacy block-based surveys (no
/// `layoutMode: canvas`). Their fixtures live in `sdk_testing_fixtures/campaigns/legacy_survey/`.
///
/// One golden per fixture, of its first screen. A fixture added to the directory gets a golden
/// with no code change (record it with `RECORD_SNAPSHOTS=true ./run-tests.sh survey`).
@Suite("Legacy fixture goldens", .serialized, .tags(.survey))
struct LegacyGoldenTests {

    // MARK: - Legacy surveys

    /// Decoded by `CampaignModel.fromJson` (the `SurveyConfigModel.from` branch), started on the
    /// SDK's survey orchestrator and drawn by the production `SurveyRenderer`, as
    /// `SurveyGoldenTests` does for the canvas surveys.
    @Test("matches the legacy survey fixture golden", .tags(.golden),
          arguments: FixtureLoader.fixtureNames(campaignType: "legacy_survey"))
    @MainActor
    func testLegacySurveyFixtureGolden(fixture: String) async throws {
        await clearImageCaches()
        let json = try #require(
            FixtureLoader.loadFixture(campaignType: "legacy_survey", fileName: fixture),
            "Failed to load fixture legacy_survey/\(fixture).json"
        )
        let campaign = try #require(
            try CampaignModel.fromJson(json, designTokens: fixtureTokens(json)),
            "Fixture must decode to a campaign")
        let config = try #require(campaign.surveyConfig, "Fixture must decode to a survey")
        try #require(config.canvasSurvey == nil, "A legacy fixture must take the block-based path")

        let orchestrator = SDKInstance.shared.surveyOrchestrator
        let started = orchestrator.start(
            payload: CEPTriggerPayload(
                cepCampaignId: "test_legacy_survey", campaignKey: campaign.campaignKey, cepMetadata: [:]),
            config: config
        )
        try #require(started, "Survey orchestrator refused the fixture")

        let window = Self.makeSurveyWindow()
        defer {
            orchestrator.dismiss()
            ComponentTestHost.cleanupOverlayWindow(window)
        }
        try await Task.sleep(nanoseconds: UInt64(config.timeDelayMs + 800) * 1_000_000)

        assertSurfaceGolden(
            ComponentTestHost.settledImage(of: window),
            surface: "legacy_survey",
            named: fixture,
            precision: 1.0,
            perceptualPrecision: 0.98
        )
    }

    /// `WebImage` draws a memory-cache hit and an asynchronous load through different decode paths,
    /// and other suites load the same Test Kit images first; start every golden from empty caches
    /// (as `PipGoldenTests` does) so a fixture renders the same in a full run as alone.
    @MainActor
    private func clearImageCaches() async {
        SDImageCache.shared.clearMemory()
        DigiaImagePipeline.imageCache.clearMemory()
        await withCheckedContinuation { done in SDImageCache.shared.clearDisk { done.resume() } }
        await withCheckedContinuation { done in DigiaImagePipeline.imageCache.clearDisk { done.resume() } }
    }

    /// A key window with the survey layer over a plain host, as `DigiaHost` stacks them. Sized to
    /// the screen (`GoldenScreen`'s), which the survey falls back to for its window frame.
    @MainActor
    private static func makeSurveyWindow() -> UIWindow {
        let window = ComponentTestHost.makeWindow()
        let bounds = window.bounds
        let rootVC = UIViewController()
        rootVC.view.frame = bounds
        // Not white: the survey's light surfaces would blend into a white host.
        rootVC.view.backgroundColor = UIColor(red: 0x26 / 255, green: 0xA6 / 255, blue: 0x9A / 255, alpha: 1)
        let overlayVC = UIHostingController(
            rootView: SurveyRenderer(orchestrator: SDKInstance.shared.surveyOrchestrator)
        )
        overlayVC.view.frame = bounds
        overlayVC.view.backgroundColor = .clear
        rootVC.addChild(overlayVC)
        rootVC.view.addSubview(overlayVC.view)
        overlayVC.didMove(toParent: rootVC)
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        return window
    }
}
}
