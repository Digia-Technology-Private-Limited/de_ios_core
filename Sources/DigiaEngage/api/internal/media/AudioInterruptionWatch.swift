import AVFoundation
import CallKit
import Foundation
import UIKit

@MainActor
protocol CallActivity: AnyObject {
    var hasLiveCall: Bool { get }
    func observe(_ changed: @escaping @MainActor () -> Void)
}

@MainActor
private final class SystemCallActivity: NSObject, CallActivity, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    private var changed: (@MainActor () -> Void)?

    // Ringing, dialing, connected and held calls all count until CallKit reports their end.
    var hasLiveCall: Bool { observer.calls.contains { !$0.hasEnded } }

    func observe(_ changed: @escaping @MainActor () -> Void) {
        self.changed = changed
        observer.setDelegate(self, queue: .main)
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        MainActor.assumeIsolated { changed?() }
    }
}

/// CallKit owns the playback hold. Audio-session notifications also cover Siri, alarms and
/// suspension, so they only prompt a fresh call-state read and help classify the engine's mute.
@MainActor
final class AudioInterruptionWatch {
    // CallKit and AVAudioSession can report the same event separately. Leave the engine muted
    // during this window before treating its mute as a change to the surface's sound choice.
    private static let muteClassificationDelayNs: UInt64 = 300_000_000

    private final class AudioEvents: @unchecked Sendable {
        private let lock = NSLock()
        private var suspended = false
        private var lastBegin: UInt64?

        func began(suspension: Bool) {
            lock.withLock {
                suspended = suspended || suspension
                lastBegin = DispatchTime.now().uptimeNanoseconds
            }
        }

        func markSuspended() { lock.withLock { suspended = true } }

        func takeSuspension() -> Bool {
            lock.withLock {
                defer { suspended = false }
                return suspended
            }
        }

        var isSuspended: Bool { lock.withLock { suspended } }
        var beganAt: UInt64? { lock.withLock { lastBegin } }
    }

    private let audio = AudioEvents()
    private let calls: any CallActivity
    private let onChange: @MainActor (Bool) -> Void
    private let center: NotificationCenter
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private(set) var isInterrupted = false
    private var callRevision = 0
    private var muteTask: Task<Void, Never>?

    // Hosted tests open surfaces through SwiftUI, which can construct them on a separate task.
    static var callActivityForTesting: (any CallActivity)?

    init(
        center: NotificationCenter = .default,
        calls: (any CallActivity)? = nil,
        onChange: @escaping @MainActor (Bool) -> Void,
        onSuspensionEnd: @escaping @MainActor () -> Void = {}
    ) {
        self.center = center
        self.calls = calls ?? Self.callActivityForTesting ?? SystemCallActivity()
        self.onChange = onChange
        self.calls.observe { [weak self] in self?.refreshCallState() }
        isInterrupted = self.calls.hasLiveCall

        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) {
            [weak self, audio] note in
            if (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue {
                audio.began(suspension: Self.isSuspension(note))
            }
            Self.onMain { [weak self] in self?.refreshCallState() }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) {
            [audio] _ in audio.markSuspended()
        })
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Self.onMain { [weak self] in
                    guard let self else { return }
                    refreshCallState()
                    if audio.takeSuspension(), !isInterrupted { onSuspensionEnd() }
                }
            })
        }
    }

    deinit {
        muteTask?.cancel()
        observers.forEach { center.removeObserver($0) }
    }

    private func refreshCallState() {
        let active = calls.hasLiveCall
        guard active != isInterrupted else { return }
        isInterrupted = active
        callRevision &+= 1
        onChange(active)
    }

    /// Read CallKit's current snapshot even when its delegate callback is still queued.
    var engineMuteIsTheSystems: Bool { audio.isSuspended || isInterrupted || calls.hasLiveCall }

    func whenExternalMuteConfirmed(_ apply: @escaping @MainActor () -> Void) {
        guard !engineMuteIsTheSystems else { return }
        let revision = callRevision
        muteTask?.cancel()
        muteTask = Task { @MainActor [weak self] in
            // This turn also lets the audio observer record .began if the engine received it first.
            if let beganAt = self?.audio.beganAt {
                let deadline = beganAt + Self.muteClassificationDelayNs
                let now = DispatchTime.now().uptimeNanoseconds
                if deadline > now { try? await Task.sleep(nanoseconds: deadline - now) }
            }
            guard let self, !Task.isCancelled, revision == callRevision, !engineMuteIsTheSystems else { return }
            apply()
        }
    }

    func cancelPendingMute() { muteTask?.cancel() }

    private nonisolated static func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { work() }
        } else {
            DispatchQueue.main.async { work() }
        }
    }

    private nonisolated static func isSuspension(_ note: Notification) -> Bool {
        if let raw = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt,
           AVAudioSession.InterruptionReason(rawValue: raw) == .appWasSuspended { return true }
        return (note.userInfo?[AVAudioSessionInterruptionWasSuspendedKey] as? Bool) == true
    }
}
