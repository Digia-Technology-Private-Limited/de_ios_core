import AVFoundation
import Foundation
import UIKit

/// Preserves the surface's sound choice when iOS suspends its audio session for lock or Home.
@MainActor
final class AudioSuspensionWatch {
    private static let muteClassificationDelayNs: UInt64 = 300_000_000

    private final class Suspension: @unchecked Sendable {
        private let lock = NSLock()
        private var suspended = false

        var isSuspended: Bool { lock.withLock { suspended } }

        func begin() { lock.withLock { suspended = true } }

        func end() -> Bool {
            lock.withLock {
                defer { suspended = false }
                return suspended
            }
        }
    }

    private let suspension = Suspension()
    private let center: NotificationCenter
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    private var muteTask: Task<Void, Never>?

    init(center: NotificationCenter, onEnd: @escaping @MainActor () -> Void) {
        self.center = center
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) {
            [suspension] note in
            guard (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue,
                  Self.isSuspension(note) else { return }
            suspension.begin()
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) {
            [suspension] _ in suspension.begin()
        })
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Self.onMain { [weak self] in
                    guard let self, suspension.end() else { return }
                    cancelPendingMute()
                    onEnd()
                }
            })
        }
    }

    deinit {
        muteTask?.cancel()
        observers.forEach { center.removeObserver($0) }
    }

    /// The engine is already muted. Give the suspension observers time to classify the cause
    /// before applying that mute to the surface's saved choice.
    func whenExternalMuteConfirmed(_ apply: @escaping @MainActor () -> Void) {
        guard !suspension.isSuspended else { return }
        cancelPendingMute()
        muteTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.muteClassificationDelayNs)
            guard let self, !Task.isCancelled else { return }
            muteTask = nil
            guard !suspension.isSuspended else { return }
            apply()
        }
    }

    func cancelPendingMute() {
        muteTask?.cancel()
        muteTask = nil
    }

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
