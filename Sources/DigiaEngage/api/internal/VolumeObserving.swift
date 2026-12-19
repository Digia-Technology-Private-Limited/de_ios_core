import AVFoundation
import Foundation
import SwiftUI

/// What the player hears of the hardware volume keys (D24 7): a change of the system output volume, as the old and the new
/// value. A seam, so a test posts a change instead of pressing a key. The returned object is the observation: it ends when it is
/// released.
@MainActor
protocol VolumeObserving: Sendable {
    func observe(_ onChange: @escaping @MainActor (_ old: Float, _ new: Float) -> Void) -> AnyObject
}

/// `AVAudioSession.outputVolume`, observed with KVO. We only observe: the keys, the volume and the session's category are
/// never touched, and the system HUD behaves as always.
///
/// **Limits.** The session reports CHANGES only: volume UP at maximum volume raises no event, so it cannot unmute. The first
/// event after an activation can be a spurious value, so `.initial` is not asked for and an event with no previous value or no
/// change is dropped. The ringer switch is a separate matter (it does not change `outputVolume`). KVO of `outputVolume` reports
/// only while the session is active; Digia's own session is `.ambient` (it mixes) while its videos are muted and is activated
/// only when a video is audible, so a muted reel would hear nothing. We activate an `.ambient` session (it mixes: other apps'
/// audio is not interrupted) and touch no other category: a host that chose its own category (`.playback`, ...) owns when its
/// session is active, and activating it could cut other audio.
@MainActor
struct SystemVolumeObserver: VolumeObserving {
    func observe(_ onChange: @escaping @MainActor (Float, Float) -> Void) -> AnyObject {
        let session = AVAudioSession.sharedInstance()
        if session.category == .ambient { try? session.setActive(true) }
        return SystemVolumeObservation(session: session, onChange: onChange)
    }
}

@MainActor
private final class SystemVolumeObservation {
    private var observation: NSKeyValueObservation?

    init(session: AVAudioSession, onChange: @escaping @MainActor (Float, Float) -> Void) {
        observation = session.observe(\.outputVolume, options: [.old, .new]) { _, change in
            guard let old = change.oldValue, let new = change.newValue, old != new else { return }
            // KVO delivers on the thread that set the value, which is not always the main one.
            Task { @MainActor in onChange(old, new) }
        }
    }

    deinit { observation?.invalidate() }
}

private struct VolumeObserverKey: EnvironmentKey {
    static let defaultValue: any VolumeObserving = SystemVolumeObserver()
}

extension EnvironmentValues {
    /// The hardware volume keys the reels player hears (the system's; a test's own).
    var volumeObserver: any VolumeObserving {
        get { self[VolumeObserverKey.self] }
        set { self[VolumeObserverKey.self] = newValue }
    }
}
