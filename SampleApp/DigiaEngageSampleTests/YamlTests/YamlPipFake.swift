import AVFoundation
import ObjectiveC
import UIKit
@testable import DigiaEngage
import DigiaVideoEngine

/// The PiP parity fake: a black 12 s video frozen 4 s in, playing. Mirrors
/// the Flutter `_YamlFakeVideo` (black surface, 12 s, position 4 s, isPlaying)
/// and the Android pinned fake, so the PiP chrome progress matches every
/// stack. Test-only: no `Sources/` change. The fake reaches the SDK through
/// the engine's player pool (`pipPlayerPool`, served to `MediaServices`
/// while a test serves a pip fixture): the pool's `makePlayer` wraps this
/// fake for every borrow, and the window's `MediaVideo` joins it under the
/// same key, as it would the real player.
final class YamlFakePipPlayer: AVPlayer {
    private var stubItem: YamlFakePipItem

    /// `url` decides whether the clip can load at all, the way the real
    /// player answers a missing file with a failure: a `does-not-exist` URL
    /// or a `file://` URL with nothing behind it reports `.failed` so the
    /// orchestrator drops the campaign before display (f38), exactly as the
    /// Flutter fake throwing on such URLs does. Anything else is the usual
    /// frozen clip below.
    init(url: String) {
        self.stubItem = Self.stub(for: url)
        super.init()
    }

    private static func playable(_ url: String) -> Bool {
        if url.contains("does-not-exist") {
            return false
        }
        if let fileURL = URL(string: url), fileURL.isFileURL {
            return FileManager.default.fileExists(atPath: fileURL.path)
        }
        return true
    }

    private static func stub(for url: String) -> YamlFakePipItem {
        YamlFakePipItem(playable: playable(url))
    }

    /// Whether the fake is "playing". Starts true (autoplay); `play()` and
    /// `pause()` flip it so the chrome's play/pause glyph and the
    /// pause/play Clicked reports toggle exactly like a real player, while
    /// the frame itself never moves (see `currentTime`).
    private var playing = true

    override var currentItem: AVPlayerItem? { stubItem }

    /// The stub item never changes behind the getter's back: a pool
    /// re-pointing the player at another URL rebuilds the stub from the URL
    /// the new item was made for (so a reused fake still answers the new
    /// campaign's playability), and the manual KVO below keeps the engine's
    /// item observation on the stub.
    override func replaceCurrentItem(with item: AVPlayerItem?) {
        guard let item,
              let url = objc_getAssociatedObject(item, &pipFakeURLKey) as? String
        else { return }
        let next = Self.stub(for: url)
        willChangeValue(for: \.currentItem)
        stubItem = next
        didChangeValue(for: \.currentItem)
    }

    /// Frozen except for the play/pause flag above: the chrome shows the
    /// pause glyph and the progress stays at 4/12 s, so goldens never
    /// capture a moving frame.
    override var rate: Float {
        get { playing ? 1 : 0 }
        set { /* rate is derived from play()/pause() below */ }
    }

    /// The engine reads `timeControlStatus`, not `rate`, to tell playing from
    /// a stall, so the fake reports the same playing flag here.
    override var timeControlStatus: AVPlayer.TimeControlStatus {
        playing ? .playing : .paused
    }

    /// Frozen except for the play/pause flag above.
    override func currentTime() -> CMTime { CMTime(seconds: 4, preferredTimescale: 600) }

    /// Autoplay, mute-toggle pause and backgrounding all route through these.
    /// They flip the playing flag (with manual KVO on both `rate`, which the
    /// player's own writes report, and `timeControlStatus`, which the
    /// floater's playing state observes) but never move the frame.
    override func play() {
        willChangeValue(for: \.rate)
        willChangeValue(for: \.timeControlStatus)
        playing = true
        didChangeValue(for: \.timeControlStatus)
        didChangeValue(for: \.rate)
    }

    override func pause() {
        willChangeValue(for: \.rate)
        willChangeValue(for: \.timeControlStatus)
        playing = false
        didChangeValue(for: \.timeControlStatus)
        didChangeValue(for: \.rate)
    }

    /// `endVideo` runs the clip out by seeking near its end, the way the
    /// hand-written tests do (see `inlineRunOut`): a seek into the last half
    /// second posts the end-of-item notification, so the orchestrator honors
    /// `onMediaEnd` (f32) exactly as playback reaching the end does.
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime) async -> Bool {
        if time.seconds >= 11.5 {
            NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: stubItem)
        }
        return true
    }
}

/// A stub item reporting a 12 s ready video. The asset behind it never loads
/// (its status is pinned below), so only the duration here is ever read.
final class YamlFakePipItem: AVPlayerItem {
    private let playable: Bool

    init(playable: Bool = true) {
        self.playable = playable
        super.init(asset: AVMutableComposition(), automaticallyLoadedAssetKeys: nil)
    }

    override var duration: CMTime { CMTime(seconds: 12, preferredTimescale: 600) }

    /// Ready from the first observation, so the orchestrator reveals the
    /// window instead of abandoning the load — or failed, so it drops the
    /// campaign before display exactly as an unloadable file does.
    override var status: Status { playable ? .readyToPlay : .failed }
}

/// The player pool the driver serves to `MediaServices` while a test's
/// campaigns come from a pip fixture: every borrow wraps `YamlFakePipPlayer`
/// (with the URL the item was made for, kept on it as an associated object),
/// so the PiP's parity fake holds and the failure rule (`does-not-exist`,
/// missing file) still drops the campaign.
private var pipFakeURLKey: UInt8 = 0

func pipPlayerPool(_ loader: MediaResourceLoader) -> VideoPlayerPool {
    let pool = VideoPlayerPool(
        maxPlayers: 3,
        makeItem: { url in
            let item = mediaVideoItem(for: url, loader: loader)
            objc_setAssociatedObject(
                item, &pipFakeURLKey, url.absoluteString, .OBJC_ASSOCIATION_RETAIN)
            return item
        },
        releaseItem: { loader.cancelLoading(for: $0) },
        makePlayer: { item in
            let url = objc_getAssociatedObject(item, &pipFakeURLKey) as? String
            return DigiaVideoPlayer(player: YamlFakePipPlayer(url: url ?? ""))
        })
    pool.observeMemoryPressure()
    return pool
}

/// The fake renders no frames, so its layer stays transparent (showing the
/// window's navy backdrop) until forced: paint it opaque black, the colour
/// the Flutter/Android fakes draw, so the golden matches every stack. Only
/// the floater's own layer is touched — story videos keep their real
/// frames — identified through the layer's player.
@MainActor
func blackenYamlPipSurface(in window: UIWindow, player: AVPlayer) {
    func walk(_ view: UIView) {
        // The engine's bare video layer host (`MediaVideo`'s PlayerLayerView),
        // which the floater window's video draws through.
        if view is PlayerLayerView,
           let layer = view.layer as? AVPlayerLayer,
           layer.player === player
        {
            layer.backgroundColor = UIColor.black.cgColor
            layer.opacity = 1
        }
        for subview in view.subviews { walk(subview) }
    }
    walk(window)
}
