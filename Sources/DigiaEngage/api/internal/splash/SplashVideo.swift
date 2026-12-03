import AVFoundation
import SwiftUI
import UIKit

private struct SplashPlaybackKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True inside the splash. A canvas video then plays muted from its file, once, with no controls
    /// and no black behind it: the canvas background shows until the first frame draws, and the
    /// last frame stays when the clip ends first.
    var digiaSplashPlayback: Bool {
        get { self[SplashPlaybackKey.self] }
        set { self[SplashPlaybackKey.self] = newValue }
    }
}

/// A transparent player surface. `AVPlayerViewController` paints black until its first frame, which
/// is exactly what a splash must not show.
struct SplashVideoSurface: UIViewRepresentable {
    let url: URL
    let gravity: AVLayerVideoGravity
    let onFailure: @MainActor @Sendable () -> Void

    final class Coordinator {
        var player: AVPlayer?
        var status: NSKeyValueObservation?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SplashPlayerView {
        let view = SplashPlayerView()
        view.backgroundColor = .clear
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.volume = 0
        // The default at the end of a clip is to pause, which holds the last frame. Never loop.
        player.actionAtItemEnd = .pause
        view.playerLayer.player = player
        view.playerLayer.videoGravity = gravity
        context.coordinator.player = player
        let failure = onFailure
        context.coordinator.status = item.observe(\.status) { item, _ in
            if item.status == .failed { Task { @MainActor in failure() } }
        }
        player.play()
        return view
    }

    func updateUIView(_ view: SplashPlayerView, context: Context) {
        view.playerLayer.videoGravity = gravity
    }

    static func dismantleUIView(_ view: SplashPlayerView, coordinator: Coordinator) {
        coordinator.player?.pause()
        coordinator.status?.invalidate()
        view.playerLayer.player = nil
    }
}

final class SplashPlayerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    // Safe: `layerClass` is `AVPlayerLayer`.
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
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

    func restore() {
        guard let previous else { return }
        self.previous = nil
        try? AVAudioSession.sharedInstance().setCategory(previous.category, mode: previous.mode, options: previous.options)
    }
}
