import AVFoundation
@testable import DigiaVideoEngine
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

@MainActor
final class HostedCallActivity: CallActivity {
    var hasLiveCall = false {
        didSet { changes.forEach { $0() } }
    }
    private var changes: [@MainActor () -> Void] = []

    func observe(_ changed: @escaping @MainActor () -> Void) { changes.append(changed) }
}

extension HostedUITests {
/// D24 items 2 and 3: pulling the notification centre or Control Center (the app stays in front but resigns active), and the
/// system's other audio events, over a real reels player. A call holds the reel and preserves
/// its sound choice. Other media interruptions use the engine's mute and continue behavior.
@Suite("Reels shade pull and interruptions", .serialized, .tags(.component, .media))
@MainActor
struct ShadePullSoundTests {
    private final class MuteLog: ReelsPlayerObserver {
        var changes: [Bool] = []
        /// Every play-state report of the settled reel: what the watch time of the visit follows (I9).
        var playing: [Bool] = []
        func onMuted(_ muted: Bool) { changes.append(muted) }
        func onPlayingChanged(_ page: Int, playing: Bool) { if page == 0 { self.playing.append(playing) } }
    }

    private func post(_ name: Notification.Name, _ info: [AnyHashable: Any]? = nil) {
        NotificationCenter.default.post(name: name, object: nil, userInfo: info)
    }

    private func interruption(_ type: AVAudioSession.InterruptionType, resume: Bool = false) {
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if type == .ended { info[AVAudioSessionInterruptionOptionKey] = resume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0 }
        post(AVAudioSession.interruptionNotification, info)
    }

    /// A lock or the home button as the device delivers it: resign active, background, and an audio interruption that began because the app
    /// was suspended (`variant`), which may never end. Then the return.
    private func leaveApp(_ variant: String) {
        post(UIApplication.willResignActiveNotification)
        post(UIApplication.didEnterBackgroundNotification)
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        if variant != "plain" { info[AVAudioSessionInterruptionReasonKey] = AVAudioSession.InterruptionReason.appWasSuspended.rawValue }
        post(AVAudioSession.interruptionNotification, info)
    }

    private func returnToApp(_ variant: String) {
        post(UIApplication.willEnterForegroundNotification)
        post(UIApplication.didBecomeActiveNotification)
        if variant == "endedNoResume" { interruption(.ended, resume: false) }
    }

    private func unmutedRig() async throws -> (ReelsHostedRig, MuteLog, DigiaVideoPlayer) {
        let log = MuteLog()
        var config = ReelsPlayerConfig()
        config.startMuted = false
        let rig = try ReelsHostedRig(config: config, observer: log)
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())
        try #require(await rig.wait { !player.avPlayer.isMuted && MediaServices.current.videoPool.sound.hasOwner }, "an unmuted reel owns the sound")
        return (rig, log, player)
    }

    // Fails if a resign-active / become-active pair (the shade, Control Center, the notification centre, another app's PiP) pauses
    // the reel again (`ReelsPlayer` must listen to the background, not to resign-active), mutes the session or the player, or
    // loses the sound claim (D24-2, D24-3).
    @Test("a shade pull does not pause the reel or touch its sound, and the session stays unmuted", arguments: [0.05, 0.5, 2.0])
    func shadePullKeepsPlaying(shadeSeconds: Double) async throws {
        let (rig, log, player) = try await unmutedRig()
        defer { rig.tearDown() }

        post(UIApplication.willResignActiveNotification)
        let at = player.positionMs
        await rig.pause(shadeSeconds + 0.4)
        #expect(player.isPlaying, "the reel plays on while the shade is down")
        #expect(player.positionMs > at + 200, "and its playhead advances")
        post(UIApplication.didBecomeActiveNotification)

        await rig.pause(0.3)
        #expect(player.isPlaying)
        #expect(!player.avPlayer.isMuted, "the player still has its sound")
        #expect(MediaServices.current.videoPool.sound.hasOwner, "and holds it")
        #expect(!log.changes.contains(true), "the session was never muted: \(log.changes)")
    }

    // Fails if the background stops pausing the reel (a swap of apps, home, the lock), or its return stops playing it on from the
    // same place with its sound and the session unmuted, within a second (D24-3).
    @Test("the background pauses the reel and coming back plays it on with its sound within a second")
    func backgroundPausesAndRecovers() async throws {
        let (rig, log, player) = try await unmutedRig()
        defer { rig.tearDown() }

        post(UIApplication.willResignActiveNotification)
        post(UIApplication.didEnterBackgroundNotification)
        try #require(await rig.wait { !player.isPlaying })
        let held = player.positionMs
        post(UIApplication.willEnterForegroundNotification)
        post(UIApplication.didBecomeActiveNotification)

        #expect(await rig.wait(1) { player.isPlaying }, "plays on within a second")
        #expect(player.positionMs >= held - 60)
        #expect(!player.avPlayer.isMuted)
        #expect(!log.changes.contains(true), "the session was never muted: \(log.changes)")
        let resumed = player.positionMs
        await rig.pause(0.5)
        #expect(player.positionMs > resumed + 200, "the playhead advances after coming back")
    }

    // Fails if the person's own mute stops surviving a shade pull (the resume would unmute it by itself).
    @Test("a muted reel stays muted after the background")
    func mutedStaysMuted() async throws {
        let log = MuteLog()
        let rig = try ReelsHostedRig(observer: log)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())
        #expect(player.avPlayer.isMuted)

        post(UIApplication.didEnterBackgroundNotification)
        try #require(await rig.wait { !player.isPlaying })
        post(UIApplication.didBecomeActiveNotification)
        #expect(await rig.wait(1) { player.isPlaying })
        #expect(player.avPlayer.isMuted)
    }

    // Fails if another app's audio starting while the app was away stops muting the reel on its return as before (AV-03): that one
    // is a real audio event.
    @Test("another app's audio that started while the app was in the background still mutes the reel on its return")
    func otherAudioDuringShadeMutes() async throws {
        let (rig, log, player) = try await unmutedRig()
        defer { rig.tearDown() }
        let session = MediaServices.current.videoPool.soundSession
        let before = session.operations.isOtherAudioPlaying
        defer { session.operations.isOtherAudioPlaying = before }

        post(UIApplication.didEnterBackgroundNotification)
        try #require(await rig.wait { !player.isPlaying })
        session.operations.isOtherAudioPlaying = { true }
        post(UIApplication.didBecomeActiveNotification)

        #expect(await rig.wait(1) { player.isPlaying }, "plays on")
        #expect(await rig.wait(1) { player.avPlayer.isMuted }, "muted beside the other app's audio")
        #expect(log.changes.last == true)
    }

    // Fails if an audio interruption (a call) stops pausing the reel (`ReelsPlayerModel.audioInterruptionChanged` into the playback
    // gate), mutes the session or the player (the engine's own mute of the playing video, read as another app's audio), drops the
    // sound claim, restarts the reel, or never resumes it, with or without `shouldResume`. The play-state reports are what the visit's
    // `watch_ms` follows: a report of "not playing" for the call and "playing" after it (D24 decision c).
    @Test("an audio interruption pauses the reel without muting the session; its end plays on from the same place with its sound", arguments: [false, true])
    func interruptionPausesAndResumes(shouldResume: Bool) async throws {
        let calls = HostedCallActivity()
        AudioInterruptionWatch.callActivityForTesting = calls
        defer { AudioInterruptionWatch.callActivityForTesting = nil }
        let (rig, log, player) = try await unmutedRig()
        defer { rig.tearDown() }
        let playingBefore = log.playing.count

        interruption(.began)
        calls.hasLiveCall = true
        #expect(await rig.wait(1) { !player.isPlaying }, "the reel is paused for the call")
        #expect(log.playing.count > playingBefore && log.playing.last == false, "its watch time stops: \(log.playing)")
        let pausedAt = player.positionMs
        await rig.pause(0.6)
        #expect(!player.isPlaying)
        #expect(player.positionMs < pausedAt + 150, "the playhead stands still while the call lasts")
        #expect(!log.changes.contains(true), "the session was not muted by the interruption: \(log.changes)")

        post(UIApplication.didEnterBackgroundNotification)
        post(UIApplication.willEnterForegroundNotification)
        post(UIApplication.didBecomeActiveNotification)
        interruption(.ended, resume: shouldResume)
        await rig.pause(0.4)
        #expect(!player.isPlaying, "returning and an audio end both leave the live call held")
        calls.hasLiveCall = false
        #expect(await rig.wait(2) { player.isPlaying }, "it plays on when the call ends")
        #expect(log.playing.last == true, "and its watch time counts again")
        #expect(player.positionMs >= pausedAt - 100 && player.positionMs < pausedAt + 1_500, "from where it paused: \(pausedAt) then \(player.positionMs)")
        #expect(!player.avPlayer.isMuted, "with the sound the person chose")
        #expect(await rig.wait(1) { MediaServices.current.videoPool.sound.hasOwner }, "which it owns")
        #expect(!log.changes.contains(true), "the session never muted: \(log.changes)")
        let resumed = player.positionMs
        await rig.pause(0.5)
        #expect(player.positionMs > resumed + 200, "the playhead advances")
    }

    @Test("a foreground media interruption without an end keeps the reel advancing muted")
    func unmatchedMediaInterruption() async throws {
        let (rig, log, player) = try await unmutedRig()
        defer { rig.tearDown() }
        interruption(.began)
        try #require(await rig.wait(2) { player.avPlayer.isMuted && log.changes.last == true })
        let position = player.positionMs
        #expect(await rig.wait(2) { player.positionMs > position + 200 })
    }

    // Fails if the resume stops claiming the sound as the person's own (`ReelsVideoPage` `claimSoundAfterInterruption`, the page's play
    // with `showAgain`): another app's audio still reported as playing when the call ends is read by the engine as "another app's audio
    // is playing, play muted" (AV-03), the session is muted by it, and the reel resumes silent although the person had its sound on.
    @Test("a call that ends while other audio is still reported does not mute the session: the resume is the person's own play")
    func resumeClaimsTheSound() async throws {
        let calls = HostedCallActivity()
        AudioInterruptionWatch.callActivityForTesting = calls
        defer { AudioInterruptionWatch.callActivityForTesting = nil }
        let (rig, log, player) = try await unmutedRig()
        defer { rig.tearDown() }
        let session = MediaServices.current.videoPool.soundSession
        let before = session.operations.isOtherAudioPlaying
        defer { session.operations.isOtherAudioPlaying = before }

        interruption(.began)
        calls.hasLiveCall = true
        try #require(await rig.wait(1) { !player.isPlaying })
        session.operations.isOtherAudioPlaying = { true }
        interruption(.ended, resume: true)
        calls.hasLiveCall = false

        #expect(await rig.wait(2) { player.isPlaying }, "it plays on")
        #expect(!player.avPlayer.isMuted, "with its sound")
        #expect(!log.changes.contains(true), "the session was not muted by the refusal: \(log.changes)")
    }

    // Fails if an interruption mutes a reel that the person muted themselves, or un-mutes it on the way (the resume must put the
    // session's choice back, which for a muted session is muted), or leaves it paused.
    @Test("a muted reel stays muted through a call")
    func mutedReelThroughACall() async throws {
        let calls = HostedCallActivity()
        AudioInterruptionWatch.callActivityForTesting = calls
        defer { AudioInterruptionWatch.callActivityForTesting = nil }
        let log = MuteLog()
        let rig = try ReelsHostedRig(observer: log)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())

        interruption(.began)
        calls.hasLiveCall = true
        try #require(await rig.wait(1) { !player.isPlaying })
        interruption(.ended, resume: true)
        calls.hasLiveCall = false
        #expect(await rig.wait(2) { player.isPlaying })
        #expect(player.avPlayer.isMuted)
    }

    // Fails if a pause the person made before the call is undone by its end (the claim must not play a reel the person paused), or the
    // call forgets where the tap left the reel.
    @Test("a reel the person paused stays paused through a call")
    func tapPausedReelThroughACall() async throws {
        let calls = HostedCallActivity()
        AudioInterruptionWatch.callActivityForTesting = calls
        defer { AudioInterruptionWatch.callActivityForTesting = nil }
        let (rig, _, player) = try await unmutedRig()
        defer { rig.tearDown() }
        let centre = CGPoint(x: rig.size.width / 2, y: rig.size.height / 2)
        try TouchSynthesizer.tap(at: centre, in: rig.window)
        try #require(await rig.wait { !player.isPlaying }, "the tap paused it")

        interruption(.began)
        calls.hasLiveCall = true
        await rig.pause(0.3)
        interruption(.ended, resume: true)
        calls.hasLiveCall = false
        await rig.pause(0.8)
        #expect(!player.isPlaying, "still the person's pause")
        #expect(!player.avPlayer.isMuted, "with the person's sound")
    }

    // Fails if the interruption's pause leaves the reel frozen when it comes inside a shade pull (the gates are independent).
    @Test("an interruption during a shade pull pauses the reel and the end plays it on")
    func interruptionInsideShade() async throws {
        let calls = HostedCallActivity()
        AudioInterruptionWatch.callActivityForTesting = calls
        defer { AudioInterruptionWatch.callActivityForTesting = nil }
        let (rig, _, player) = try await unmutedRig()
        defer { rig.tearDown() }

        post(UIApplication.willResignActiveNotification)
        interruption(.began)
        calls.hasLiveCall = true
        #expect(await rig.wait(1) { !player.isPlaying }, "paused for the call")
        interruption(.ended, resume: true)
        calls.hasLiveCall = false
        post(UIApplication.didBecomeActiveNotification)
        #expect(await rig.wait(2) { player.isPlaying }, "plays on")
    }

    // Fails if a shade pull takes the in-slot reel's turn (`SlotExposureView` read `applicationState != .active` as not exposed):
    // it must keep playing with its sound; the background still gives its players back, and its return plays it on with its sound.
    @Test("an in-slot reel the person unmuted plays on through a shade pull and keeps its sound across the background")
    func inSlotThroughShadeAndBackground() async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", count: 3, host: .swiftUIScroll, metered: nil, startMuted: true, overlay: nil, chrome: nil)
        defer { rig.tearDown(); SlotExposureView.applicationState = { UIApplication.shared.applicationState } }
        _ = try rig.deliver()
        try await rig.wait("reel 0 plays") { (rig.player(0)?.positionMs ?? 0) > 1_000 }
        try await rig.harness.tap(text: "Unmute reels")
        try await rig.wait("it has its sound") { rig.player(0)?.avPlayer.isMuted == false }

        SlotExposureView.applicationState = { .inactive }
        post(UIApplication.willResignActiveNotification)
        let at = rig.player(0)?.positionMs ?? 0
        try await rig.harness.settle(1.0)
        #expect(rig.player(0)?.isPlaying == true, "the slot keeps its turn and plays on while the shade is down")
        #expect((rig.player(0)?.positionMs ?? 0) > at + 300)
        #expect(rig.player(0)?.avPlayer.isMuted == false)
        SlotExposureView.applicationState = { .active }
        post(UIApplication.didBecomeActiveNotification)
        try await rig.harness.settle(0.4)
        #expect(rig.player(0)?.avPlayer.isMuted == false, "the sound is the person's still")

        SlotExposureView.applicationState = { .background }
        post(UIApplication.didEnterBackgroundNotification)
        try await rig.wait("the background gives the slot's players back") { rig.player(0) == nil }
        SlotExposureView.applicationState = { .active }
        post(UIApplication.didBecomeActiveNotification)
        try await rig.wait("the reel plays again") { rig.player(0)?.isPlaying == true }
        try await rig.wait("with its sound") { rig.player(0)?.avPlayer.isMuted == false }
        #expect(rig.harness.element(text: "Mute reels") != nil, "and the button still says it is on")
    }

    // Fails if a lock or the home button leaves the reel frozen: the device delivers an audio interruption that began because the app was
    // suspended and may never deliver its end, so the call pause (`ReelsPlayerModel.audioInterrupted`) must not hold for it, and
    // the background trip must clear any interruption left over; the reel plays on from the same place with the person's sound.
    @Test("the background and back resumes the reel at the same place with its sound, whatever interruption the lock delivered", arguments: ["suspended", "plain", "endedNoResume"])
    func backgroundTripResumes(variant: String) async throws {
        let (rig, log, player) = try await unmutedRig()
        defer { rig.tearDown() }

        leaveApp(variant)
        try #require(await rig.wait(1) { !player.isPlaying }, "paused in the background")
        let held = player.positionMs
        await rig.pause(0.4)
        returnToApp(variant)

        #expect(await rig.wait(3) { player.isPlaying }, "plays on after coming back")
        #expect(player.positionMs >= held - 100 && player.positionMs < held + 2_500, "from the same place: \(held) then \(player.positionMs)")
        #expect(!player.avPlayer.isMuted, "with the person's sound")
        #expect(!log.changes.contains(true), "the session never muted: \(log.changes)")
        let resumed = player.positionMs
        await rig.pause(0.5)
        #expect(player.positionMs > resumed + 200, "the playhead advances")
    }

    // Fails if the return from the background plays a reel the person had paused (the trip's resume must be the page's own state).
    @Test("a reel the person paused stays paused through the background")
    func tapPausedThroughBackground() async throws {
        let (rig, _, player) = try await unmutedRig()
        defer { rig.tearDown() }
        try TouchSynthesizer.tap(at: CGPoint(x: rig.size.width / 2, y: rig.size.height / 2), in: rig.window)
        try #require(await rig.wait { !player.isPlaying })

        leaveApp("suspended")
        await rig.pause(0.3)
        returnToApp("suspended")
        await rig.pause(0.8)
        #expect(!player.isPlaying)
    }

    // Fails if the in-slot reel stays frozen after a lock whose interruption never ended.
    @Test("an in-slot reel resumes after a lock trip with the interruption left open")
    func inSlotBackgroundTrip() async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", count: 3, host: .swiftUIScroll, metered: nil, startMuted: true, overlay: nil, chrome: nil)
        defer { rig.tearDown(); SlotExposureView.applicationState = { UIApplication.shared.applicationState } }
        _ = try rig.deliver()
        try await rig.wait("reel 0 plays") { (rig.player(0)?.positionMs ?? 0) > 1_000 }
        try await rig.harness.tap(text: "Unmute reels")
        try await rig.wait("it has its sound") { rig.player(0)?.avPlayer.isMuted == false }

        SlotExposureView.applicationState = { .background }
        leaveApp("suspended")
        try await rig.wait("the background gives the slot's players back") { rig.player(0) == nil }
        SlotExposureView.applicationState = { .active }
        returnToApp("suspended")
        try await rig.wait("the reel plays again") { rig.player(0)?.isPlaying == true }
        try await rig.wait("with its sound") { rig.player(0)?.avPlayer.isMuted == false }
        #expect(rig.harness.element(text: "Mute reels") != nil)
    }

    // Fails if the in-slot player does not follow the call (its model is the full-screen one's: `ReelsPlayer` is the same view), or the call
    // takes the slot's turn (the players would be given back and the reel restart), or it mutes the person's sound: the slot's reel
    // pauses where it is for the call and plays on after it, unmuted, with the button still saying the sound is on.
    @Test("an in-slot reel the person unmuted pauses for a call and plays on after it with its sound")
    func inSlotThroughACall() async throws {
        let calls = HostedCallActivity()
        AudioInterruptionWatch.callActivityForTesting = calls
        defer { AudioInterruptionWatch.callActivityForTesting = nil }
        let rig = try await ReelsInlineHostedRig(style: "inSlot", count: 3, host: .swiftUIScroll, metered: nil, startMuted: true, overlay: nil, chrome: nil)
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.wait("reel 0 plays") { (rig.player(0)?.positionMs ?? 0) > 1_000 }
        try await rig.harness.tap(text: "Unmute reels")
        try await rig.wait("it has its sound") { rig.player(0)?.avPlayer.isMuted == false }

        interruption(.began)
        calls.hasLiveCall = true
        try await rig.wait("the call pauses the slot's reel") { rig.player(0)?.isPlaying == false }
        let at = rig.player(0)?.positionMs ?? 0
        try await rig.harness.settle(0.6)
        #expect((rig.player(0)?.positionMs ?? 0) < at + 150, "it stands still while the call lasts")
        #expect(rig.harness.element(text: "Mute reels") != nil, "the session's sound is the person's still: the button says it is on")

        interruption(.ended, resume: true)
        calls.hasLiveCall = false
        try await rig.wait("it plays on") { rig.player(0)?.isPlaying == true }
        #expect((rig.player(0)?.positionMs ?? 0) >= at - 100, "from where it paused, not from 0")
        #expect(rig.player(0)?.avPlayer.isMuted == false)
        #expect(rig.harness.element(text: "Mute reels") != nil)
    }

    // Fails if the carousel's Step Viewed gate starts counting a slot as exposed while the app is inactive (the analytics rule is
    // `.active` only; only the playback readers stay through a shade pull).
    @Test("the exposure of the analytics reader still needs an active app; the playback reader needs only a foreground one")
    func exposureRules() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true; SlotExposureView.applicationState = { UIApplication.shared.applicationState } }
        var results: [String: Bool] = [:]
        for (name, stays) in [("analytics", false), ("playback", true)] {
            let view = SlotExposureView(staysThroughInactive: stays)
            view.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
            view.onChange = { results[name] = $0 }
            SlotExposureView.applicationState = { .active }
            window.rootViewController?.view.addSubview(view)
            view.check()
            try await Task.sleep(nanoseconds: 100_000_000)
            #expect(results[name] == true, "\(name) exposed while active")
            SlotExposureView.applicationState = { .inactive }
            view.check()
            try await Task.sleep(nanoseconds: 100_000_000)
            #expect(results[name] == stays, "\(name) while inactive")
            SlotExposureView.applicationState = { .background }
            view.check()
            try await Task.sleep(nanoseconds: 100_000_000)
            #expect(results[name] == false, "\(name) in the background")
            view.removeFromSuperview()
        }
    }
}
}
