import AVFoundation
import Testing

@testable import DigiaEngage

/// Volume UP unmutes the playing, muted reel (D24 7) over a fake volume source: the decision of ``ReelsPlayerModel/volumeChanged(old:new:)``
/// and the life of the observation.
@MainActor
@Suite("Volume up unmutes", .tags(.unit))
struct VolumeUnmuteTests {
    private final class FakeVolume: VolumeObserving, @unchecked Sendable {
        final class Observation { var onEnd: () -> Void = {}; deinit { onEnd() } }
        var handler: (@MainActor (Float, Float) -> Void)?
        var observations = 0
        var live = 0
        func observe(_ onChange: @escaping @MainActor (Float, Float) -> Void) -> AnyObject {
            handler = onChange
            observations += 1
            live += 1
            let observation = Observation()
            observation.onEnd = { [self] in live -= 1 }
            return observation
        }
        func press(from old: Float, to new: Float) { handler?(old, new) }
    }

    private func model(muted: Bool = true, embedded: Bool = false, image: Bool = false) -> ReelsPlayerModel {
        var config = ReelsPlayerConfig()
        config.startMuted = muted
        let reel = Reel(
            id: "r0", videoUrl: image ? nil : "https://cdn.test/0.mp4", posterUrl: nil, overlay: nil, imageUrl: image ? "https://cdn.test/0.jpg" : nil)
        return ReelsPlayerModel(
            reels: [reel, reel], startIndex: 0, config: config, lowClass: false, host: ReelsPlayerHost(), embedded: embedded)
    }

    private func playing(_ model: ReelsPlayerModel, _ value: Bool = true) { model.callbacks(for: 0).onPlayingChanged(value) }

    // Fails if the up direction is read as `new < old`, or the unmute is not `chooseMuted(false)` (the mute button's own path).
    @Test("volume up on a muted, playing reel unmutes it")
    func upUnmutes() {
        let model = model()
        let volume = FakeVolume()
        playing(model)
        model.startVolumeWatch(volume)
        volume.press(from: 0.4, to: 0.5)
        #expect(!model.session.muted)
    }

    // Fails if a drop unmutes too (the direction test `new > old` missing).
    @Test("volume down changes nothing")
    func downKeepsMuted() {
        let model = model()
        let volume = FakeVolume()
        playing(model)
        model.startVolumeWatch(volume)
        volume.press(from: 0.5, to: 0.4)
        #expect(model.session.muted)
    }

    // Fails if an unmuted reel is touched: `session.muted` guard missing, so volume up would re-announce an unmute (or mute on a toggle).
    @Test("an unmuted reel stays as it is")
    func alreadyUnmuted() {
        let model = model(muted: false)
        let volume = FakeVolume()
        playing(model)
        model.startVolumeWatch(volume)
        volume.press(from: 0.4, to: 0.5)
        #expect(!model.session.muted)
    }

    // Fails if the `playing` term is missing: a reel the person paused, a cover over the player or a slot without the turn would unmute.
    @Test("a reel that is not playing (paused, covered, no turn) is not unmuted")
    func notPlaying() {
        let model = model(embedded: true)
        let volume = FakeVolume()
        model.startVolumeWatch(volume)
        volume.press(from: 0.4, to: 0.5)
        #expect(model.session.muted, "nothing plays: no turn, paused or covered")
        playing(model)
        volume.press(from: 0.5, to: 0.6)
        #expect(!model.session.muted, "an in-slot player that has the turn unmutes")
    }

    // Fails if the pause that arrives after the play is forgotten (`playingPages` not removed on false).
    @Test("a reel paused after it played is not unmuted")
    func pausedAgain() {
        let model = model()
        let volume = FakeVolume()
        playing(model)
        playing(model, false)
        model.startVolumeWatch(volume)
        volume.press(from: 0.4, to: 0.5)
        #expect(model.session.muted)
    }

    // Fails if an image reel unmutes the session (it has no sound, as `slotTap`'s own rule).
    @Test("an image reel has no sound to unmute")
    func imageReel() {
        let model = model(image: true)
        let volume = FakeVolume()
        playing(model)
        model.startVolumeWatch(volume)
        volume.press(from: 0.4, to: 0.5)
        #expect(model.session.muted)
    }

    // Fails if the watch is not dropped on stop (`volumeWatch = nil`), or a second start stacks another observation.
    @Test("the observation is released on stop and started once")
    func observationLife() {
        let model = model()
        let volume = FakeVolume()
        model.startVolumeWatch(volume)
        model.startVolumeWatch(volume)
        #expect(volume.observations == 1 && volume.live == 1)
        model.stopVolumeWatch()
        #expect(volume.live == 0)
    }

    // D24-r1-11. Fails if the activation waits for nothing (the old one-shot check at the start: nothing activates when the engine sets
    // `.ambient` after the watch began), activates a category that is not `.ambient` (a host's `.playback` would be activated), or
    // ignores the route and category change notification.
    @Test("the session is activated when its category becomes ambient after the watch began, and never before or for another category")
    func activatesWhenTheCategoryBecomesAmbient() {
        let center = NotificationCenter()
        var category = AVAudioSession.Category.soloAmbient
        var activations = 0
        let activation = AmbientSessionActivation(center: center, category: { category }, activate: { activations += 1 })
        #expect(activations == 0, "a default category is not activated")
        category = .playback
        center.post(name: AVAudioSession.routeChangeNotification, object: nil)
        #expect(activations == 0, "a host's own category is never activated")
        category = .ambient
        center.post(name: AVAudioSession.routeChangeNotification, object: nil)
        #expect(activations == 1, "the engine's first borrow set .ambient: activate")
        withExtendedLifetime(activation) {}
    }

    // Fails if the watch no longer activates an `.ambient` session at once (the first showing after a launch whose engine already set it).
    @Test("a session that is already ambient is activated when the watch starts")
    func activatesAtOnceWhenAmbient() {
        var activations = 0
        let activation = AmbientSessionActivation(center: NotificationCenter(), category: { .ambient }, activate: { activations += 1 })
        #expect(activations == 1)
        withExtendedLifetime(activation) {}
    }
}
