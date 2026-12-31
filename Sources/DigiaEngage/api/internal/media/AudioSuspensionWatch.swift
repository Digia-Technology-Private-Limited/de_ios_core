import AVFoundation
import Foundation
import UIKit

/// Preserves the surface's sound choice when iOS suspends its audio session for lock or Home.
@MainActor
final class AudioSuspensionWatch {
    private static let muteClassificationDelayNs: UInt64 = 300_000_000

    private enum Cause {
        case interruption, suspension, ambiguous
    }

    private struct Mute {
        let foregroundRevision: Int?
        let pageIsCurrent: @MainActor () -> Bool
        let apply: @MainActor () -> Void
    }

    private let center: NotificationCenter
    private let onEnd: @MainActor () -> Void
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private var backgrounded = UIApplication.shared.applicationState == .background
    private var backgroundRevision = 0

    private var unmatchedCause: Cause?
    private var unmatchedMute: Mute?
    private var restoreSound = false
    private var resolutionScheduled = false
    private var muteTask: Task<Void, Never>?

    init(center: NotificationCenter, onEnd: @escaping @MainActor () -> Void) {
        self.center = center
        self.onEnd = onEnd
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
            else { return }
            let cause = Self.cause(of: note)
            MainActor.assumeIsolated { self?.interruptionBegan(cause) }  // trap-safe: observer on queue .main
        })
        observe(UIApplication.didEnterBackgroundNotification) { watch in
            watch.backgrounded = true
            watch.backgroundRevision &+= 1
        }
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            observe(name) { watch in
                guard watch.backgrounded else { return }
                watch.backgrounded = false
                watch.restoreSound = false
                watch.onEnd()
            }
        }
    }

    deinit {
        muteTask?.cancel()
        observers.forEach { center.removeObserver($0) }
    }

    /// The engine has already muted the player. Its callback and our observer can arrive in
    /// either order during the same interruption post on main. Pair them before the next main
    /// queue turn, which clears any cause that did not get a callback.
    func externalMute(pageIsCurrent: @escaping @MainActor () -> Bool, apply: @escaping @MainActor () -> Void) {
        let mute = Mute(
            foregroundRevision: backgrounded ? nil : backgroundRevision, pageIsCurrent: pageIsCurrent, apply: apply)
        if let cause = unmatchedCause {
            unmatchedCause = nil
            classify(mute, cause: cause)
        } else {
            unmatchedMute = mute
        }
        scheduleResolution()
    }

    func cancelPendingMute() {
        unmatchedMute = nil
        unmatchedCause = nil
        muteTask?.cancel()
        muteTask = nil
    }

    private func interruptionBegan(_ cause: Cause) {
        if let mute = unmatchedMute {
            unmatchedMute = nil
            classify(mute, cause: cause)
        } else {
            unmatchedCause = cause
        }
        scheduleResolution()
    }

    private func classify(_ mute: Mute, cause: Cause) {
        switch cause {
        case .interruption:
            mute.apply()
        case .suspension:
            // iOS can deliver the prior suspension after the app has already returned.
            if !backgrounded { restoreSound = true }
        case .ambiguous:
            deferPageMute(mute)
        }
    }

    private func scheduleResolution() {
        guard !resolutionScheduled else { return }
        resolutionScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            resolutionScheduled = false
            unmatchedCause = nil
            if let mute = unmatchedMute {
                unmatchedMute = nil
                deferPageMute(mute)
            }
            if restoreSound {
                restoreSound = false
                if !backgrounded { onEnd() }
            }
        }
    }

    /// Only an ambiguous mute needs the lifecycle grace period and the original page.
    private func deferPageMute(_ mute: Mute) {
        muteTask?.cancel()
        muteTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.muteClassificationDelayNs)
            guard let self, !Task.isCancelled else { return }
            muteTask = nil
            guard mute.foregroundRevision == backgroundRevision, mute.pageIsCurrent() else { return }
            mute.apply()
        }
    }

    private func observe(_ name: Notification.Name, _ handle: @escaping @MainActor @Sendable (AudioSuspensionWatch) -> Void) {
        observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {  // trap-safe: observer on queue .main
                if let self { handle(self) }
            }
        })
    }

    private nonisolated static func cause(of note: Notification) -> Cause {
        let reason = (note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt)
            .flatMap(AVAudioSession.InterruptionReason.init(rawValue:))
        if reason == .appWasSuspended || (note.userInfo?[AVAudioSessionInterruptionWasSuspendedKey] as? Bool) == true {
            return .suspension
        }
        if reason == .default || reason == .builtInMicMuted { return .interruption }
        if #available(iOS 17, *), reason == .routeDisconnected { return .interruption }
        return .ambiguous
    }
}
