import AVFoundation
import ObjectiveC
import UIKit
@testable import DigiaEngage
import DigiaVideoEngine

/// The YAML video fakes: AVPlayer stand-ins the engine's player pool hands out,
/// so every video a test shows behaves deterministically instead of racing the
/// simulator's decoders (real playback stalled and skipped turns between
/// runs). They answer the way a real player would — play/pause and rate, a
/// seek that lands, mute — while the frame itself never moves, the way the
/// Flutter/Android fake players freeze their pixels. Test-only: no `Sources/`
/// change. The fakes reach the SDK through the engine's player pool
/// (`bootForTest` serves the pool): the pool's `makePlayer` wraps a fake for
/// every borrow, and the surface's `MediaVideo` joins it under the same key,
/// as it would the real player.
class YamlFakePlayer: AVPlayer {
    /// Whether the fake starts playing (`pip`: yes, its parity fake mirrors
    /// the stacks' autoplaying fake; the general fake starts paused and the
    /// engine's own play decides).
    private var playing: Bool

    /// The playhead the last seek asked for. Frozen: the fake never advances
    /// by itself, so a video's authored start reads back exactly, and goldens
    /// never capture a moving frame.
    var seekTargetSeconds: Double = 0

    init(startsPlaying: Bool) {
        self.playing = startsPlaying
        self.launch = Self.launches
        super.init()
        Self.live.add(self)
    }

    /// Every fake alive, for the audio facts the engine asks about (`setOwnAudioListedEarly`): the engine's question names no player.
    nonisolated(unsafe) static let live = NSHashTable<YamlFakePlayer>.weakObjects()

    /// How often the player went from paused to playing. A second start is a paused video playing again.
    private(set) var playStarts = 0

    /// `setVideoDecoders`: how many fakes may hold a working item at once, as the phone's hardware
    /// decoders allow; `nil` (every launch) is unlimited. An item made beyond it fails the way
    /// AVFoundation fails one with no decoder free (`AVError.decoderTemporarilyUnavailable`).
    nonisolated(unsafe) private(set) static var decoderCapacity: Int?

    /// Which launch made this fake: fakes of earlier tests may still be alive, and hold no decoder of this one.
    nonisolated(unsafe) private static var launches = 0
    private let launch: Int

    /// Every launch: no decoder limit, and only the fakes made from now on count.
    static func resetForLaunch() {
        decoderCapacity = nil
        launches += 1
    }

    static func setDecoderCapacity(_ capacity: Int) { decoderCapacity = capacity }

    /// The fakes the running launch made.
    static var launched: [YamlFakePlayer] { live.allObjects.filter { $0.launch == launches } }

    /// Whether this fake holds a decoder now: it has an item that has not failed.
    var holdsDecoder: Bool {
        guard let item = currentItem else { return false }
        return item.status != .failed
    }

    /// Whether a new item made now finds no decoder free. `except` is the fake the item is for.
    static func decoderBusy(except player: YamlFakePlayer? = nil) -> Bool {
        guard let capacity = decoderCapacity else { return false }
        return launched.filter { $0 !== player && $0.holdsDecoder }.count >= capacity
    }

    /// The URL the fake's current item was made for, so `evictVideo campaign` can find the campaign's player.
    var sourceURL: String?

    /// Bumped by every start, so `evictVideo` can find the most recently started fake.
    nonisolated(unsafe) private static var starts = 0
    private(set) var startedAt = 0

    /// `evictVideo`: the OS takes this playing fake's decoder, as on decoder pressure. AVFoundation
    /// says so by failing the playing item with `AVError.mediaServicesWereReset` (or
    /// `.decoderTemporarilyUnavailable`); the engine hears it on `AVPlayerItemFailedToPlayToEndTime`.
    @MainActor func loseDecoder() {
        guard let item = currentItem else { return }
        NotificationCenter.default.post(
            name: .AVPlayerItemFailedToPlayToEndTime, object: item,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: AVError(.decoderTemporarilyUnavailable)])
    }

    /// Whether the player plays now with sound: what the phone lists as audio playing.
    var playsAudibly: Bool { playing && !isMuted && volume > 0 }

    fileprivate static func address(of p: AVPlayer) -> String {
        String(ObjectIdentifier(p).hashValue)
    }

    /// Frozen except for the play/pause flag below: the chrome shows the
    /// pause glyph and the progress stays where the seek put it.
    override var rate: Float {
        get { playing && !networkStalled && !rebuffering ? 1 : 0 }
        // The engine starts a player by writing `rate` (a real player's play
        // does the same), not by calling `play()` on it.
        set { if newValue > 0 { play() } else { pause() } }
    }

    /// The engine reads `timeControlStatus`, not `rate`, to tell playing from
    /// a stall, so the fake reports the same playing flag here.
    override var timeControlStatus: AVPlayer.TimeControlStatus {
        guard playing else { return .paused }
        return networkStalled || rebuffering ? .waitingToPlayAtSpecifiedRate : .playing
    }

    /// `rebufferVideos: true`: this player had started and now waits for data at its playhead, still wanting to
    /// play, until `rebufferVideos: false`. Only players that already started; reset at every boot.
    private var rebuffering = false

    /// Puts every live fake that already started into (or out of) buffering.
    @MainActor static func setRebuffering(_ on: Bool) {
        for player in live.allObjects where on ? player.playStarts > 0 : player.rebuffering {
            guard player.rebuffering != on else { continue }
            player.willChangeValue(for: \.rate)
            player.willChangeValue(for: \.timeControlStatus)
            player.rebuffering = on
            player.didChangeValue(for: \.timeControlStatus)
            player.didChangeValue(for: \.rate)
        }
    }

    /// The network dropped under this turn (`failVideo: network`): as a real
    /// player does, it keeps wanting to play but waits for data — rate 0,
    /// `timeControlStatus` waiting. Lasts for the turn: the next video on the
    /// player (a play after a seek) loads afresh.
    private var networkStalled = false

    func stallForNetwork() {
        guard !networkStalled else { return }
        willChangeValue(for: \.rate)
        willChangeValue(for: \.timeControlStatus)
        networkStalled = true
        didChangeValue(for: \.timeControlStatus)
        didChangeValue(for: \.rate)
    }

    /// The play in flight: a real player does not report itself playing at
    /// once — some hundreds of ms pass between the play and the first rate
    /// anything can read. The fake keeps that beat, so a turn's bookkeeping
    /// (the rail's first poll after the first frame) always lands between the
    /// first frame and the play, the way it does against a real player.
    private var pendingPlay: DispatchWorkItem?

    class var playStartup: TimeInterval { 0.25 }

    /// Which turn of this player the driver's video log is looking at. The
    /// engine's pool hands one player to several videos in a row (a rail's
    /// cards share the file), and the log tells them apart by turn: a play
    /// that follows a seek — the engine's turn shape, borrow, seek to the
    /// turn's start, play — bumps the epoch, so the next video on the same
    /// player counts as its own entry. A play without a seek (a resume after
    /// backgrounding or a hold) is the same turn going on.
    private(set) var turnEpoch = 0
    private var seekedSinceLastPlay = false

    /// Autoplay, mute-toggle pause and backgrounding all route through these.
    /// They flip the playing flag (with manual KVO on both `rate`, which the
    /// player's own writes report, and `timeControlStatus`, which the
    /// floater's playing state observes) but never touch the real player's
    /// transport, so a fake never decodes, makes sound or advances a frame.
    override func play() {
        pendingPlay?.cancel()
        let start = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let stallEnds = self.seekedSinceLastPlay && self.networkStalled
            if self.seekedSinceLastPlay {
                self.seekedSinceLastPlay = false
                self.turnEpoch += 1
            }
            guard !self.playing || stallEnds else { return }
            self.willChangeValue(for: \.rate)
            self.willChangeValue(for: \.timeControlStatus)
            if !self.playing {
                self.playStarts += 1
                Self.starts += 1
                self.startedAt = Self.starts
            }
            self.playing = true
            if stallEnds { self.networkStalled = false }
            self.didChangeValue(for: \.timeControlStatus)
            self.didChangeValue(for: \.rate)
        }
        guard Self.playStartup > 0 else {
            pendingPlay = nil
            start.perform()
            return
        }
        pendingPlay = start
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.playStartup, execute: start)
    }

    override func pause() {
        pendingPlay?.cancel()
        pendingPlay = nil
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
        seeked(to: time)
        completionHandler?(true)
    }

    override func seek(to time: CMTime) {
        seeked(to: time)
    }

    // Move the frozen sample without simulating a seek or an item-end notification.
    func setPlaybackPosition(_ seconds: Double) {
        seekTargetSeconds = seconds
    }

    private func seeked(to time: CMTime) {
        seekTargetSeconds = time.seconds.isFinite ? max(0, time.seconds) : 0
        seekedSinceLastPlay = true
        let duration = currentItem?.duration.seconds ?? .nan
        if duration.isFinite, time.seconds >= duration - 0.5 {
            NotificationCenter.default.post(
                name: .AVPlayerItemDidPlayToEndTime, object: currentItem)
        }
    }
}

/// The PiP parity fake: a black 12 s video frozen 4 s in, playing. Mirrors
/// the Flutter `_YamlFakeVideo` (black surface, 12 s, position 4 s, isPlaying)
/// and the Android pinned fake, so the PiP chrome progress matches every
/// stack.
final class YamlFakePipPlayer: YamlFakePlayer {
    private var stubItem: YamlFakePipItem

    /// `url` decides whether the clip can load at all, the way the real
    /// player answers an unloadable file with a failure: a `does-not-exist`
    /// URL, a `file://` URL with nothing behind it, or a `testkit.local`
    /// asset the mock server does not ship (the driver's session would 404
    /// it) reports `.failed` so the orchestrator drops the campaign before
    /// display (f38), exactly as the Flutter fake throwing on such URLs does.
    /// Anything else is the usual frozen clip below.
    init(url: String) {
        self.stubItem = Self.stub(for: url, decoderBusy: YamlFakePlayer.decoderBusy())
        super.init(startsPlaying: true)
        sourceURL = url
    }

    /// The pool let go of the item (`replaceCurrentItem(with: nil)`): the stub stays for the
    /// getter below, but the fake no longer holds a decoder.
    private var itemReleased = false

    override var holdsDecoder: Bool { !itemReleased && super.holdsDecoder }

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

    private static func stub(for url: String, decoderBusy: Bool) -> YamlFakePipItem {
        YamlFakePipItem(playable: playable(url), decoderBusy: decoderBusy)
    }

    override func currentTime() -> CMTime { CMTime(seconds: 4, preferredTimescale: 600) }

    /// Plays at once, as main's PiP fake did: the startup beat above is for
    /// the story rail's bookkeeping, and a golden captured inside it showed
    /// the PiP chrome's play glyph instead of main's pause.
    override class var playStartup: TimeInterval { 0 }

    /// The stub item never changes behind the getter's back: a pool
    /// re-pointing the player at another URL rebuilds the stub from the URL
    /// the new item was made for (so a reused fake still answers the new
    /// campaign's playability), and the manual KVO below keeps the engine's
    /// item observation on the stub.
    override var currentItem: AVPlayerItem? { stubItem }

    override func replaceCurrentItem(with item: AVPlayerItem?) {
        guard let item,
              let url = objc_getAssociatedObject(item, &yamlFakeURLKey) as? String
        else {
            if item == nil { itemReleased = true }
            return
        }
        itemReleased = false
        sourceURL = url
        let next = Self.stub(for: url, decoderBusy: YamlFakePlayer.decoderBusy(except: self))
        willChangeValue(for: \.currentItem)
        stubItem = next
        didChangeValue(for: \.currentItem)
    }
}

/// The general fake: a controlled real player. It keeps the item the pool
/// made for the URL — so readiness, duration and an unloadable file's
/// failure are the real player's own answers (an open failure drops the
/// surface, the open-fail seam) — and its layer reports the first frame the
/// way a loaded item does, while play state and playhead are the fake's
/// deterministic answers above. A video that plays never advances: a story
/// turn ends through the driver's `endVideo`, an authored start reads back
/// exactly.
final class YamlFakeVideoPlayer: YamlFakePlayer {
    init(item: AVPlayerItem?) {
        super.init(startsPlaying: false)
        replaceCurrentItem(with: item)
    }

    override func replaceCurrentItem(with item: AVPlayerItem?) {
        if let item { sourceURL = objc_getAssociatedObject(item, &yamlFakeURLKey) as? String }
        super.replaceCurrentItem(with: item)
    }

    override func currentTime() -> CMTime {
        CMTime(seconds: seekTargetSeconds, preferredTimescale: 600)
    }
}

/// A stub item reporting a 12 s ready video. The asset behind it never loads
/// (its status is pinned below), so only the duration here is ever read.
final class YamlFakePipItem: AVPlayerItem {
    private let playable: Bool
    private let decoderBusy: Bool

    init(playable: Bool = true, decoderBusy: Bool = false) {
        self.playable = playable
        self.decoderBusy = decoderBusy
        super.init(asset: AVMutableComposition(), automaticallyLoadedAssetKeys: nil)
    }

    override var duration: CMTime { CMTime(seconds: 12, preferredTimescale: 600) }

    /// Ready from the first observation, so the orchestrator reveals the
    /// window instead of abandoning the load — or failed, so it drops the
    /// campaign before display exactly as an unloadable file does, or (beyond
    /// `setVideoDecoders`) as an item with no decoder free does.
    override var status: Status { playable && !decoderBusy ? .readyToPlay : .failed }

    override var error: Error? { decoderBusy ? AVError(.decoderTemporarilyUnavailable) : super.error }
}

/// An item made beyond `setVideoDecoders` by the general pool. Like an item AVFoundation finds no
/// decoder for, it starts unknown and fails a moment later (`AVError.decoderTemporarilyUnavailable`):
/// an item failed from its first read is not heard by a showing that starts watching after the borrow.
final class YamlDecoderBusyItem: AVPlayerItem {
    private var failed = false

    /// An empty asset: the player never loads a file for it, so only the failure below is seen.
    init() {
        super.init(asset: AVMutableComposition(), automaticallyLoadedAssetKeys: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.willChangeValue(for: \.status)
            self.failed = true
            self.didChangeValue(for: \.status)
        }
    }

    override var status: Status { failed ? .failed : .unknown }
    override var error: Error? { failed ? AVError(.decoderTemporarilyUnavailable) : nil }
}

/// The URL each pool-made item was created for, kept on it so the pip fake
/// can rebuild its stub (and its playability) when the pool re-points the
/// player.
private var yamlFakeURLKey: UInt8 = 0

/// The player pool the driver serves to `MediaServices` while a test's
/// campaigns come from a pip fixture: every borrow wraps `YamlFakePipPlayer`
/// (with the URL the item was made for, kept on it as an associated object),
/// so the PiP's parity fake holds and the failure rule (`does-not-exist`,
/// missing file) still drops the campaign.
func pipPlayerPool(_ loader: MediaResourceLoader) -> VideoPlayerPool {
    _ = yamlPipReadyForDisplay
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
/// real transport runs in a test process.
func yamlVideoPlayerPool(_ loader: MediaResourceLoader) -> VideoPlayerPool {
    // Each launch makes a new pool: the reels driver counts loads of a link from here (`assertVideoRequests`).
    YamlReelsLoads.bootMark()
    let pool = VideoPlayerPool(
        maxPlayers: 3,
        makeItem: { url in
            YamlReelsLoads.noteHanded(url.absoluteString)
            if YamlFakePlayer.decoderBusy() { return YamlDecoderBusyItem() }
            let item = mediaVideoItem(for: url, loader: loader)
            objc_setAssociatedObject(item, &yamlFakeURLKey, url.absoluteString, .OBJC_ASSOCIATION_RETAIN)
            return item
        },
        releaseItem: { loader.cancelLoading(for: $0) },
        makePlayer: { DigiaVideoPlayer(player: YamlFakeVideoPlayer(item: $0)) })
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

/// The fake decodes nothing, so its layer never turns ready for display and the
/// engine keeps the video hidden behind its still (the window's navy backdrop
/// in the goldens). main's floater fake was drawn at once; answer "ready" for a
/// layer showing the PiP fake, so the first frame lands and the blackened layer
/// shows, as on main and the Flutter/Android fakes. Every other layer keeps
/// AVFoundation's own answer. Installed once, by the PiP pool.
private let yamlPipReadyForDisplay: Void = {
    let cls: AnyClass = AVPlayerLayer.self
    let selector = #selector(getter: AVPlayerLayer.isReadyForDisplay)
    guard let method = class_getInstanceMethod(cls, selector) else { return }
    typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
    let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
    let block: @convention(block) (AVPlayerLayer) -> Bool = { layer in
        layer.player is YamlFakePipPlayer || original(layer, selector)
    }
    method_setImplementation(method, imp_implementationWithBlock(block))
}()
