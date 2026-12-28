import AVFoundation
import AVKit
import Combine
import SwiftUI
import UIKit

internal import DigiaVideoEngine

extension MediaFit {
    /// The `AVPlayerLayer` gravity for the fit: cover crops, contain letterboxes, fill stretches.
    /// The layer fits the frame relative to its own bounds, so there is no fit maths here (N1).
    var videoGravity: AVLayerVideoGravity {
        switch self {
        case .cover: .resizeAspectFill
        case .contain: .resizeAspect
        case .fill: .resize
        }
    }
}

/// What a video shows until its first frame (Q1): the authored thumbnail, else the BlurHash,
/// else the dark backdrop. No frame is cut from the video. A non-blank thumbnail always goes to
/// `MediaImage`, which reports an unusable one as `invalid_url` and draws the BlurHash in its
/// place (R1-17, the same rule on every stack).
enum MediaVideoStill: Equatable {
    case thumbnail(String)
    case blurHash(String)
    case backdrop

    init(thumbnailUrl: String?, blurHash: String?) {
        if let thumbnailUrl, !thumbnailUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self = .thumbnail(thumbnailUrl)
        } else if let blurHash, !blurHash.isEmpty {
            self = .blurHash(blurHash)
        } else {
            self = .backdrop
        }
    }

    /// Whether something can actually show before the first frame: a usable thumbnail URL or a
    /// BlurHash. Only when nothing can does the spinner appear.
    static func canShow(thumbnailUrl: String?, blurHash: String?) -> Bool {
        if let thumbnailUrl, mediaUsableURL(thumbnailUrl) != nil { return true }
        return !(blurHash ?? "").isEmpty
    }
}

/// The dark ground under a video's still, the same #1A1A1A as Android and Flutter.
let mediaVideoBackdrop = Color(red: 0x1A / 255, green: 0x1A / 255, blue: 0x1A / 255)

/// The one video wrapper every surface renders through. Flat parameters, like `MediaImage`.
///
/// Until the first frame it shows the still (`MediaVideoStill`) on the dark backdrop. A spinner
/// appears only when no still can show, after `spinnerDelay` (~400 ms) with no first frame. When
/// the video can't load (or the URL is unusable) it shows the "Video couldn't be loaded." box (the
/// white warning triangle above the text on the dark ground), and reports health once:
/// `invalid_url`, `http_4xx` or `decode`.
/// What fails through the range cache: any HTTP status other than 2xx or 416 arrives as the
/// engine's `.http(status)` (`videoCacheHTTPStatus`), and a showing that gets it fails and draws
/// the box, a 5xx, 408 and 429 included; only a 4xx (408 and 429 too) is reported as `http_4xx`,
/// a 5xx fails with no health report. A network failure or a timeout (the engine's `.network`)
/// reports nothing and draws no box: the video keeps its still (or the dark ground) and its last
/// frame, the engine raises the spinner over it after 1 s, and it plays when the network is back,
/// before its first frame as after it. A stream has no range cache: only its 4xx (and a 404 from
/// CoreMedia) is an `.http` failure; its other server faults stay `.network`. Never throws from
/// the render path.
///
/// The player always comes from the pool (`MediaServices.videoPool`, OD-15), at `poolPriority`.
/// With a `playerKey`, a remount under the same key and URL resumes where it was. Without one the
/// node borrows under a key of its own, stable while it is mounted, and its player is destroyed
/// when it leaves: nothing is left idle for a dead node. An eviction shows the still again, and a
/// refused borrow shows the still and reports nothing. Remote items read through the range
/// cache; `file://` plays directly.
///
/// `showControls` draws `main`'s native playback controls (`AVPlayerViewController`), as canvas
/// and nudge video did on `main`; every other surface leaves it off. The controls appear with
/// the first frame; until then the still shows (OD-7).
///
/// `groundAfterFirstFrame` is what a letterbox shows once the first frame is drawn: black by
/// default (OD-16); a surface passes the colour its `main` drew around the video (OD-18: the
/// inline story's video page passes #1A1A1A). The #1A1A1A backdrop is only the loading ground
/// before the first frame.
///
/// `bare` draws no ground of its own (no backdrop, no ground after the first frame) and no
/// loading spinner before the first frame: the caller owns what shows around and behind the video,
/// as on Android. The engine's wait spinner shows over the still and the last frame while the video
/// waits for the network, and over the last frame while it waits for data, here and everywhere but
/// past the first frame with `showControls`, whose AVKit controls have their own. The PIP window
/// and a rail tile pass it, so the window's own background or the tile's still shows through
/// (OD-20, OD-18). A thumbnail or BlurHash given to the video still draws until the first frame.
///
/// `pausesInBackground` pauses the player when the app resigns active and, on becoming active,
/// plays it again only if it was playing (a user's pause or an authored `autoplay: false` stays),
/// the same notifications the story rail and viewer pause on. Canvas and nudge video pass it; the
/// PIP, story and rail surfaces have their own rule.
///
/// `pausesWhenHidden` pauses the player while the view cannot be seen although it stays mounted:
/// scrolled fully out of its window or out of a clipping ancestor (a host's ScrollView keeps an
/// off-screen video mounted, so `onDisappear` never comes), or taken out of the window. Seen again,
/// it plays on from the same place only if it was playing, as with `pausesInBackground`. Canvas and
/// nudge video pass it. It also pauses while a Digia surface covers the video (a nudge, survey,
/// guide, game, story viewer or the expanded PiP, `MediaCoverState`) unless the video is drawn
/// inside that surface (`mediaCoverExempt`), and while a screen is presented over the video's
/// controller (a host sheet, full-screen cover, alert or modal, AV-17b). When the cover leaves it
/// plays on only if it was playing: a user's pause stays.
///
/// A video that mounts while it cannot run (covered, presented over, hidden, `suspended`) mounts
/// paused and takes no playback: it would otherwise preempt the video on screen, which then stays
/// paused for good (R-28). It starts, taking the playback as any autoplay does, once it can run.
///
/// AVKit's own full screen (`showControls`) is the video itself, not a cover: it neither pauses the
/// video nor, when SwiftUI reports the inline view gone meanwhile, closes it (R-27).
///
/// Callbacks (the same set on every stack): `onFirstFrame` once per opened URL (again after a
/// handover to a new holder), `onEnded` when playback reaches the end and isn't looping,
/// `onFailure` after health is reported, `onMutedByOther` when another Digia video took this
/// one's sound, or this one was refused it (one video makes sound at a time). The engine has
/// already muted the player; a surface that keeps its own mute state sets it to muted, without
/// reporting a click.
///
/// Story surfaces (T8) also use: `startMs`, where an opened player is put (nil keeps the pool's
/// playhead, so a remount resumes); `onReady`, the player at its first frame (the story reads
/// its playhead); `onLost`, when a video that had a player is on its still without one (taken,
/// decoder busy, or reclaimed); a rail card passes its turn then.
///
/// `replaceOnDecoderBusy` (default true): on a decoder-busy failure the video takes another
/// video's player; false shows its still instead.
struct MediaVideo: View {
    let url: String
    var fit: MediaFit = .cover
    var thumbnailUrl: String? = nil
    var blurHash: String? = nil
    var loop: Bool = false
    var muted: Bool = true
    /// The level when not muted, 0...1 (the PIP's authored volume). Independent of `muted`.
    var volume: Float = 1
    var autoplay: Bool = true
    /// The surface holds the video paused while it stays mounted (the PiP under a cover or while
    /// the app is not active): applied as the showing's run state (`VideoShowing.setAppActive`), so
    /// the play intent and the playback order survive the hold, and the video plays again when it
    /// ends only if it meant to play.
    var suspended: Bool = false
    var showControls: Bool = false
    var pausesInBackground: Bool = false
    var pausesWhenHidden: Bool = false
    /// A tap on the still of a video whose player was taken (or whose decoder was busy) borrows
    /// again and plays (rule 4), and a video in that state shows a play button on its still. Canvas
    /// and nudge video pass it. Off by default: other surfaces own their taps (the story pages,
    /// the rail opening the viewer, the PIP expanding).
    var tapToPlayWhenLost: Bool = false
    var groundAfterFirstFrame: Color = .black
    var bare: Bool = false
    var playerKey: String? = nil
    var poolPriority: PoolPriority = .onScreen
    /// Bumped by a surface that shows a video again after its player was taken (the PIP's tap,
    /// expand or play): a still borrows again and plays.
    var showAgain: Int = 0
    /// A surface's own still, drawn over the player until the surface stops passing it (a story
    /// page's authored thumbnail, until its first frame). It counts as a still, and sits under the
    /// spinner, so a network wait shows the spinner over it.
    var cover: AnyView? = nil
    var startMs: Int64? = nil
    var onFirstFrame: (() -> Void)? = nil
    var onReady: ((DigiaVideoPlayer) -> Void)? = nil
    var onLost: (() -> Void)? = nil
    var replaceOnDecoderBusy: Bool = true
    var onEnded: (() -> Void)? = nil
    var onFailure: (() -> Void)? = nil
    /// Called just before `onFailure` with whether the failure cannot heal by trying again (a 4xx,
    /// a bad URL, an unreadable file): the ones reported to health.
    var onFailureUnrecoverable: ((Bool) -> Void)? = nil
    /// Opts the video in to the engine's session negative cache (reels plan P2): a link that already
    /// failed with a 4xx (not 408, 429 or 416) or as an invalid URL fails at once, with no borrow and
    /// no request. Only the reels surfaces ask for it; off, the link is tried as always.
    var usesNegativeCache: Bool = false
    /// Reels end the showing when the transport rejects a URL, including on redirects.
    var failsOnURLPolicyError: Bool = false
    /// Opts the video in to the engine holding its first-frame report while the start seek (`startMs`) is pending or in flight, so the
    /// still stays until the video is at its start: a player that opens at 0 and is sought a moment later would otherwise show frame 0
    /// and then jump (reels plan D21b, D24-1). Only the reels page asks for it; off, the report is immediate as always.
    var holdsFirstFrameForStartSeek: Bool = false
    /// False draws nothing where the "Video couldn't be loaded." box would go, so the caller draws the failure itself
    /// (the reels page: its poster and "Video unavailable"). The failure is reported all the same.
    var showFailedBox: Bool = true
    /// True lets the spinner come after `spinnerDelay` also over a still (a `bare` video, a thumbnail, a
    /// BlurHash or a `cover`), as a video with none does. The reels page draws its poster itself and still shows its spinner.
    var spinnerOverStill: Bool = false
    var onMutedByOther: (() -> Void)? = nil
    /// How long a bare backdrop waits for the first frame before showing a spinner. Tests
    /// lengthen it to capture the backdrop alone.
    var spinnerDelay: TimeInterval = MediaVideo.defaultSpinnerDelay

    static let defaultSpinnerDelay: TimeInterval = 0.4

    @Environment(\.digiaCampaignKey) private var campaignKey
    @Environment(\.mediaServices) private var services
    @StateObject private var box = MediaVideoShowingBox()

    var body: some View {
        let showing = box.showing(pool: services.videoPool, spinnerDelay: spinnerDelay)
        MediaVideoContent(video: self, showing: showing, report: { [services, campaignKey] cause in
            services.reportHealth(campaignKey, .video, cause)
        })
    }

    /// What the engine's `VideoShowing` is given on every update.
    func spec(url: String, key: String?) -> VideoShowingSpec {
        var spec = VideoShowingSpec(
            url: url, key: key, priority: poolPriority, loop: loop, muted: muted, volume: volume,
            autoplay: autoplay, replaceOnDecoderBusy: replaceOnDecoderBusy, startMs: startMs,
            hasStill: !spinnerOverStill
                && (bare || cover != nil || MediaVideoStill.canShow(thumbnailUrl: thumbnailUrl, blurHash: blurHash)))
        spec.usesNegativeCache = usesNegativeCache
        spec.holdsFirstFrameForStartSeek = holdsFirstFrameForStartSeek
        return spec
    }

    @ViewBuilder
    func stillView(_ still: MediaVideoStill) -> some View {
        switch still {
        case let .thumbnail(thumbnail):
            // A failed thumbnail keeps its BlurHash, or draws nothing (MediaImage's rule).
            MediaImage(url: thumbnail, fit: fit, blurHash: blurHash)
        case let .blurHash(hash):
            MediaStill(fit: fit, blurHash: hash)
        case .backdrop:
            EmptyView()
        }
    }
}

/// The failure look of every video: the white warning triangle above
/// "Video couldn't be loaded.", on the dark ground.
struct MediaVideoFailedBox: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28))
            Text("Video couldn't be loaded.")
                .font(Font(DigiaFont.current.resolve(size: 13, weight: 400, italic: false)))
        }
        .foregroundStyle(.white)
    }
}

/// The tap area over a video with no player (`tapToPlayWhenLost`). A video that had a player and
/// lost it (`lost`: another video took it, its decoder was busy, or the OS reclaimed it) also draws a
/// play button on its still, so the user can see it stopped and that a tap plays it again. Before its
/// first borrow the area is invisible. The whole box takes the tap, not just the button.
private struct MediaVideoTapToPlay: View {
    let lost: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ZStack {
                Color.clear
                if lost {
                    // The floater chrome's scrim (black at 55%) behind a white glyph.
                    Image(systemName: "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                        // The triangle's weight sits left of its box; nudge it so it reads centred.
                        .offset(x: 2)
                        .frame(width: 48, height: 48)
                        .background(Circle().fill(Color.black.opacity(0.55)))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play video")
        .accessibilityHidden(!lost)
    }
}

/// Keeps one engine `VideoShowing` for a `MediaVideo` node, made on first use from the
/// environment's pool. All the decisions live in the showing; the view only draws.
@MainActor
final class MediaVideoShowingBox: ObservableObject {
    private var current: (pool: VideoPlayerPool, showing: VideoShowing)?

    func showing(pool: VideoPlayerPool, spinnerDelay: TimeInterval) -> VideoShowing {
        if let current, current.pool === pool { return current.showing }
        current?.showing.close()
        let showing = VideoShowing(pool: pool, spinnerDelay: spinnerDelay)
        current = (pool, showing)
        return showing
    }
}

/// Draws one `VideoShowing`: the still until the first frame, the player, the spinner, the
/// failed box. Passes the view's inputs and moments on to the showing.
private struct MediaVideoContent: View {
    let video: MediaVideo
    @ObservedObject var showing: VideoShowing
    let report: (String) -> Void
    /// The app resigned active (`pausesInBackground`).
    @State private var inactive = false
    /// The view cannot be seen though it is mounted (`pausesWhenHidden`).
    @State private var hidden = false
    /// A screen is presented over the view's controller (`pausesWhenHidden`).
    @State private var underPresented = false
    @ObservedObject private var coverState = MediaCoverState.shared
    @Environment(\.mediaCoverExempt) private var coverExempt
    @Environment(\.mediaServices) private var services
    /// What the view keeps between its mount and its moments, outside the render (no redraw).
    @StateObject private var mount = MediaVideoMount()
    /// The player's layer (or the controller) has a frame to draw. The OS drops it when the app
    /// goes to the background, and it is empty again for a moment after the app returns.
    @State private var layerReady = false
    @State private var rejectedURL: String?

    private var videoSpec: VideoShowingSpec {
        video.spec(url: rejectedURL == video.url ? "" : video.url, key: video.playerKey)
    }

    var body: some View {
        let still = MediaVideoStill(thumbnailUrl: video.thumbnailUrl, blurHash: video.blurHash)
        let _ = bindCallbacks()
        ZStack {
            if showing.failure != nil {
                if video.showFailedBox {
                    Color.black
                    MediaVideoFailedBox()
                }
            } else {
                if !video.bare {
                    showing.firstFrameShown ? video.groundAfterFirstFrame : mediaVideoBackdrop
                }
                // Also while the layer has nothing to draw after the app returns from the background:
                // the still, not the black ground, shows through that gap. Not for a bare video,
                // whose caller owns what shows behind it.
                if !showing.firstFrameShown || (!video.bare && !layerReady) {
                    video.stillView(still)
                }
                // Hidden until the first frame, also with controls: the still shows, not the
                // controller's black backdrop, and the controls come on top with the frame (OD-7).
                if let player = showing.player {
                    playerView(player)
                        .opacity(showing.firstFrameShown && (video.bare || layerReady) ? 1 : 0)
                }
                if let cover = video.cover { cover }
                // The engine also raises it while the video waits for the network, before its first
                // frame too, and past the first frame while it waits for data (a stall): AVKit's
                // controls have their own loading indicator, so a second one is not drawn past the
                // first frame.
                if showing.showSpinner, !(video.showControls && showing.firstFrameShown) {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                }
                // Only on a still with no player: a playing video and its controls keep their taps.
                if video.tapToPlayWhenLost, showing.player == nil {
                    MediaVideoTapToPlay(lost: showing.state == .waiting) { showing.userPlay() }
                }
            }
        }
        .clipped()
        .background {
            if video.pausesWhenHidden {
                ZStack {
                    MediaVisibilityProbe { visible in
                        hidden = !visible
                        applyRunState()
                    }
                    MediaHostCoverProbe { covered in
                        underPresented = covered
                        applyRunState()
                    }
                }
            }
        }
        .onChange(of: digiaCovered) { _ in applyRunState() }
        // The new value comes in the argument: the closure may still see the old properties.
        .onChange(of: video.suspended) {
            mount.suspended = $0
            applyRunState()
        }
        .onAppear {
            mount.closeAfterFullScreen = false
            mount.suspended = video.suspended
            let spec = videoSpec
            // The author changed `autoplay` while the view was away: that is the intent now.
            if spec.autoplay != mount.spec?.autoplay { mount.resumePlaying = false }
            mount.spec = spec
            // Mounted where it cannot run: paused, and the playback left to the video on screen
            // until it can (R-28). The hold goes on first, so the showing opens paused.
            mount.deferredAutoplay = (spec.autoplay || mount.resumePlaying) && !canRun
            applyRunState()
            showing.show(mount.effective(spec))
        }
        .onDisappear {
            // Into AVKit's full screen: the video plays on there (R-27).
            if mount.avkitFullScreen {
                mount.closeAfterFullScreen = true
                return
            }
            // A full-screen cover takes the view out of the window: a video that was playing
            // plays again when the view comes back, also one the user started (R-35B).
            mount.resumePlaying = mount.playingWhileRunnable
            mount.deferredAutoplay = false
            showing.close()
        }
        // What the showing did while it could run: a hold's pause (cover, hidden, inactive) is
        // not the user's, so it is not heard.
        .onReceive(showing.$state) { state in
            guard canRun else { return }
            switch state {
            case .playing: mount.playingWhileRunnable = true
            case .paused, .failed: mount.playingWhileRunnable = false
            default: break
            }
        }
        .onReceive(showing.$player) { player in
            guard video.failsOnURLPolicyError else { return }
            let url = video.url
            let rejected = $rejectedURL
            let pool = services.videoPool
            mount.observeURLPolicy(of: player) {
                if let origin = mediaUsableURL(url) { pool.recordFailure(.invalidURL, for: origin) }
                rejected.wrappedValue = url
            }
        }
        // The new spec comes in the argument: the closure may still see the old properties.
        .onChange(of: videoSpec) {
            // The author turned autoplay on or off: that is the intent now.
            if $0.autoplay != mount.spec?.autoplay { mount.resumePlaying = false }
            mount.spec = $0
            showing.show(mount.effective($0))
        }
        .onChange(of: video.showAgain) { _ in showing.userPlay() }
        .onReceive(MediaVideoTestFaults.fail) { kind in
            // Test-only: a playing video breaks the way the engine reports `kind`.
            guard case let .playing(player) = showing.state else { return }
            let failure: VideoFailure = switch kind {
            case .network: .network
            case .decoderBusy: .decoderBusy
            case .decode: .decode
            }
            showing.videoPlayer(player, didFail: failure, error: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            guard video.pausesInBackground else { return }
            inactive = true
            applyRunState()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guard video.pausesInBackground else { return }
            inactive = false
            applyRunState()
        }
    }

    /// The showing runs only while the app is active and the view can be seen: it pauses what
    /// wants to play and later resumes only that (`VideoShowing.setAppActive`). A video that
    /// mounted where it could not run starts now (R-28).
    private func applyRunState() {
        let active = canRun
        showing.setAppActive(active)
        guard active, mount.deferredAutoplay, let spec = mount.spec else { return }
        mount.deferredAutoplay = false
        showing.show(mount.effective(spec))
    }

    /// The app is active, the view can be seen, nothing covers it and the surface does not hold it.
    /// AVKit's full screen is the video itself: the inline view under it is neither covered nor
    /// hidden meanwhile (R-27).
    private var canRun: Bool {
        let fullScreen = mount.avkitFullScreen
        let obscured = video.pausesWhenHidden && ((underPresented && !fullScreen) || digiaCovered)
        return !inactive && !(hidden && !fullScreen) && !obscured && !mount.suspended
    }

    /// AVKit's full screen began or ended (`MediaPlayerControllerView`). A view SwiftUI reported
    /// gone while it was up, and that has not come back, closes now.
    private func avkitFullScreenChanged(_ fullScreen: Bool) {
        mount.avkitFullScreen = fullScreen
        if !fullScreen, mount.closeAfterFullScreen {
            mount.closeAfterFullScreen = false
            mount.deferredAutoplay = false
            showing.close()
            return
        }
        applyRunState()
    }

    /// A Digia surface the video is not drawn inside covers it (`pausesWhenHidden`).
    private var digiaCovered: Bool {
        video.pausesWhenHidden && coverState.covered(exempt: coverExempt)
    }

    /// Keeps the latest closures, so a parent passing new ones for the same URL is heard. Only a
    /// cause the author can fix is health: network, timeout and 5xx report nothing.
    private func bindCallbacks() {
        showing.onFirstFrame = video.onFirstFrame
        showing.onReady = video.onReady
        showing.onEnded = video.onEnded
        showing.onGiveUp = video.onLost
        showing.onMutedByOther = video.onMutedByOther
        let onFailure = video.onFailure
        let onFailureUnrecoverable = video.onFailureUnrecoverable
        showing.onFailure = { [report] failure in
            let cause: String? = switch failure {
            case .invalidURL: "invalid_url"
            case let .player(cause): mediaFailureCause(videoFailure: cause)
            // A failure kind added in a later engine has no health cause yet.
            @unknown default: nil
            }
            if let cause { report(cause) }
            onFailureUnrecoverable?(cause != nil)
            onFailure?()
        }
    }

    @ViewBuilder
    private func playerView(_ player: DigiaVideoPlayer) -> some View {
        if video.showControls {
            MediaPlayerControllerView(
                player: player.avPlayer, gravity: video.fit.videoGravity,
                onFullScreen: { avkitFullScreenChanged($0) }
            ) { ready in
                layerReady = ready
                if ready { showing.frameShown() }
            }
        } else {
            MediaPlayerLayerView(player: player, gravity: video.fit.videoGravity) { ready in
                layerReady = ready
                if ready { showing.frameShown() }
            }
        }
    }
}

/// A `MediaVideo` node's own bookkeeping, kept by reference so a moment (an appear, a probe, an
/// AVKit delegate call) reads what the one before it wrote, with no redraw.
@MainActor
final class MediaVideoMount: ObservableObject, DigiaVideoPlayerObserver {
    /// Mounted where it could not run with `autoplay` on: the showing was opened paused, and starts
    /// once the view can run (R-28).
    var deferredAutoplay = false
    /// AVKit's native full screen is up (R-27).
    var avkitFullScreen = false
    /// The latest `MediaVideo.suspended` and spec: an `onChange` closure may still see the old
    /// properties.
    var suspended = false
    var spec: VideoShowingSpec?
    /// SwiftUI reported the view gone while AVKit's full screen was up: closed when full screen
    /// ends, unless the view appeared again meanwhile.
    var closeAfterFullScreen = false

    /// The showing was playing the last time the view could run (a hold's pause is not counted).
    var playingWhileRunnable = false
    /// The view went (`onDisappear`) while its video played, the user's play included: it plays
    /// again when the view comes back, whatever `autoplay` says, until the author changes
    /// `autoplay` (R-35B). A user's pause before it went stays (#442).
    var resumePlaying = false

    private weak var observedPlayer: DigiaVideoPlayer?
    private var onURLRejected: (() -> Void)?

    func observeURLPolicy(of player: DigiaVideoPlayer?, onRejected: @escaping () -> Void) {
        observedPlayer?.remove(observer: self)
        observedPlayer = player
        onURLRejected = player == nil ? nil : onRejected
        guard let player else { return }
        player.add(observer: self)
        // A preloaded item can already have failed when the page joins it.
        if mediaURLRejected(player.avPlayer.currentItem?.error) { onRejected() }
    }

    func videoPlayer(_ player: DigiaVideoPlayer, didFail failure: VideoFailure, error: Error?) {
        guard player === observedPlayer, failure == .network,
              mediaURLRejected(error ?? player.avPlayer.currentItem?.error) else { return }
        onURLRejected?()
    }

    /// The spec the showing is given: playing again after the view came back (`resumePlaying`),
    /// and paused while a deferred autoplay waits.
    func effective(_ spec: VideoShowingSpec) -> VideoShowingSpec {
        var out = spec
        if resumePlaying { out.autoplay = true }
        if deferredAutoplay { out.autoplay = false }
        return out
    }
}

/// Tells whether its view can be seen (`MediaHostCoverProbe` reports a screen presented over it): in a window, and not scrolled fully out of the window or out
/// of a clipping ancestor. Checked when an ancestor scroll view scrolls (KVO on `contentOffset`),
/// when the view moves to or from a window, and on its layout; only a change is reported. No timer
/// and no display link.
private struct MediaVisibilityProbe: UIViewRepresentable {
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> MediaVisibilityProbeView {
        let view = MediaVisibilityProbeView()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: MediaVisibilityProbeView, context: Context) {
        view.onChange = onChange
    }
}

final class MediaVisibilityProbeView: UIView {
    var onChange: ((Bool) -> Void)?
    private var reported: Bool?
    private var scrollObservations: [NSKeyValueObservation] = []

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scrollObservations = []
        var ancestor = superview
        while let view = ancestor {
            if let scrollView = view as? UIScrollView {
                scrollObservations.append(scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                    // The host may move its own scroll view off the main thread; this must not trap.
                    Digia.onMain { self?.update() }
                })
            }
            ancestor = view.superview
        }
        update()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        update()
    }

    private func update() {
        let visible = isVisibleInWindow
        guard visible != reported else { return }
        reported = visible
        onChange?(visible)
    }

    /// Some of the view is inside its window and inside every clipping ancestor.
    var isVisibleInWindow: Bool {
        guard let window, !isHidden else { return false }
        var rect = convert(bounds, to: window).intersection(window.bounds)
        var ancestor = superview
        while let view = ancestor, view !== window, !rect.isEmpty {
            if view.isHidden { return false }
            if view.clipsToBounds { rect = rect.intersection(view.convert(view.bounds, to: window)) }
            ancestor = view.superview
        }
        return !rect.isEmpty
    }
}

/// `main`'s native controls (`AVPlayerViewController`, as canvas and nudge video drew them).
/// Reports when the video is ready to display, which is the first frame, and when it is not again.
struct MediaPlayerControllerView: UIViewControllerRepresentable {
    let player: AVPlayer
    let gravity: AVLayerVideoGravity
    /// AVKit's native full screen began (`true`) or ended (`false`), once its transition settled.
    var onFullScreen: (Bool) -> Void = { _ in }
    let onReadyForDisplay: (Bool) -> Void

    /// Hears AVKit's full screen through its delegate: the presented `AVFullScreenViewController`
    /// is the video itself, not a screen over it (R-27).
    @MainActor
    final class Coordinator: NSObject, @preconcurrency AVPlayerViewControllerDelegate {
        var readyObserver: NSKeyValueObservation?
        weak var boundItem: AVPlayerItem?
        var onFullScreen: (Bool) -> Void = { _ in }
        /// AVKit's full screen is up: `onFullScreen(true)` was sent and its `false` is still owed.
        /// Read by `dismantleUIViewController`, which pays it if the view goes first (C-5).
        var inFullScreen = false

        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
        ) {
            inFullScreen = true
            onFullScreen(true)
            coordinator.animate(alongsideTransition: nil) { [weak self] context in
                guard context.isCancelled, let self, self.inFullScreen else { return }
                self.inFullScreen = false
                self.onFullScreen(false)
            }
        }

        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
        ) {
            coordinator.animate(alongsideTransition: nil) { [weak self] context in
                guard !context.isCancelled, let self, self.inFullScreen else { return }
                self.inFullScreen = false
                // Taken now: the coordinator may be gone by the hop, and the `false` must still land.
                let notify = self.onFullScreen
                // A turn later: the inline view's own appear, if it comes back, lands first.
                DispatchQueue.main.async { notify(false) }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.view.backgroundColor = .black
        controller.showsPlaybackControls = true
        controller.delegate = context.coordinator
        updateUIViewController(controller, context: context)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.onFullScreen = onFullScreen
        controller.videoGravity = gravity
        guard controller.player !== player || context.coordinator.boundItem !== player.currentItem else { return }
        context.coordinator.boundItem = player.currentItem
        controller.player = nil
        controller.player = player
        context.coordinator.readyObserver = controller.observe(\.isReadyForDisplay, options: [.initial, .new]) { _, change in
            guard let ready = change.newValue else { return }
            Task { @MainActor in onReadyForDisplay(ready) }
        }
    }

    /// Gone while AVKit's full screen was up (the view dismissed, or the showing lost its player to
    /// eviction or a failure): full screen's end is reported here, as its delegate will not be
    /// heard again. Otherwise `MediaVideoMount.avkitFullScreen` stays `true` and the showing a
    /// disappeared view left open (`closeAfterFullScreen`) never closes, keeping its pool lease and
    /// the playback from the videos below (C-5).
    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        controller.delegate = nil
        coordinator.readyObserver?.invalidate()
        coordinator.readyObserver = nil
        controller.player = nil
        if coordinator.inFullScreen {
            coordinator.inFullScreen = false
            // A turn later, as in `willEnd`: out of SwiftUI's update, and after the view's own
            // disappear, so a view that went sets `closeAfterFullScreen` before this lands.
            let notify = coordinator.onFullScreen
            DispatchQueue.main.async { notify(false) }
        }
    }
}

/// The view's own backing `AVPlayerLayer`, attached to the engine player (`attach(layer:)`, one
/// per view), so the video animates with the view's frame (PIP and floater expand and collapse).
/// Reports when that layer is ready to display, which is this view's first frame, and when it is
/// not again.
private struct MediaPlayerLayerView: UIViewRepresentable {
    /// Weak: a value SwiftUI has not replaced yet (a host out of the window) must not keep a player the pool destroyed.
    weak var player: DigiaVideoPlayer?
    let gravity: AVLayerVideoGravity
    let onReadyForDisplay: (Bool) -> Void

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        if let player { view.apply(player: player, gravity: gravity, onReady: onReadyForDisplay) }
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        guard let player else { return view.detach() }
        view.apply(player: player, gravity: gravity, onReady: onReadyForDisplay)
    }

    static func dismantleUIView(_ view: PlayerLayerView, coordinator: ()) {
        view.detach()
    }
}

final class PlayerLayerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    private var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
    private weak var video: DigiaVideoPlayer?
    private var readyObserver: NSKeyValueObservation?
    private var onReady: ((Bool) -> Void)?

    func apply(player: DigiaVideoPlayer, gravity: AVLayerVideoGravity, onReady: @escaping (Bool) -> Void) {
        guard let playerLayer else { return }
        self.onReady = onReady
        playerLayer.videoGravity = gravity
        guard video !== player || playerLayer.player !== player.avPlayer else { return }
        detach()
        video = player
        // The engine re-attaches its layers when the player is given another item, so
        // readiness, and so the first frame, is the new item's.
        player.attach(layer: playerLayer)
        readyObserver = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            DispatchQueue.main.async { self?.onReady?(ready) }
        }
    }

    func detach() {
        readyObserver?.invalidate()
        readyObserver = nil
        playerLayer?.player = nil
        video = nil
    }
}

/// Test-only fault seam (the YAML driver's `failVideo`): every playing `MediaVideo` hears a kind on
/// `fail` and breaks as its player would report it. Nothing in the SDK sends on it.
enum MediaVideoTestFaults {
    enum Kind { case decode, network, decoderBusy }
    @MainActor static let fail = PassthroughSubject<Kind, Never>()
}
