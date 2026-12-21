import AVFoundation
import Foundation
import Testing
import UIKit

@testable import DigiaEngage

@MainActor
@Suite("Audio interruption watch", .tags(.unit))
struct AudioInterruptionWatchTests {
    private final class Calls: CallActivity {
        var hasLiveCall = false
        var changed: (@MainActor () -> Void)?
        func observe(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
    }

    private func post(_ type: AVAudioSession.InterruptionType, to center: NotificationCenter, suspended: Bool = false) {
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if suspended { info[AVAudioSessionInterruptionReasonKey] = AVAudioSession.InterruptionReason.appWasSuspended.rawValue }
        center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: info)
    }

    @Test("an unmatched non-call begin reports a mute without holding playback")
    func mediaInterruptionDoesNotHold() async {
        let center = NotificationCenter()
        var changes: [Bool] = []
        let watch = AudioInterruptionWatch(center: center, calls: Calls(), onChange: { changes.append($0) })
        var muted = false
        // Also exercise the engine callback running before the audio observer.
        watch.whenExternalMuteConfirmed { muted = true }
        post(.began, to: center)
        for _ in 0..<100 where !muted { try? await Task.sleep(nanoseconds: 20_000_000) }
        #expect(muted)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(!watch.isInterrupted)
        #expect(changes.isEmpty)
    }

    @Test("a call keeps its hold through background return and a separate audio end")
    func returnDuringCall() {
        let center = NotificationCenter()
        let calls = Calls()
        var changes: [Bool] = []
        let watch = AudioInterruptionWatch(center: center, calls: calls, onChange: { changes.append($0) })
        calls.hasLiveCall = true
        #expect(watch.engineMuteIsTheSystems, "the snapshot sees the call before the delegate")
        calls.changed?()
        post(.began, to: center)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        post(.ended, to: center)
        #expect(watch.isInterrupted)
        #expect(changes == [true])

        calls.hasLiveCall = false
        calls.changed?()
        calls.changed?()
        #expect(!watch.isInterrupted)
        #expect(changes == [true, false])
    }

    @Test("a surface opens held during an existing call and resyncs after a missed call-end callback")
    func existingCall() {
        let center = NotificationCenter()
        let calls = Calls()
        calls.hasLiveCall = true
        var changes: [Bool] = []
        let watch = AudioInterruptionWatch(center: center, calls: calls, onChange: { changes.append($0) })
        #expect(watch.isInterrupted)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        calls.hasLiveCall = false
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(!watch.isInterrupted)
        #expect(changes == [false])
    }

    @Test("an audio begin followed by CallKit preserves the mute choice even for a short call")
    func audioArrivesFirst() async throws {
        let center = NotificationCenter()
        let calls = Calls()
        var changes: [Bool] = []
        var muted = false
        let watch = AudioInterruptionWatch(center: center, calls: calls, onChange: { changes.append($0) })
        post(.began, to: center)
        watch.whenExternalMuteConfirmed { muted = true }
        await Task.yield()
        calls.hasLiveCall = true
        calls.changed?()
        calls.hasLiveCall = false
        calls.changed?()
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(!muted)
        #expect(changes == [true, false])
    }

    @Test("a lock or plain background trip restores sound once without creating a call hold", arguments: [false, true])
    func suspensionRestoresSound(marked: Bool) {
        let center = NotificationCenter()
        var changes: [Bool] = []
        var suspensionEnds = 0
        let watch = AudioInterruptionWatch(center: center, calls: Calls(),
            onChange: { changes.append($0) }, onSuspensionEnd: { suspensionEnds += 1 })
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        post(.began, to: center, suspended: marked)
        #expect(watch.engineMuteIsTheSystems)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(!watch.engineMuteIsTheSystems)
        #expect(suspensionEnds == 1)
        #expect(changes.isEmpty)
    }
}
