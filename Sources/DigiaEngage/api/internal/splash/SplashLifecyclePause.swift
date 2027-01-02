import Foundation
internal import DigiaVideoEngine
import UIKit

/// What `SplashLifecyclePause` drives: the splash's player.
@MainActor
protocol SplashLifecyclePlayable: AnyObject {
    var isPlaying: Bool { get }
    func play()
    func pause()
}

extension DigiaVideoPlayer: SplashLifecyclePlayable {}

/// Pauses the launch splash video when the app resigns active and resumes it when the app is
/// active again, only if this pause stopped it and the clip has not ended, failed or closed since.
@MainActor
final class SplashLifecyclePause {
    private weak var player: SplashLifecyclePlayable?
    nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []
    private(set) var pausedByResign = false
    private var finished = false
    /// The splash asked its player to play (`notePlayRequested`). The player plays only once its
    /// item is ready, so until then it reads as not playing although it means to: a resign that
    /// arrives first must still hold it, or it starts playing while the app is inactive (R-31).
    private var playRequested = false

    init(player: SplashLifecyclePlayable, center: NotificationCenter = .default) {
        self.player = player
        self.center = center
        tokens.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resignActive() }  // trap-safe: observer on queue .main
        })
        tokens.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becomeActive() }  // trap-safe: observer on queue .main
        })
    }

    private let center: NotificationCenter

    /// The splash started its clip: from now on it means to play until it ends, fails or closes,
    /// whether or not its item is ready yet.
    func notePlayRequested() {
        playRequested = true
    }

    func resignActive() {
        guard !finished, !pausedByResign, let player, player.isPlaying || playRequested else { return }
        // Also before the item is ready: the pause drops the player's wish to play, so it does not
        // start when the item becomes ready while the app is inactive (R-31).
        player.pause()
        pausedByResign = true
    }

    func becomeActive() {
        guard pausedByResign else { return }
        pausedByResign = false
        guard !finished, let player else { return }
        player.play()
    }

    /// The clip ended, failed or the splash closed: never resume after this.
    func markFinished() {
        finished = true
        pausedByResign = false
    }

    func stop() {
        markFinished()
        tokens.forEach(center.removeObserver)
        tokens = []
    }

    deinit {
        let center = center
        tokens.forEach(center.removeObserver)
    }
}

/// Tells a `SplashLifecyclePause` when the clip ends or fails.
@MainActor
final class SplashLifecycleRelay: DigiaVideoPlayerObserver {
    weak var pause: SplashLifecyclePause?

    init(pause: SplashLifecyclePause) { self.pause = pause }

    func videoPlayerDidEnd(_ player: DigiaVideoPlayer) { pause?.markFinished() }
    func videoPlayer(_ player: DigiaVideoPlayer, didFail failure: VideoFailure, error: Error?) { pause?.markFinished() }
}
