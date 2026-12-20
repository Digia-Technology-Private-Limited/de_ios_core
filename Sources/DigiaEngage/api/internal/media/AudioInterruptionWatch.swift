import AVFoundation
import Foundation
import UIKit

/// Hears `AVAudioSession.interruptionNotification`: a phone call, Siri, an alarm or another app taking the audio session (D24 decision c).
/// The surfaces that pause on it (the reels player, full screen and in the slot, and the story viewer) own one; the session's sound
/// choice is not touched here. A lock or the home button is not a call: the interruption it delivers (reason `appWasSuspended`, or one that
/// begins while the app is in the background) is ignored, and any interruption left open ends when the app comes back from the background. Another app's audio that merely plays beside ours (the secondary audio hint) is no interruption.
///
/// ``isInterrupted`` is set at the moment the notification is posted, on the posting thread, before any observer that hops to the main
/// queue (the engine's own, which mutes a playing video: `VideoShowing.interruptionBegan`) has run: the surface reads it to tell that
/// mute from another app's audio and leaves the person's sound choice alone. `onChange` runs on the main actor: `true` when an
/// interruption began, `false` when it ended (an end with no begin is ignored).
final class AudioInterruptionWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var interrupted = false
    /// The app is in the background (`didEnterBackground` until `willEnterForeground`): an interruption that begins there is the lock or the
    /// home button suspending the app, not a call the person is in.
    private var inBackground = false
    /// The app went to the background since the interruption began (or while it lasted): its return ends it, whether or not the system
    /// delivers an end (a lock delivers none).
    private var sawBackground = false
    /// The app was suspended or sent to the background and has not come back: the engine mutes a playing video when the system interrupts
    /// the session for that, which is not the person's choice either.
    private var suspended = false
    private var observers: [NSObjectProtocol] = []
    private let center: NotificationCenter

    /// An interruption is in progress.
    var isInterrupted: Bool { lock.withLock { interrupted } }

    /// The engine's mute of a playing video right now is the system's doing (a call, a lock, the background), not another app's audio and not
    /// the person's choice.
    var engineMuteIsTheSystems: Bool { lock.withLock { interrupted || suspended } }

    init(
        center: NotificationCenter = .default, onChange: @escaping @MainActor (Bool) -> Void,
        onSuspensionEnd: @escaping @MainActor () -> Void = {}
    ) {
        self.center = center
        @Sendable func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
            if Thread.isMainThread {
                MainActor.assumeIsolated { work() }
            } else {
                DispatchQueue.main.async { work() }
            }
        }
        let publish: @Sendable (Bool) -> Void = { value in onMain { onChange(value) } }
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            guard let self, let began = Self.began(note) else { return }
            // The app being suspended is an interruption of the session too (reason `appWasSuspended`, which a lock delivers), but not a call.
            if began, Self.isSuspension(note) {
                lock.withLock { suspended = true }
                return
            }
            let changed = lock.withLock { () -> Bool in
                if began, inBackground { return false }
                guard interrupted != began else { return false }
                interrupted = began
                if !began { sawBackground = false }
                return true
            }
            if changed { publish(began) }
        })
        // A lock or the home button delivers an interruption that may never end: coming back from the background ends it.
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            lock.withLock {
                inBackground = true
                sawBackground = true
                suspended = true
            }
        })
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                let (ended, wasSuspended) = lock.withLock { () -> (Bool, Bool) in
                    inBackground = false
                    let wasSuspended = suspended
                    suspended = false
                    guard sawBackground else { return (false, wasSuspended) }
                    sawBackground = false
                    guard interrupted else { return (false, wasSuspended) }
                    interrupted = false
                    return (true, wasSuspended)
                }
                if ended { publish(false) }
                if wasSuspended, !ended { onMain { onSuspensionEnd() } }
            })
        }
    }

    deinit {
        observers.forEach { center.removeObserver($0) }
    }

    /// True for `.began`, false for `.ended`, nil for a notification that says neither.
    static func began(_ note: Notification) -> Bool? {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
        switch type {
        case .began: return true
        case .ended: return false
        @unknown default: return nil
        }
    }

    /// The interruption began because the app was suspended (a lock, the home button), not because another audio session took over.
    static func isSuspension(_ note: Notification) -> Bool {
        if let raw = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt,
           AVAudioSession.InterruptionReason(rawValue: raw) == .appWasSuspended { return true }
        return (note.userInfo?[AVAudioSessionInterruptionWasSuspendedKey] as? Bool) == true
    }
}
