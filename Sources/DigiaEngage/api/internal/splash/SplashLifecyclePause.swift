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

    init(player: SplashLifecyclePlayable, center: NotificationCenter = .default) {
        self.player = player
        self.center = center
        tokens.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resignActive() }
        })
        tokens.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becomeActive() }
        })
    }

    private let center: NotificationCenter

    func resignActive() {
        guard !finished, let player, player.isPlaying else { return }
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
