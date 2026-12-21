import AVFoundation
@testable import DigiaVideoEngine
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

extension HostedUITests {
/// A real reels player through a shade pull, a background trip or an audio interruption.
@Suite("Reels shade pull and interruptions", .serialized, .tags(.component, .media))
@MainActor
struct ShadePullSoundTests {
    private final class MuteLog: ReelsPlayerObserver {
        var changes: [Bool] = []
        func onMuted(_ muted: Bool) { changes.append(muted) }
    }

    private func post(_ name: Notification.Name, _ info: [AnyHashable: Any]? = nil) {
        NotificationCenter.default.post(name: name, object: nil, userInfo: info)
    }

    private func interruption(
        _ type: AVAudioSession.InterruptionType, resume: Bool = false, reason: AVAudioSession.InterruptionReason? = nil
    ) {
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if let reason { info[AVAudioSessionInterruptionReasonKey] = reason.rawValue }
        if type == .ended { info[AVAudioSessionInterruptionOptionKey] = resume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0 }
        post(AVAudioSession.interruptionNotification, info)
    }

    /// A lock or the home button as the device delivers it: resign active, background, and an audio interruption that began because the app
    /// was suspended (`variant`), which may never end. Then the return.
    private func leaveApp(_ variant: String) async throws {
        post(UIApplication.willResignActiveNotification)
        let beganFirst = variant == "plainBeforeBackground" || variant == "genuineBeforeBackground"
        if !beganFirst { post(UIApplication.didEnterBackgroundNotification) }
        switch variant {
        case "suspended", "endedNoResume": interruption(.began, reason: .appWasSuspended)
        case "genuineBeforeBackground": interruption(.began, reason: .default)
        default: interruption(.began)
        }
        // The unmarked event gets a head start. For .default, Home follows in the same turn.
        if variant == "plainBeforeBackground" { try await Task.sleep(nanoseconds: 50_000_000) }
        if beganFirst { post(UIApplication.didEnterBackgroundNotification) }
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
        #expect(await rig.wait(1) { player.avPlayer.isMuted && log.changes.last == true }, "muted beside the other app's audio")
        let during = player.positionMs
        #expect(await rig.wait(1) { player.positionMs > during + 200 }, "the playhead advances beside the other app's audio")
        session.operations.isOtherAudioPlaying = { false }
        await rig.pause(0.4)
        #expect(player.avPlayer.isMuted && log.changes.last == true)
    }

    // Removing onMutedByOther's session mute in ReelsPlayerModel leaves the icon and observer unmuted.
    @Test("an audio interruption mutes the playing reel and its icon stays muted after the interruption ends")
    func interruptionKeepsPlayingMuted() async throws {
        let (rig, log, player) = try await unmutedRig()
        defer { rig.tearDown() }
        func shows(_ label: String) -> Bool {
            rig.accessibleElements().contains { $0.accessibilityLabel == label }
        }
        try #require(await rig.wait { shows("Mute reels") })
        let before = log.changes.count

        interruption(.began)
        #expect(player.avPlayer.isMuted, "the engine mutes synchronously")
        #expect(await rig.wait(1) { player.avPlayer.isMuted && shows("Unmute reels") })
        #expect(Array(log.changes.dropFirst(before)) == [true], "the engine's mute reached the session")
        #expect(player.isPlaying)
        let during = player.positionMs
        #expect(await rig.wait(1) { player.positionMs > during + 200 }, "the playhead advances during the interruption")

        interruption(.ended, resume: true)
        let ended = player.positionMs
        #expect(await rig.wait(1) { player.positionMs > ended + 200 }, "the playhead advances after the interruption")
        #expect(player.isPlaying)
        #expect(player.avPlayer.isMuted && shows("Unmute reels"))
        #expect(Array(log.changes.dropFirst(before)) == [true], "ending the interruption did not change the session's mute")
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

        let player = try #require(rig.player(0))
        interruption(.began)
        #expect(player.avPlayer.isMuted, "the engine mutes synchronously")
        let during = player.positionMs
        try await rig.wait("the muted slot keeps playing") {
            player.positionMs > during + 200 && rig.harness.element(text: "Unmute reels") != nil
        }
        interruption(.ended, resume: true)
        try await rig.harness.settle(0.4)
        #expect(player.isPlaying && player.avPlayer.isMuted)
        try await rig.harness.tap(text: "Unmute reels")
        try await rig.wait("the tap restores sound") { !player.avPlayer.isMuted }
    }

    // A lock or Home can suspend the audio session without delivering an end. The lifecycle return
    // still resumes the reel from the same place with the person's sound choice.
    @Test("returning from the background preserves the reel's sound choice and a confirmed mute",
          arguments: ["suspended", "plain", "plainBeforeBackground", "endedNoResume", "genuineBeforeBackground", "suspensionAfterReturn"])
    func backgroundTripResumes(variant: String) async throws {
        let (rig, log, player) = try await unmutedRig()
        defer { rig.tearDown() }

        try await leaveApp(variant)
        try #require(await rig.wait(1) { !player.isPlaying }, "paused in the background")
        let held = player.positionMs
        await rig.pause(0.4)
        returnToApp(variant)

        #expect(await rig.wait(3) { player.isPlaying }, "plays on after coming back")
        #expect(player.positionMs >= held - 100 && player.positionMs < held + 2_500, "from the same place: \(held) then \(player.positionMs)")
        let genuine = variant == "genuineBeforeBackground"
        #expect(player.avPlayer.isMuted == genuine)
        #expect(log.changes.contains(true) == genuine, "the saved mute matches the interruption cause")
        if variant == "suspensionAfterReturn" {
            interruption(.began, reason: .appWasSuspended)
            #expect(player.avPlayer.isMuted, "the engine also mutes synchronously for a delayed suspension")
            try #require(await rig.wait { player.isPlaying && !player.avPlayer.isMuted }, "the already-foreground reel recovers its sound")
            #expect(!log.changes.contains(true))
            interruption(.began)
            try #require(await rig.wait { log.changes.last == true }, "the old suspension cannot suppress a later interruption")
            #expect(player.avPlayer.isMuted)
        }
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

        try await leaveApp("suspended")
        await rig.pause(0.3)
        returnToApp("suspended")
        await rig.pause(0.8)
        #expect(!player.isPlaying)
    }

    // Fails if the in-slot reel stays frozen after a lock whose interruption never ended.
    @Test("an in-slot reel resumes after Home and preserves a confirmed mute",
          arguments: ["suspended", "plain", "plainBeforeBackground", "genuineBeforeBackground"])
    func inSlotBackgroundTrip(variant: String) async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", count: 3, host: .swiftUIScroll, metered: nil, startMuted: true, overlay: nil, chrome: nil)
        defer { rig.tearDown(); SlotExposureView.applicationState = { UIApplication.shared.applicationState } }
        _ = try rig.deliver()
        try await rig.wait("reel 0 plays") { (rig.player(0)?.positionMs ?? 0) > 1_000 }
        try await rig.harness.tap(text: "Unmute reels")
        try await rig.wait("it has its sound") { rig.player(0)?.avPlayer.isMuted == false }

        SlotExposureView.applicationState = { .background }
        try await leaveApp(variant)
        try await rig.wait("the background gives the slot's players back") { rig.player(0) == nil }
        SlotExposureView.applicationState = { .active }
        returnToApp(variant)
        try await rig.wait("the reel plays again") { rig.player(0)?.isPlaying == true }
        let genuine = variant == "genuineBeforeBackground"
        try await rig.wait("with the saved sound choice") { rig.player(0)?.avPlayer.isMuted == genuine }
        #expect(rig.harness.element(text: genuine ? "Unmute reels" : "Mute reels") != nil)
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
