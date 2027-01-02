import AVFoundation
internal import DigiaVideoEngine
import SwiftUI
import UIKit

private struct SplashPlaybackKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True inside the splash. A canvas video then plays muted from its file, once (or looping, when
    /// the video's `loop` is on), with no controls and no black behind it: the canvas background shows until the first frame draws, and the
    /// last frame stays when the clip ends first.
    var digiaSplashPlayback: Bool {
        get { self[SplashPlaybackKey.self] }
        set { self[SplashPlaybackKey.self] = newValue }
    }
}

/// A transparent player surface on the engine's `SplashVideoPlayer`. The layer is clear until the
/// first frame, so the poster drawn under it shows until then and nothing black does.
struct SplashVideoSurface: UIViewRepresentable {
    let url: URL
    let gravity: AVLayerVideoGravity
    var loop = false
    let onFailure: @MainActor @Sendable (VideoFailure) -> Void

    @MainActor
    final class Coordinator {
        var player: SplashVideoPlayer?
        var lifecycle: SplashLifecyclePause?
        var lifecycleRelay: SplashLifecycleRelay?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SplashPlayerView {
        let view = SplashPlayerView()
        view.backgroundColor = .clear
        let player = SplashVideoPlayer()
        let layer = player.makeLayer()
        layer.videoGravity = gravity
        view.layer.addSublayer(layer)
        view.videoLayer = layer
        let failure = onFailure
        player.onFailed = { failure($0) }
        context.coordinator.player = player
        // AV-12b: pause on willResignActive, resume on didBecomeActive unless ended/failed/closed.
        let lifecycle = SplashLifecyclePause(player: player.videoPlayer)
        let relay = SplashLifecycleRelay(pause: lifecycle)
        player.videoPlayer.add(observer: relay)
        context.coordinator.lifecycle = lifecycle
        context.coordinator.lifecycleRelay = relay
        player.play(url: url, loop: loop)
        // It means to play from here, though it plays only once the item is ready (R-31).
        lifecycle.notePlayRequested()
        return view
    }

    func updateUIView(_ view: SplashPlayerView, context: Context) {
        view.videoLayer?.videoGravity = gravity
    }

    static func dismantleUIView(_ view: SplashPlayerView, coordinator: Coordinator) {
        coordinator.lifecycle?.stop()
        coordinator.lifecycle = nil
        if let relay = coordinator.lifecycleRelay { coordinator.player?.videoPlayer.remove(observer: relay) }
        coordinator.lifecycleRelay = nil
        coordinator.player?.release()
        coordinator.player = nil
        view.videoLayer?.removeFromSuperlayer()
        view.videoLayer = nil
    }
}

final class SplashPlayerView: UIView {
    var videoLayer: AVPlayerLayer?

    override func layoutSubviews() {
        super.layoutSubviews()
        // No implicit animation: the video must not slide in when the view is sized.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer?.frame = bounds
        CATransaction.commit()
    }
}

/// The audio session for a splash with video. The player is muted already; this keeps the app from
/// taking audio focus, so the user's music is not interrupted or ducked.
@MainActor
final class SplashAudioSession {
    private var previous: (category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)?

    func activateAmbient() {
        let session = AVAudioSession.sharedInstance()
        if previous == nil { previous = (session.category, session.mode, session.categoryOptions) }
        // Ambient mixes with other audio. No `setActive`: nothing here needs the session active to play silently.
        try? session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
    }

    /// Puts back the category from before the splash, unless the host changed it during the splash:
    /// then the host's choice stands.
    func restore() {
        guard let previous else { return }
        self.previous = nil
        let session = AVAudioSession.sharedInstance()
        guard session.category == .ambient else { return }
        try? session.setCategory(previous.category, mode: previous.mode, options: previous.options)
    }
}
