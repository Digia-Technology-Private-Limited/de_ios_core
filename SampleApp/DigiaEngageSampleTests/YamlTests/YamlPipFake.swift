import AVFoundation
import ObjectiveC
import UIKit
@testable import DigiaEngage
import DigiaVideoEngine

/// The YAML video fakes: AVPlayer stand-ins the engine's player pool hands out,
/// so every video a test shows plays without touching a real decoder (a real
/// player never loads the fixture media reliably in a test process, and real
/// playback is non-deterministic). They answer the way a real player would —
/// play/pause and rate, a ready item, a seek that lands, mute — while the
/// frame itself never moves, the way the Flutter/Android fake players freeze
/// their pixels. Test-only: no `Sources/` change. The fakes reach the SDK
/// through the engine's player pool (`bootForTest` serves the pool): the
/// pool's `makePlayer` wraps a fake for every borrow, and the window's
/// `MediaVideo` joins it under the same key, as it would the real player.
class YamlFakePlayer: AVPlayer {
    private var stubItem: YamlFakePipItem

    /// Whether the clip starts playing (`pip`: yes, its parity fake mirrors
    /// the stacks' autoplaying fake; the general fake starts paused and the
    /// engine's play drives it).
    private var playing: Bool

    /// `url` decides whether the clip can load at all, the way the real
    /// player answers an unloadable file with a failure: a `does-not-exist`
    /// URL, a `file://` URL with nothing behind it, or a `testkit.local`
    /// asset the mock server does not ship (the driver's session would 404
    /// it) reports `.failed` so the surface drops the campaign before display
    /// (f38), exactly as the Flutter fake throwing on such URLs does. Anything
    /// else is the usual frozen clip below.
    init(url: String, startsPlaying: Bool) {
        self.stubItem = Self.stub(for: url)
        self.playing = startsPlaying
        super.init()
    }

    private static func playable(_ url: String) -> Bool {
        if url.contains("does-not-exist") {
            return false
        }
        if let fileURL = URL(string: url), fileURL.isFileURL {
            return FileManager.default.fileExists(atPath: fileURL.path)
        }
        // The mock server serves `testkit.local/assets/*` from disk and 404s
        // what it does not ship (`YamlTestkitURLProtocol`), so playability is
        // the file's existence.
        if let remote = URL(string: url),
           let host = remote.host?.lowercased(), host.hasSuffix("testkit.local"),
           remote.path.hasPrefix("/assets/"),
           let workspace = FixtureLoader.workspaceURL()
        {
            let relative = remote.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return FileManager.default.fileExists(
                atPath: workspace
                    .appendingPathComponent("testkit/mock-server")
                    .appendingPathComponent(relative).path)
        }
        return true
    }

    private static func stub(for url: String) -> YamlFakePipItem {
        YamlFakePipItem(playable: playable(url))
    }

    /// Whether the fake is "playing". `play()`, `pause()` and a `rate` write
    /// flip it so the chrome's play/pause glyph and the pause/play Clicked
    /// reports toggle exactly like a real player, while the frame itself never
    /// moves (see `currentTime`).
    /// Frozen: the fake never loads pixels, so a seek reports where the seek
    /// asked to be and nothing moves from there. `pip` keeps its authored
    /// 4 s frame; the general fake reports the last seek target.
    var seekTargetSeconds: Double = 0

    override var currentItem: AVPlayerItem? { stubItem }

    /// The stub item never changes behind the getter's back: a pool
    /// re-pointing the player at another URL rebuilds the stub from the URL
    /// the new item was made for (so a reused fake still answers the new
    /// campaign's playability), and the manual KVO below keeps the engine's
    /// item observation on the stub.
    override func replaceCurrentItem(with item: AVPlayerItem?) {
        guard let item,
              let url = objc_getAssociatedObject(item, &yamlFakeURLKey) as? String
        else { return }
        let next = Self.stub(for: url)
        willChangeValue(for: \.currentItem)
        stubItem = next
        didChangeValue(for: \.currentItem)
    }

    /// Frozen except for the play/pause flag above: the chrome shows the
    /// pause glyph and the progress stays where the seek put it, so goldens
    /// never capture a moving frame.
    override var rate: Float {
        get { playing ? 1 : 0 }
        // The engine starts a player by writing `rate` (a real player's play
        // does the same), not by calling `play()` on it.
        set { if newValue > 0 { play() } else { pause() } }
    }

    /// The engine reads `timeControlStatus`, not `rate`, to tell playing from
    /// a stall, so the fake reports the same playing flag here.
    override var timeControlStatus: AVPlayer.TimeControlStatus {
        playing ? .playing : .paused
    }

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

    /// A seek lands at once at the asked time (a real player's seek, minus
    /// the frame): the playhead moves there, and a seek into the last half
    /// second is playback reaching the end, which posts the end-of-item
    /// notification the way the engine reads a video running out (`endVideo`,
    /// `onMediaEnd`). One override covers every entry point: the async seek
    /// the driver's `inlineRunOut` awaits and the completion-handler seek
    /// (`VideoShowing`'s start, the pool's restart) share a selector, and a
    /// looping restart's plain seek is overridden beside them.
    override func seek(
        to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
        completionHandler: ((Bool) -> Void)?
    ) {
        runOutAt(time)
        completionHandler?(true)
    }

    override func seek(to time: CMTime) {
        runOutAt(time)
    }

    private func runOutAt(_ time: CMTime) {
        seekTargetSeconds = time.seconds.isFinite ? max(0, time.seconds) : 0
        if time.seconds >= 11.5 {
            NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: stubItem)
        }
    }
}

/// The PiP parity fake: a black 12 s video frozen 4 s in, playing. Mirrors
/// the Flutter `_YamlFakeVideo` (black surface, 12 s, position 4 s, isPlaying)
/// and the Android pinned fake, so the PiP chrome progress matches every
/// stack.
final class YamlFakePipPlayer: YamlFakePlayer {
    init(url: String) {
        super.init(url: url, startsPlaying: true)
    }

    /// Frozen at the parity fake's authored frame.
    override func currentTime() -> CMTime { CMTime(seconds: 4, preferredTimescale: 600) }
}

/// The general fake: a 12 s clip that starts paused (the engine's own play
/// decides) and reports the playhead the seeks moved it to, so a video's
/// authored start (`startMs`) reads back the way it does on a real player.
final class YamlFakeVideoPlayer: YamlFakePlayer {
    init(url: String) {
        super.init(url: url, startsPlaying: false)
    }

    override func currentTime() -> CMTime {
        CMTime(seconds: seekTargetSeconds, preferredTimescale: 600)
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

/// The URL each pool-made item was created for, kept on it so the fake can
/// rebuild its stub (and its playability) when the pool re-points the player.
private var yamlFakeURLKey: UInt8 = 0

/// The player pool the driver serves to `MediaServices` while a test's
/// campaigns come from a pip fixture: every borrow wraps `YamlFakePipPlayer`
/// (with the URL the item was made for, kept on it as an associated object),
/// so the PiP's parity fake holds and the failure rule (`does-not-exist`,
/// missing file) still drops the campaign.
func pipPlayerPool(_ loader: MediaResourceLoader) -> VideoPlayerPool {
    let pool = VideoPlayerPool(
        maxPlayers: 3,
        makeItem: { url in
            let item = mediaVideoItem(for: url, loader: loader)
            objc_setAssociatedObject(
                item, &yamlFakeURLKey, url.absoluteString, .OBJC_ASSOCIATION_RETAIN)
            return item
        },
        releaseItem: { loader.cancelLoading(for: $0) },
        makePlayer: { item in
            let url = objc_getAssociatedObject(item, &yamlFakeURLKey) as? String
            return DigiaVideoPlayer(player: YamlFakePipPlayer(url: url ?? ""))
        })
    pool.observeMemoryPressure()
    return pool
}

/// The player pool every other test suite is served: every video any surface
/// shows wraps `YamlFakeVideoPlayer`, so playback is deterministic and no
/// real decoder runs in a test process.
func yamlVideoPlayerPool(_ loader: MediaResourceLoader) -> VideoPlayerPool {
    let pool = VideoPlayerPool(
        maxPlayers: 3,
        makeItem: { url in
            let item = mediaVideoItem(for: url, loader: loader)
            objc_setAssociatedObject(
                item, &yamlFakeURLKey, url.absoluteString, .OBJC_ASSOCIATION_RETAIN)
            return item
        },
        releaseItem: { loader.cancelLoading(for: $0) },
        makePlayer: { item in
            let url = objc_getAssociatedObject(item, &yamlFakeURLKey) as? String
            return DigiaVideoPlayer(player: YamlFakeVideoPlayer(url: url ?? ""))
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
