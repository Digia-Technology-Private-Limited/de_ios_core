import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension RenderedUITests {
/// AV-09 (Scenario 2): the PiP video pauses the moment the app resigns active (App Switcher,
/// Control Center, a call banner) — not only once it reaches the background — and plays again
/// when the app is active once more, unless the user had paused it (#442 / AV-10) or a modal
/// covers it. The lifecycle notifications are posted on `NotificationCenter`, so the production
/// `SDKInstance` observers are what is under test.
///
/// A large on-screen HUD shows the phase, app state and the PiP's rate, so a screen recording
/// (which has no audio track) shows the behaviour. `TEST_RUNNER_AV09_RECORD=1` slows each phase
/// down for recording.
@Suite("PiP window: pauses on resign active, resumes on become active (AV-09)", .serialized,
       .tags(.integration, .pip, .floater, .media),
       .enabled(if: testkitAvailable, testkitSkipReason))
@MainActor
struct PipResignActiveTests {

    @MainActor
    final class Hud: ObservableObject {
        @Published var phase = "1. PiP playing"
        @Published var appState = "ACTIVE"
        @Published var pip = "—"
    }

    private struct Host: View {
        @ObservedObject var hud: Hud
        var body: some View {
            ZStack(alignment: .top) {
                Color.black
                VStack(alignment: .leading, spacing: 14) {
                    Text("AV-09 PiP lifecycle").font(.system(size: 22, weight: .heavy)).foregroundColor(.white)
                    row("PHASE", hud.phase, .yellow)
                    row("APP STATE", hud.appState, hud.appState == "ACTIVE" ? .green : .orange)
                    row("PIP VIDEO", hud.pip, hud.pip.hasPrefix("PLAYING") ? .green : .red)
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(white: 0.12))
                .padding(.top, 60)
                FloaterOverlayView()
            }
            .ignoresSafeArea()
        }
        private func row(_ label: String, _ value: String, _ color: Color) -> some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.system(size: 16, weight: .bold)).foregroundColor(.gray)
                Text(value).font(.system(size: 26, weight: .black)).foregroundColor(color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static let size = CGSize(width: 390, height: 844)
    private static let recording = ProcessInfo.processInfo.environment["AV09_RECORD"] == "1"

    @MainActor
    private struct Showing {
        let orchestrator: FloaterOrchestrator
        let hud: Hud
        var rate: Float { orchestrator.player?.avPlayer.rate ?? 0 }
    }

    private func show(_ overrides: [([String], Any)] = [], cleanups: inout [() -> Void]) async throws -> Showing {
        let pool = VideoPlayerPool(maxPlayers: 3, makeItem: { AVPlayerItem(url: $0) })
        MediaServices.override(videoPool: pool)
        cleanups.append { MediaServices.reset() }
        activeFloaterWindowGeometryOverride = (CGRect(origin: .zero, size: Self.size), EdgeInsets())
        cleanups.append { activeFloaterWindowGeometryOverride = nil }

        let json = try floaterFixture("pip/pip_mute_toggle", setting: overrides + [
            (["media", "loop"], true), (["behavior", "autoDismissAfterMs"], 86_400_000),
        ])
        let campaign = try #require(try CampaignModel.fromJson(json, designTokens: fixtureTokens(json)))
        let orchestrator = try #require(SDKInstance.shared.floaterOrchestrator)
        let started = orchestrator.start(
            campaign,
            payload: CEPTriggerPayload(cepCampaignId: "av09_pip", campaignKey: campaign.campaignKey, cepMetadata: [:]),
            screenName: nil)
        try #require(started, "refused: \(orchestrator.lastStartFailureReason ?? "unknown")")

        let hud = Hud()
        let window = ComponentTestHost.makeWindow(frame: CGRect(origin: .zero, size: Self.size))
        window.rootViewController = UIHostingController(rootView: Host(hud: hud))
        window.makeKeyAndVisible()
        cleanups.append {
            orchestrator.dispose()
            ComponentTestHost.drainRunLoop(for: 0.2)
            window.rootViewController = nil
            window.isHidden = true
        }
        try await waitFor("the video plays") {
            !orchestrator.awaitingMedia && (orchestrator.player?.avPlayer.rate ?? 0) > 0
                && (orchestrator.player?.avPlayer.currentTime().seconds ?? 0) > 0.3
        }
        let showing = Showing(orchestrator: orchestrator, hud: hud)
        log(showing, "PiP started")
        return showing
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

    /// Lets the main queue run the observers' `Task { @MainActor }` hops, then holds for the
    /// recording when one is being made.
    private func settle(_ showing: Showing, hold: Double = 2.5) async throws {
        try await Task.sleep(nanoseconds: 300_000_000)
        refresh(showing)
        if Self.recording {
            let end = Date().addingTimeInterval(hold)
            while Date() < end { try await Task.sleep(nanoseconds: 100_000_000); refresh(showing) }
        }
    }

    private func refresh(_ showing: Showing) {
        let rate = showing.rate
        showing.hud.pip = rate > 0 ? "PLAYING (rate=\(Int(rate)))" : "PAUSED (rate=0)"
    }

    private func log(_ showing: Showing, _ event: String) {
        refresh(showing)
        let t = showing.orchestrator.player?.avPlayer.currentTime().seconds ?? 0
        print("[AV-09] \(event) | phase=\(showing.hud.phase) | app=\(showing.hud.appState) | pip=\(showing.hud.pip) | t=\(String(format: "%.2f", t))")
    }

    private func post(_ name: Notification.Name, _ state: String, _ showing: Showing) async throws {
        showing.hud.appState = state
        NotificationCenter.default.post(name: name, object: UIApplication.shared)
        try await settle(showing)
        log(showing, "posted \(name.rawValue)")
    }

    // Fails if SDKInstance.swift drops the `willResignActiveNotification` observer: the PiP keeps
    // playing (rate=1) in the App Switcher / Control Center until didEnterBackground.
    @Test("resign active pauses the playing PiP at once; become active resumes it")
    func resignActivePausesAndBecomeActiveResumes() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let showing = try await show(cleanups: &cleanups)
        try await settle(showing)
        log(showing, "phase 1")

        showing.hud.phase = "2. willResignActive (App Switcher / Control Center)"
        try await post(UIApplication.willResignActiveNotification, "INACTIVE (willResignActive)", showing)
        #expect(showing.rate == 0, "PiP must pause on willResignActive")

        showing.hud.phase = "3. didBecomeActive (Auto-resume)"
        try await post(UIApplication.didBecomeActiveNotification, "ACTIVE", showing)
        #expect(showing.rate > 0, "PiP paused by resigning active must resume")

        showing.hud.phase = "4. User-paused PiP across resign/active"
        showing.orchestrator.togglePlayback()
        try await settle(showing)
        log(showing, "user paused")
        #expect(showing.rate == 0)
        try await post(UIApplication.willResignActiveNotification, "INACTIVE (willResignActive)", showing)
        try await post(UIApplication.didBecomeActiveNotification, "ACTIVE", showing)
        #expect(showing.rate == 0, "a PiP the user paused stays paused (#442)")
    }

    // Fails if a second `setAppForegrounded(false)` (didEnterBackground after willResignActive)
    // overwrote `resumeAfterBackground` with false: the PiP would stay paused on return.
    @Test("resign active then background then foreground then active resumes the PiP")
    func fullBackgroundRoundTripResumes() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let showing = try await show(cleanups: &cleanups)
        try await post(UIApplication.willResignActiveNotification, "INACTIVE (willResignActive)", showing)
        #expect(showing.rate == 0)
        try await post(UIApplication.didEnterBackgroundNotification, "BACKGROUND", showing)
        #expect(showing.rate == 0)
        try await post(UIApplication.willEnterForegroundNotification, "INACTIVE (willEnterForeground)", showing)
        try await post(UIApplication.didBecomeActiveNotification, "ACTIVE", showing)
        #expect(showing.rate > 0)
    }

    @Test("a user-paused PiP stays paused through a full background round trip (#442)")
    func userPausedStaysPausedThroughBackground() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let showing = try await show(cleanups: &cleanups)
        showing.orchestrator.togglePlayback()
        try await settle(showing)
        #expect(showing.rate == 0)
        try await post(UIApplication.willResignActiveNotification, "INACTIVE", showing)
        try await post(UIApplication.didEnterBackgroundNotification, "BACKGROUND", showing)
        try await post(UIApplication.willEnterForegroundNotification, "INACTIVE", showing)
        try await post(UIApplication.didBecomeActiveNotification, "ACTIVE", showing)
        #expect(showing.rate == 0)
    }

    @Test("an obscured PiP does not resume on become active")
    func obscuredPipDoesNotResume() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let showing = try await show(cleanups: &cleanups)
        try await post(UIApplication.willResignActiveNotification, "INACTIVE", showing)
        #expect(showing.rate == 0)
        // A real cover (a game opening), so `SDKInstance.syncFloatersObscured` keeps it obscured.
        SDKInstance.shared.controller.setGameLoading(true)
        cleanups.append { SDKInstance.shared.controller.setGameLoading(false) }
        try await settle(showing)
        try await post(UIApplication.didBecomeActiveNotification, "ACTIVE", showing)
        #expect(showing.rate == 0, "an obscured PiP must not resume")
    }
}
}
