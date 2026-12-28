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

/// `AVAudioSession.outputVolume`, observed with KVO. The keys, the volume and the session's category are never touched, and the system
/// HUD behaves as always. The one thing done to the session is to ACTIVATE it, and only while its category is `.ambient` (see below).
///
/// **Limits.** The session reports CHANGES only: volume UP at maximum volume raises no event, so it cannot unmute. The first
/// event after an activation can be a spurious value, so `.initial` is not asked for and an event with no previous value or no
/// change is dropped. The ringer switch is a separate matter (it does not change `outputVolume`). KVO of `outputVolume` reports
/// only while the session is active; Digia's own session is `.ambient` (it mixes) while its videos are muted and is activated
/// only when a video is audible, so a muted reel would hear nothing. The engine sets `.ambient` at its first borrow, which can
/// come after the watch starts (the first showing after a launch): ``AmbientSessionActivation`` therefore activates when the
/// session IS `.ambient` now, and again whenever the session reports a route or category change while it is. An `.ambient` session
/// mixes, so other apps' audio is not interrupted. No other category is activated, and none is ever set here: a host that chose its
/// own category (`.playback`, ...) owns when its session is active, and activating it could cut other audio. The session is not
/// deactivated by the watch.
@MainActor
struct SystemVolumeObserver: VolumeObserving {
    func observe(_ onChange: @escaping @MainActor (Float, Float) -> Void) -> AnyObject {
        let session = AVAudioSession.sharedInstance()
        let activation = AmbientSessionActivation(
            category: { session.category }, activate: { try? session.setActive(true) })
        return SystemVolumeObservation(session: session, activation: activation, onChange: onChange)
    }
}

/// Activates the audio session once it is `.ambient` (D24-r1-11): now if it already is, and on each route or category change
/// notification after that, as the engine's first borrow sets the category after the watch began. Injectable, so a test flips the
/// category and posts the notification. Activating an active session is a no-op, so it needs no latch.
@MainActor
final class AmbientSessionActivation {
    private let category: () -> AVAudioSession.Category
    private let activate: () -> Void
    private let center: NotificationCenter
    nonisolated(unsafe) private var token: NSObjectProtocol?

    init(
        center: NotificationCenter = .default, category: @escaping () -> AVAudioSession.Category,
        activate: @escaping () -> Void
    ) {
        self.center = center
        self.category = category
        self.activate = activate
        attempt()
        token = center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.attempt() }  // trap-safe: observer on queue .main
        }
    }

    private func attempt() {
        if category() == .ambient { activate() }
    }

    deinit { if let token { center.removeObserver(token) } }
}

@MainActor
private final class SystemVolumeObservation {
    private var observation: NSKeyValueObservation?
    private let activation: AmbientSessionActivation

    init(session: AVAudioSession, activation: AmbientSessionActivation, onChange: @escaping @MainActor (Float, Float) -> Void) {
        self.activation = activation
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
