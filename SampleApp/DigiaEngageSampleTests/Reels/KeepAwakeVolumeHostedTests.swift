import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// D24 6 and 7 on real players in real windows: the screen stays awake while the FULL-SCREEN reels player or a story viewer is shown
/// (never in a slot), and volume UP unmutes the reel that has the turn (the volume keys are a fake source here: no hardware key).
@Suite("Keep awake and volume up", .serialized, .tags(.component, .media))
@MainActor
struct KeepAwakeVolumeHostedTests {
    private final class FakeVolume: VolumeObserving, @unchecked Sendable {
        var handler: (@MainActor (Float, Float) -> Void)?
        var live = 0
        private final class Observation { var onEnd: () -> Void = {}; deinit { onEnd() } }
        func observe(_ onChange: @escaping @MainActor (Float, Float) -> Void) -> AnyObject {
            handler = onChange
            live += 1
            let observation = Observation()
            observation.onEnd = { [self] in live -= 1 }
            return observation
        }
        func press(_ old: Float, _ new: Float) { handler?(old, new) }
    }

    private func idle(_ value: Bool) { UIApplication.shared.isIdleTimerDisabled = value }

    private func settle(_ seconds: TimeInterval = 0.5) { TouchSynthesizer.drainRunLoop(for: seconds) }

    // Fails if the full-screen player stops holding the idle timer (`.keepsScreenAwake(embedded == nil)` in `ReelsPlayer`), or lets go of it
    // wrongly: it must be on while shown and back to the host's value when the window goes.
    @Test("the full-screen player disables the idle timer while shown and restores the host's value", arguments: [false, true])
    func fullScreenKeepsAwake(hostHad: Bool) async throws {
        idle(hostHad)
        defer { idle(false) }
        let rig = try ReelsHostedRig(count: 2)
        defer { rig.tearDown() }
        _ = await rig.wait { UIApplication.shared.isIdleTimerDisabled }
        #expect(UIApplication.shared.isIdleTimerDisabled, "awake while the player is shown")
        rig.tearDown()
        settle()
        #expect(UIApplication.shared.isIdleTimerDisabled == hostHad, "back to what the host had")
    }

    // Fails if an `inSlot` player takes the idle timer (the full-screen-only condition `embedded == nil` dropped).
    @Test("an inSlot player never disables the idle timer")
    func slotDoesNotKeepAwake() async throws {
        idle(false)
        defer { idle(false) }
        let rig = try await ReelsInlineHostedRig(style: "inSlot")
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.wait("the slot plays") { (rig.player(0)?.positionMs ?? 0) > 500 }
        #expect(!UIApplication.shared.isIdleTimerDisabled)
    }

    private struct Viewer: View {
        var body: some View {
            let entry = StoryViewerEntry(
                stories: [StoryItemConfig(type: .image, url: "https://viewer.test/0.jpg", duration: 600_000)],
                startIndex: 0, handover: nil, restartOnCompleted: false, startMuted: true,
                defaultDurationMs: 600_000, reporter: NoReporter(), onDismiss: {}, playbackAllowed: true)
            return StoryViewer(entry: entry) { (_: StoryViewerContext) -> Color in Color.clear }
        }
    }

    @MainActor private final class NoReporter: StoryViewerReporter {}

    // Fails if the story viewer does not hold the idle timer (`.keepsScreenAwake` in `StoryViewer`) or never puts it back.
    @Test("the story viewer disables the idle timer while shown and restores it")
    func storyViewerKeepsAwake() throws {
        idle(false)
        defer { idle(false) }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: Viewer())
        window.makeKeyAndVisible()
        settle()
        #expect(UIApplication.shared.isIdleTimerDisabled)
        window.rootViewController = nil
        window.isHidden = true
        settle()
        #expect(!UIApplication.shared.isIdleTimerDisabled)
    }

    // Fails if volume up does not reach the session (the player not observing, or `chooseMuted(false)` not called) or the sound is not
    // claimed by the video (the engine's `isMuted` stays true).
    @Test("volume up unmutes the full-screen reel; volume down does not mute it again")
    func fullScreenVolumeUp() async throws {
        let volume = FakeVolume()
        let rig = try ReelsHostedRig(count: 2, volume: volume)
        defer { rig.tearDown() }
        #expect(await rig.waitPlaying())
        let player = try #require(rig.player(0))
        #expect(player.avPlayer.isMuted)
        volume.press(0.6, 0.5)
        settle()
        #expect(player.avPlayer.isMuted, "down does nothing")
        volume.press(0.5, 0.6)
        #expect(await rig.wait { player.avPlayer.isMuted == false }, "up unmutes")
        volume.press(0.6, 0.5)
        settle()
        #expect(!player.avPlayer.isMuted, "down never mutes")
    }

    // Fails if the observation outlives the player (`stopVolumeWatch` on disappear).
    @Test("the volume observation is released when the player goes")
    func observationReleased() async throws {
        let volume = FakeVolume()
        let rig = try ReelsHostedRig(count: 2, volume: volume)
        _ = await rig.waitPlaying()
        #expect(volume.live == 1)
        rig.tearDown()
        settle()
        #expect(volume.live == 0)
    }

    // Fails if the slot without the turn is unmuted too (the `playing` term or the slot's active-only watch), or the slot with it is not.
    @Test("volume up unmutes the in-slot player that has the turn only")
    func slotWithTheTurn() async throws {
        let volume = FakeVolume()
        let rig = try await ReelsInlineHostedRig(style: "inSlot", host: .twoSlots, volume: volume)
        defer { rig.tearDown() }
        _ = try rig.deliver()
        _ = try rig.deliverSecond()
        try await rig.wait("a slot plays") { (rig.player(0)?.positionMs ?? 0) > 500 || (rig.player(0, second: true)?.positionMs ?? 0) > 500 }
        let firstHas = rig.player(0) != nil
        let player = try #require(rig.player(0, second: !firstHas))
        #expect(player.avPlayer.isMuted)
        volume.press(0.4, 0.5)
        try await rig.wait("the slot with the turn is unmuted") { player.avPlayer.isMuted == false }
        #expect(volume.live == 1, "only the slot with the turn listens: the other has no observation to unmute it")
    }
}
}
