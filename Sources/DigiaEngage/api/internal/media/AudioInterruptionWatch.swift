import AVFoundation
import Foundation

/// Hears `AVAudioSession.interruptionNotification`: a phone call, Siri, an alarm or another app taking the audio session (D24 decision c).
/// The surfaces that pause on it (the reels player, full screen and in the slot, and the story viewer) own one; the session's sound
/// choice is not touched here. Another app's audio that merely plays beside ours (the secondary audio hint) is no interruption.
///
/// ``isInterrupted`` is set at the moment the notification is posted, on the posting thread, before any observer that hops to the main
/// queue (the engine's own, which mutes a playing video: `VideoShowing.interruptionBegan`) has run: the surface reads it to tell that
/// mute from another app's audio and leaves the person's sound choice alone. `onChange` runs on the main actor: `true` when an
/// interruption began, `false` when it ended (an end with no begin is ignored).
final class AudioInterruptionWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var interrupted = false
    private var observer: NSObjectProtocol?
    private let center: NotificationCenter

    /// An interruption is in progress.
    var isInterrupted: Bool { lock.withLock { interrupted } }

    init(center: NotificationCenter = .default, onChange: @escaping @MainActor (Bool) -> Void) {
        self.center = center
        observer = center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            guard let self, let began = Self.began(note) else { return }
            let changed = lock.withLock { () -> Bool in
                guard interrupted != began else { return false }
                interrupted = began
                return true
            }
            guard changed else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { onChange(began) }
            } else {
                DispatchQueue.main.async { onChange(began) }
            }
        }
    }

    deinit {
        if let observer { center.removeObserver(observer) }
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
}
