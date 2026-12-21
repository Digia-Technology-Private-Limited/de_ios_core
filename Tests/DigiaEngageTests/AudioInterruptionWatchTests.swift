import AVFoundation
import Foundation
import Testing
import UIKit

@testable import DigiaEngage

/// What counts as an audio interruption the reels and stories pause for (D24 decision c, D24-ios-bg): a call, not the lock. Each case posts
/// the notifications on a private center, as the device delivers them.
@MainActor
@Suite("Audio interruption watch", .tags(.unit))
struct AudioInterruptionWatchTests {
    private final class Log: @unchecked Sendable {
        var changes: [Bool] = []
        var suspensionEnds = 0
    }

    private func make() -> (NotificationCenter, AudioInterruptionWatch, Log) {
        let center = NotificationCenter()
        let log = Log()
        let watch = AudioInterruptionWatch(center: center, onChange: { log.changes.append($0) }, onSuspensionEnd: { log.suspensionEnds += 1 })
        return (center, watch, log)
    }

    private func began(_ center: NotificationCenter, suspended: Bool = false) {
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        if suspended { info[AVAudioSessionInterruptionReasonKey] = AVAudioSession.InterruptionReason.appWasSuspended.rawValue }
        center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: info)
    }

    private func ended(_ center: NotificationCenter) {
        center.post(
            name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
    }

    // Fails if an interruption that began because the app was suspended (what a lock delivers) holds the reels: it never ends.
    @Test("an interruption that began because the app was suspended is no call")
    func suspensionIsNoCall() {
        let (center, watch, log) = make()
        began(center, suspended: true)
        #expect(!watch.isInterrupted)
        #expect(log.changes.isEmpty)
    }

    // Fails if the engine's mute for a lock or the background is not told apart from another app's audio (`engineMuteIsTheSystems`:
    // the session would be muted by it), or the return stops saying the sound may need putting back (`onSuspensionEnd`); and if the
    // flag outlives the return (another app's audio at the resume must still mute).
    @Test("a lock marks the engine's mute as the system's until the app is back, and the return says so once")
    func suspensionMarksTheEngineMute() {
        let (center, watch, log) = make()
        #expect(!watch.engineMuteIsTheSystems)
        began(center, suspended: true)
        #expect(watch.engineMuteIsTheSystems)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(!watch.engineMuteIsTheSystems)
        #expect(log.suspensionEnds == 1)
        #expect(log.changes.isEmpty, "no call came of it")
    }

    // Fails if an interruption that begins while the app is in the background holds the reels (the system's own pause of a suspended app).
    @Test("an interruption that begins in the background is no call, and the return changes nothing")
    func backgroundBeganIsNoCall() {
        let (center, watch, log) = make()
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        began(center)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(!watch.isInterrupted)
        #expect(log.changes.isEmpty)
    }

    // Fails if a call that began in the foreground and was still open when the app went to the background and came back stays open (the
    // system delivers no end for it): `willEnterForeground` ends it, and `didBecomeActive` after it changes nothing.
    @Test("a call left open ends when the app comes back from the background")
    func returnEndsALeftOverCall() {
        let (center, watch, log) = make()
        began(center)
        #expect(watch.isInterrupted)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(!watch.isInterrupted)
        #expect(log.changes == [true, false])
    }

    // Fails if a call that began and ended in the foreground stops reporting both, or a shade pull (resign and become active, no
    // background) ends it.
    @Test("a call in the foreground begins and ends, and a shade pull does not end it")
    func foregroundCall() {
        let (center, watch, log) = make()
        began(center)
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(watch.isInterrupted, "a shade pull is not the end of the call")
        ended(center)
        #expect(!watch.isInterrupted)
        #expect(log.changes == [true, false])
    }
}
