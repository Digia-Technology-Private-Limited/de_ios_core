import AVFoundation
internal import Lottie
internal import SDWebImageSwiftUI
import Foundation
import Combine
import UIKit
internal import DigiaVideoEngine

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

// Ported from Flutter's `pip_orchestrator.dart` / Android's `FloaterOrchestrator.kt` —
// method names and semantics mirror both 1:1 so all three SDKs stay in parity. Owns
// the active floater — at most one at a time — and, critically, its media lease.
//
// **Why the lease lives here and not only in the view.** The floater grows from a small
// corner window into full screen, and the window shows only once its media is ready. So
// the orchestrator borrows the showing's player from the pool (`floaterVideoPlayerKey`,
// an on-screen borrow) before the window shows, warms it, and the window's `MediaVideo`
// borrows the same key and joins that held player. The view subtree may redraw or even
// remount freely while the player is created once and given back once — the "never
// re-parented" rule the whole design rests on — and a remount keeps its playhead (N2).
// No player is built here: the pool builds them, in `internal/media`.
//
// This orchestrator deliberately does **not** take a display lock while collapsed: a
// floater can sit on a screen for minutes, and blocking every other campaign for
// that long is not acceptable. It behaves modally only while expanded (enforced by
// the caller, not this class — see `SurfaceRule`).

enum FloaterSurface: Equatable {
    case collapsed, expanded
}

/// Why a floater ended. Extends the shared dismiss vocabulary with the reasons only a
/// screen-scoped floating surface can have. The iOS SDK has no existing
/// `DismissReason` enum to conform to (nudge/guide/survey all dismiss with no reason
/// parameter) — this is net-new, matching Android's/Flutter's `FloaterDismissReason`.
enum FloaterDismissReason: Equatable {
    case userClose
    /// The user took an action from the expanded content. Distinct from `.userClose`:
    /// one is "get this off my screen", the other is the campaign doing its job.
    case ctaTaken
    case screenExit
    case autoTimeout
    case mediaEnd
    case invalidated
    case sessionEnd
    case superseded
    case hostTeardown
    /// The campaign ran to its authored end without a user close — a gamification
    /// floating entry hidden by the after-close state check. Never fires the
    /// user-close hook.
    case completed

    var wire: String {
        switch self {
        case .userClose: return "user_close"
        case .ctaTaken: return "cta_taken"
        case .screenExit: return "screen_exit"
        case .autoTimeout: return "auto_timeout"
        case .mediaEnd: return "media_end"
        case .invalidated: return "invalidated"
        case .sessionEnd: return "session_end"
        case .superseded: return "superseded"
        case .hostTeardown: return "host_teardown"
        case .completed: return "completed"
        }
    }

    /// The floater's own vocabulary mapped onto the one three runtimes share.
    ///
    /// Two vocabularies on purpose: ``wire`` stays as specific as Digia
    /// analytics needs, ``DismissReason`` is what a CEP plugin and the shared
    /// backend enum understand. The mapping loses granularity, never accuracy,
    /// and never on the analytics side.
    var presentationReason: DismissReason {
        switch self {
        case .userClose: return .userClose
        case .ctaTaken: return .ctaAction
        case .screenExit: return .screenExit
        case .autoTimeout: return .autoTimeout
        case .mediaEnd: return .completed
        case .invalidated, .hostTeardown: return .cancelled
        // A session that ended under a floater is a timeout by another name:
        // nothing closed it, its time simply ran out. (Dead today — no caller
        // emits `.sessionEnd` — unified with Android/Flutter regardless.)
        case .sessionEnd: return .autoTimeout
        case .superseded: return .superseded
        case .completed: return .completed
        }
    }

    /// Whether the showing reached its authored end: only a media end
    /// completes. Mirrors Android's `FloaterDismissReason.completed` and
    /// Flutter's `PipDismissReason.completed` — the CEP hears `completed`
    /// with `completed: true`, and dashboards read the completed flag.
    var completed: Bool { self == .mediaEnd }
}

struct FloaterMetrics: Equatable {
    let moves: Int
    let expands: Int
    let engagedMs: Int64
    let lastPosition: String
}

/// A drag position as a fraction of the free space in each axis (0 = left/top,
/// 1 = right/bottom).
struct FloaterFraction: Equatable {
    var x: CGFloat
    var y: CGFloat

    func clamped() -> FloaterFraction {
        FloaterFraction(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }
}

/// The floater currently on screen.
struct ActiveFloaterState: Equatable {
    let campaign: CampaignModel
    let payload: CEPTriggerPayload
    let token: Int64
    let startedAtMs: Int64
    /// The screen the floater was shown on. Leaving it ends the campaign, so the name
    /// is captured at start rather than read live. `nil` means the floater opened
    /// before any screen was ever set, and is therefore not screen-scoped.
    let screenName: String?

    /// Captured from `campaign` at `start()`, which returns `false` unless the
    /// config is present — the state therefore never holds a campaign without
    /// one, and reading it needs no force unwrap.
    let config: FloaterConfig

    /// Dashboard defaults layered with the CEP trigger's values, resolved once at
    /// start. Every `{{ token }}` in the content — and in the media URL — reads
    /// through this.
    var variableContext: VariableContext {
        buildVariableContext(schemas: config.variableSchemas, cepVars: payload.variables)
    }

    /// The media URL with variables resolved — per-user media is an authored
    /// feature, so the raw config value must never reach the player.
    var resolvedMediaUrl: String { interpolate(config.media.url, context: variableContext) }
}

@MainActor
final class FloaterOrchestrator: ObservableObject {
    @Published private(set) var state: ActiveFloaterState?
    @Published private(set) var surface: FloaterSurface = .collapsed
    @Published private(set) var dragFraction: FloaterFraction?
    @Published private(set) var muted = true
    /// `true` between `start` and the media being ready to paint — see `markVisible`.
    @Published private(set) var awaitingMedia = false
    /// `true` once dismissal has begun but the exit animation is still running. The
    /// view keeps rendering through this so the window can animate out; every other
    /// caller should treat the floater as gone (see `isShowing`).
    @Published private(set) var closing = false
    /// Mirrors the player's actual playing state, for the play/pause chrome button.
    @Published private(set) var isPlaying = false
    /// The floater's current on-screen frame in `.global` coordinate space, kept in
    /// sync by `FloaterSessionView` — `nil` whenever nothing is showing. Exposed via
    /// `Digia.floaterActiveRect` so an RN/UIKit host's `hitTest` can tell a touch on
    /// the (small, draggable-anywhere) collapsed window apart from empty SwiftUI
    /// space elsewhere, the same reason `DigiaDebugOverlayController.badgeFrame`
    /// exists for the debug bubble — see that type's doc for why a UIView's own
    /// `hitTest` can't distinguish the two on its own (SwiftUI is backed by a single
    /// hosting `UIView`). Not `private(set)`: the view is the writer here, same as
    /// `badgeFrame`.
    @Published var activeRect: CGRect?

    /// The showing's leased player (the one the window's `MediaVideo` joins), for the
    /// play/pause chrome, the progress bar and lifecycle pauses. `nil` for other kinds.
    private(set) var player: DigiaVideoPlayer?
    /// The pool and key `player` is held under, given back on every teardown path.
    private var lease: (pool: VideoPlayerPool, key: String)?
    /// Hears the pool take `lease`'s player (another video's decoder busy, option C).
    private var evictionObserver: UUID?
    /// Where the video was held when another video took its player; set until it is shown again.
    private var lostVideo: (pool: VideoPlayerPool, key: String, url: URL)?
    /// Bumped when a video whose player was taken is shown again: the window's `MediaVideo`
    /// borrows again then (`showAgain`).
    @Published private(set) var videoShowAgain = 0
    /// Whether the window's video means to play: the content's autoplay, then the play/pause
    /// control. The window's `MediaVideo` gets it as `autoplay`, so a pause or play goes through
    /// its `VideoShowing` and the pool's `PlaybackOwner` (Scenario 3B): a pause lets the video it
    /// preempted (an inline canvas) resume, a play takes the playback back.
    @Published private(set) var videoPlayRequested = true
    /// The image `preloadImage` decoded, drawn by the window on its first frame. A second
    /// load through `WebImage` showed its black placeholder and could drop the update that
    /// swaps the image in, leaving the window black. `nil` for every other kind, and for an
    /// SVG or animated image, which `WebImage` still loads so it renders and animates.
    @Published private(set) var preloadedImage: UIImage?
    private(set) var lottieSource: LottieAnimationSource?

    /// `true` while another campaign or a host modal covers the window. Playback
    /// pauses and visible-time accounting stops, but the floater is
    /// not dismissed. Driven by `SDKInstance.syncFloatersObscured`.
    ///
    /// The cover always holds the window's video (Scenario 3A, AV-16), whatever
    /// `pauseWhenObscured` says: one that arrives over a showing, and one already up when the
    /// showing started (C-1), so a PiP started under a cover starts paused and plays once the
    /// cover leaves, unless the user paused it (#442).
    private var obscured = false
    /// Whether the app is active (`setAppForegrounded`): resigned, backgrounded or back in the
    /// foreground but not yet active all hold the video. App state, not the showing's, so it is
    /// kept across showings: a PiP that starts while the app is inactive starts held.
    private var appActive = true
    /// Whether the window's video is held paused: a cover holds it (`obscured`), or the app is
    /// not active (R-03, R-26). The window's `MediaVideo` gets it as `suspended`, so the hold goes
    /// through its `VideoShowing` (`setAppActive`), never the player: the showing keeps its play intent and its
    /// place in the pool's `PlaybackOwner`, plays again when the hold ends only if it meant to
    /// play (a user's pause stays, #442), and a showing that mounts held never takes the playback
    /// from the video on screen (R-26C). Both holds are separate, so a cover leaving while the app
    /// is in the background (or only back in the foreground, still inactive) plays nothing.
    @Published private(set) var videoHeld = false
    private var mediaEnded = false
    private var tokenCounter: Int64 = 0
    private var moveCount = 0
    private var expandCount = 0
    private var expandedMs: Int64 = 0
    private var expandedStartedAtMs: Int64?
    /// Whether full screen was ever on screen — including a campaign that opened
    /// there. Distinct from `expandCount`, which counts only *user* expansions and so
    /// is 0 for a `startExpanded` showing.
    private var everExpanded = false
    private var completed = false
    /// The showing whose window a renderer has drawn — see `markDrawn`.
    private var drawnToken: Int64?

    private var autoDismissTask: Task<Void, Never>?
    private var exitTask: Task<Void, Never>?
    private var mediaReadyTask: Task<Void, Never>?
    /// Test seam: how the auto-dismiss waits out its delay, in nanoseconds.
    /// `nil` (always, in a shipped app) sleeps on the real clock. Tests set a
    /// fake clock so they can move time and fire the timer instantly, like
    /// `DigiaOverlayController.autoDismissSleepForTesting`.
    static var autoDismissSleepForTesting: ((UInt64) async throws -> Void)?
    private(set) var lastStartFailureReason: String?
    /// `true` when the last start failed only because a floater already shows.
    private(set) var lastStartFailedBusy = false
    private var statusObservation: NSKeyValueObservation?
    /// `addObserver(forName:object:queue:using:)` returns an opaque token that is
    /// *not* removable via `removeObserver(self, ...)` — that selector-based overload
    /// only matches observers registered the old way. The token itself must be
    /// stored and passed back to `removeObserver(_:)`, matching `NudgeVideoView`'s
    /// identical `loopObserver` pattern.
    private var endTimeObserverToken: NSObjectProtocol?

    var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) } // trap-safe: wall clock (~1.7e12) is far below Int64.max.

    private static let mediaTimeoutMs: Int64 = 10_000

    private let onDismissed: (ActiveFloaterState, FloaterDismissReason, FloaterMetrics, Bool) -> Void
    private let onCompleted: (ActiveFloaterState) -> Void
    private let onStepViewed: (ActiveFloaterState) -> Void
    private let onStepDismissed: (ActiveFloaterState) -> Void
    private let onVisible: (ActiveFloaterState) -> Void

    init(
        onDismissed: @escaping (ActiveFloaterState, FloaterDismissReason, FloaterMetrics, Bool) -> Void,
        onCompleted: @escaping (ActiveFloaterState) -> Void,
        onStepViewed: @escaping (ActiveFloaterState) -> Void,
        onStepDismissed: @escaping (ActiveFloaterState) -> Void,
        onVisible: @escaping (ActiveFloaterState) -> Void
    ) {
        self.onDismissed = onDismissed
        self.onCompleted = onCompleted
        self.onStepViewed = onStepViewed
        self.onStepDismissed = onStepDismissed
        self.onVisible = onVisible
    }

    /// Whether a floater is live. `false` the moment dismissal starts, even though
    /// `state` lingers for the exit animation. Callers asking this want "is a
    /// campaign running", and a window fading out is not — only the view cares about
    /// the difference.
    var isShowing: Bool { state != nil && !closing }

    /// Starts a floater. Returns `false` when preconditions fail or one is already
    /// showing — one at a time, like survey.
    @discardableResult
    func start(_ campaign: CampaignModel, payload: CEPTriggerPayload, screenName: String?) -> Bool {
        lastStartFailureReason = nil
        lastStartFailedBusy = false
        guard campaign.campaignType == "floater", let floaterConfig = campaign.floaterConfig else {
            lastStartFailureReason = "campaign is not a parsed floater"
            return false
        }
        // A floater still animating out has already ended. Cut its exit short rather
        // than refusing the new campaign — otherwise a trigger landing inside that
        // window would be dropped for a reason no one could see.
        if closing { finishDismiss() }
        if state != nil {
            lastStartFailureReason = "another floater is active"
            lastStartFailedBusy = true
            return false
        }

        reportMissingVariables(floaterConfig.variableSchemas, payload: payload)
        tokenCounter += 1
        let nowMs = now()
        let active = ActiveFloaterState(
            campaign: campaign, payload: payload, token: tokenCounter,
            startedAtMs: nowMs, screenName: screenName, config: floaterConfig
        )
        let startsExpanded = active.config.behavior.startExpanded
        state = active
        surface = startsExpanded ? .expanded : .collapsed
        dragFraction = nil
        muted = active.config.media.startMuted
        videoPlayRequested = active.config.media.autoplay
        // A cover already up holds the video from its first frame (R-26C, AV-16): unconditionally,
        // like a cover that arrives later (C-1).
        obscured = isObscuredAtStart()
        refreshVideoHeld()
        closing = false
        mediaEnded = false
        moveCount = 0
        // A campaign that opens full screen did not have the user expand it, so the
        // count starts at zero either way.
        expandCount = 0
        expandedMs = 0
        // A start-expanded showing only counts after its media is visible. Until then a
        // dismissal is an abandoned load, not a completed showing.
        expandedStartedAtMs = nil
        everExpanded = false
        completed = false
        // Assume we wait; prepareMedia releases it as soon as the media is ready, or
        // immediately when there is nothing to load. Set beforehand so a
        // synchronously-resolving provider (a test factory) cannot be overwritten
        // back to false afterwards.
        awaitingMedia = true
        prepareMedia(active)
        if state?.token == active.token { return true }
        // prepareMedia abandoned synchronously for an unusable URL. That path
        // already ended the showing through the dismissal callback, which
        // settled dropped/cancelled — the campaign was accepted and ended at
        // once, so return acceptance and let that verdict stand rather than
        // covering it with invalid_config (#245). `abandonMedia` is the only
        // synchronous path that clears `state`, so a set failure reason means
        // it ran.
        if lastStartFailureReason != nil { return true }
        // No terminal event ran: refusing is the only honest answer, or the
        // CEP would hold its slot for a campaign that never ends.
        lastStartFailureReason = "media was abandoned synchronously"
        return false
    }

    /// The media is ready to paint. Idempotent — only the first call counts. `token`
    /// identifies the showing that requested the load; a slow response arriving
    /// after its campaign ended would otherwise reveal whichever floater is on
    /// screen now, before *its* media was ready.
    ///
    /// Media being ready only lets the window draw (`awaitingMedia` false). The
    /// impression waits for `markDrawn`, from the renderer itself (SR62), so a
    /// PiP no host draws records nothing and stays under the acceptance watchdog.
    func markVisible(token: Int64) {
        guard state?.token == token else { return }
        mediaReadyTask?.cancel()
        mediaReadyTask = nil
        guard awaitingMedia else { return }
        awaitingMedia = false
    }

    /// The renderer drew the window for `token`. Idempotent — only the first
    /// call per showing counts.
    func markDrawn(token: Int64) {
        guard let active = state, active.token == token, !awaitingMedia, !closing,
              drawnToken != token
        else { return }
        drawnToken = token
        let drawnExpanded = surface == .expanded
        if drawnExpanded {
            everExpanded = true
            expandedStartedAtMs = expandedStartedAtMs ?? now()
        }
        restartAutoDismiss()
        onVisible(active)
        // A `startExpanded` showing never goes through `expand()`, yet its full screen is on
        // view from this frame. Report the step here, after the impression, so a later
        // collapse's step-dismissed has a step-viewed to pair with. `expandCount` stays 0: the
        // user did not expand it.
        if drawnExpanded { onStepViewed(active) }
    }

    /// The media could not be loaded, so the campaign never runs. There is nothing to
    /// degrade to: the media *is* the floater, and a bordered empty box floating over
    /// the host app is worse for the user than no campaign at all. Teardown is
    /// silent — the window never painted, so there was no impression or frequency
    /// cost. The CEP slot is released through the dismissal callback without Digia analytics.
    /// `cause` is set only for a known content fault (4xx, invalid URL, decode); it reports to health.
    func abandonMedia(token: Int64, reason: String, cause: String? = nil) {
        guard let active = state, active.token == token, awaitingMedia else { return }
        log.e(
            "Dropped — media could not be loaded (reason=\(reason))",
            campaign: active.campaign.campaignKey
        )
        if let cause {
            MediaServices.current.reportHealth(active.campaign.campaignKey, active.config.media.kind.healthKind, cause)
        }
        lastStartFailureReason = "media could not be loaded: \(reason)"
        onDismissed(active, .mediaEnd, metricsSnapshot(), false)
        finishDismiss()
    }

    /// Loads the campaign's media, revealing the window only once there is something
    /// to draw. Every kind waits — the empty-box-then-pop problem is not video's
    /// alone; a remote image or Lottie arrives just as late.
    private func prepareMedia(_ active: ActiveFloaterState) {
        let config = active.config
        let token = active.token
        let url = active.resolvedMediaUrl.trimmingCharacters(in: .whitespacesAndNewlines)

        // A URL the wrappers cannot fetch (blank, an unresolved `{{ token }}`, no scheme). With no
        // poster to fall back to there is nothing this campaign could show, so drop
        // it rather than float an empty frame.
        if mediaUsableURL(url) == nil {
            abandonMedia(token: token, reason: "no usable media url", cause: "invalid_url")
            return
        }

        mediaReadyTask = Task { [weak self] in
            // trap-safe: `mediaTimeoutMs` is the 10_000 constant — far below overflow.
            try? await Task.sleep(nanoseconds: UInt64(Self.mediaTimeoutMs) * 1_000_000)
            guard !Task.isCancelled else { return }
            self?.abandonMedia(token: token, reason: "timed out")
        }

        switch config.media.kind {
        case .video: preparePlayer(active, url: url, token: token)
        case .lottie: preloadLottie(url: url, token: token)
        case .image, .gif: preloadImage(url: url, token: token)
        }
    }

    private func preparePlayer(_ active: ActiveFloaterState, url: String, token: Int64) {
        guard let parsed = mediaUsableURL(url) else {
            abandonMedia(token: token, reason: "invalid media url", cause: "invalid_url")
            return
        }
        let config = active.config
        let pool = MediaServices.current.videoPool
        let key = floaterVideoPlayerKey(active)
        // On screen: a full pool makes an extra player rather than refuse, and there is no live
        // player ceiling.
        let p = pool.borrow(key: key, url: parsed, priority: .onScreen)
        lease = (pool, key)
        observeLoss(pool: pool, key: key, url: parsed)
        // The starting spec for the warm-up. Once the window shows, its `MediaVideo` owns mute,
        // volume and loop; this orchestrator never writes them again.
        // The volume first: setting it clears a mute.
        p.setVolume(config.media.volume)
        p.setMuted(muted)
        player = p

        // Attach the observer BEFORE anything else can race it — mirrors
        // NudgeVideoView's identical comment on the same ordering. KVO fires on an
        // arbitrary AVFoundation-owned thread, never guaranteed main, so every
        // mutation of this @MainActor-isolated orchestrator must hop explicitly.
        // Only the initial load is handled here (OD-4): `abandonMedia` acts only while
        // the window is still waiting, and a failure after it shows is `MediaVideo`'s.
        replacedForBusy = false
        observeStatus(of: p.avPlayer.currentItem, config: config, token: token, pool: pool, key: key)

        // A looping video starts over inside `MediaVideo`; only a video that ends is the
        // orchestrator's business (`onMediaEnd`).
        if !config.media.loop { observeEnd(of: p.avPlayer.currentItem, token: token) }

        observeRate(of: p)
    }

    private func observeRate(of player: DigiaVideoPlayer) {
        playingCancellables.removeAll()
        // `timeControlStatus`, not `rate`: a player waiting for data (rate 0) still means to
        // play, so the play/pause chrome must not flip to "paused" during a stall.
        player.avPlayer.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in self?.isPlaying = status != .paused }
            .store(in: &playingCancellables)
    }

    private func observeLoss(pool: VideoPlayerPool, key: String, url: URL) {
        if let evictionObserver { pool.removeEvictionObserver(evictionObserver, for: key) }
        evictionObserver = pool.observeEviction(of: key) { [weak self] in
            self?.videoLost(pool: pool, key: key, url: url)
        }
    }

    /// Another video took the player (decoder busy, option C), or memory pressure did: the
    /// window stays on its still and nothing is retried by itself; a tap, expand or play shows it
    /// again (`showVideoAgainIfLost`). The pool already ended the hold, so there is nothing to give back.
    private func videoLost(pool: VideoPlayerPool, key: String, url: URL) {
        if let evictionObserver { pool.removeEvictionObserver(evictionObserver, for: key) }
        evictionObserver = nil
        guard state != nil, lease?.key == key else { return }
        log.d("Video player taken from the floater (key=\(key))", campaign: state?.campaign.campaignKey)
        lease = nil
        player = nil
        playingCancellables.removeAll()
        isPlaying = false
        lostVideo = (pool, key, url)
    }

    /// A tap, expand or play on a window whose player another video took: borrows again under the
    /// same key, so it resumes at its kept playhead (decision 2a), and tells the window's
    /// `MediaVideo` to borrow too. A decoder busy then is the `MediaVideo`'s (one replacement per
    /// grant); with nothing to take it stays on its still until the next tap.
    func showVideoAgainIfLost() {
        guard let lost = lostVideo, let active = state, !closing, !awaitingMedia else { return }
        lostVideo = nil
        let p = lost.pool.borrow(key: lost.key, url: lost.url, priority: .onScreen)
        lease = (lost.pool, lost.key)
        player = p
        observeLoss(pool: lost.pool, key: lost.key, url: lost.url)
        if !active.config.media.loop { observeEnd(of: p.avPlayer.currentItem, token: active.token) }
        observeRate(of: p)
        videoPlayRequested = true
        videoShowAgain += 1
    }

    private func observeEnd(of item: AVPlayerItem?, token: Int64) {
        if let endTimeObserverToken { NotificationCenter.default.removeObserver(endTimeObserverToken) }
        endTimeObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {  // trap-safe: observer on queue .main
                self?.onVideoEnded(token: token)
            }
        }
    }

    /// The player's item failed with decoder busy and nothing was replaced yet for this showing.
    private var replacedForBusy = false

    /// Watches the initial load of `item`. A decoder-busy failure takes another video's player once
    /// (the pool's `replaceForDecoderBusy`, default prop) and watches the player's new item; with
    /// nothing to take, or busy again, the media is abandoned as for any failure.
    private func observeStatus(
        of item: AVPlayerItem?, config: FloaterConfig, token: Int64, pool: VideoPlayerPool, key: String
    ) {
        statusObservation?.invalidate()
        statusObservation = nil
        guard let item else { return }
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.state?.token == token else { return }
                switch item.status {
                case .readyToPlay:
                    // Only reveals the window. Its `MediaVideo` plays the video (autoplay, through
                    // its `VideoShowing` and the pool's `PlaybackOwner`), and holds it while a cover
                    // is up or the app is inactive (`videoHeld`): a direct play here started a PiP
                    // under a cover, or with the app inactive, and took no playback (R-26C).
                    self.markVisible(token: token)
                case .failed:
                    let failure = videoFailure(of: item)
                    if failure == .decoderBusy, !self.replacedForBusy {
                        self.replacedForBusy = true
                        if let fresh = pool.replaceForDecoderBusy(key: key, priority: .onScreen, replace: true) {
                            // A new item resets the player to full volume, unmuted: put the
                            // showing's level and mute back, or a muted PIP plays out loud.
                            // The volume first: setting it clears a mute.
                            fresh.setVolume(config.media.volume)
                            fresh.setMuted(self.muted)
                            if !config.media.loop { self.observeEnd(of: fresh.avPlayer.currentItem, token: token) }
                            self.observeStatus(of: fresh.avPlayer.currentItem, config: config, token: token, pool: pool, key: key)
                            return
                        }
                    }
                    self.abandonMedia(
                        token: token, reason: "video failed to load",
                        cause: mediaFailureCause(videoFailure: failure)
                    )
                default:
                    break
                }
            }
        }
    }

    /// Gives the showing's player back to the pool. Both teardown paths run here.
    private func releaseLease() {
        if let lease, let evictionObserver { lease.pool.removeEvictionObserver(evictionObserver, for: lease.key) }
        evictionObserver = nil
        lostVideo = nil
        if let lease, let player { lease.pool.giveBack(key: lease.key, player: player, priority: .onScreen) }
        lease = nil
    }

    /// The window's video lost its player (`MediaVideo.onLost`: its decoder was busy, or the pool
    /// took the player): the window is on its still. The orchestrator's own hold is given back as
    /// when the pool takes it (`videoLost`), so nothing plays the player out of sight, and the
    /// play control shows the video again (`showVideoAgainIfLost`) instead of pausing a player no
    /// one shows (R-05).
    func windowVideoLost() {
        guard let active = state, !closing, lostVideo == nil, let lease, let player,
              let url = mediaUsableURL(active.resolvedMediaUrl.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return }
        log.d("Window video lost its player (key=\(lease.key))", campaign: active.campaign.campaignKey)
        if let evictionObserver { lease.pool.removeEvictionObserver(evictionObserver, for: lease.key) }
        evictionObserver = nil
        playingCancellables.removeAll()
        lease.pool.giveBack(key: lease.key, player: player, priority: .onScreen)
        self.lease = nil
        self.player = nil
        isPlaying = false
        lostVideo = (lease.pool, lease.key, url)
    }

    private var playingCancellables = Set<AnyCancellable>()

    private func preloadImage(url: String, token: Int64) {
        DigiaImagePipeline.configureIfNeeded()
        guard let parsed = URL(string: url) else {
            abandonMedia(token: token, reason: "invalid media url", cause: "invalid_url")
            return
        }
        // Through the SDK's own image manager, with the options the window's `MediaImage` loads
        // with, so the picture is in the cache that wrapper reads from its first frame instead of
        // being fetched a second time. The window is revealed once this has decoded it.
        DigiaImagePipeline.imageManager.loadImage(
            with: parsed, options: MediaImage.loadOptions, context: MediaImage.loadContext, progress: nil
        ) { [weak self] image, _, error, _, _, _ in
            let decoded = image != nil
            let cause = error.flatMap { mediaFailureCause(imageError: $0) }
            Task { @MainActor in
                guard let self, self.state?.token == token else { return }
                if decoded {
                    self.markVisible(token: token)
                } else {
                    self.abandonMedia(token: token, reason: "image failed to load", cause: cause)
                }
            }
        }
    }

    private func preloadLottie(url: String, token: Int64) {
        guard let parsed = URL(string: url) else {
            abandonMedia(token: token, reason: "invalid media url", cause: "invalid_url")
            return
        }
        Task { [weak self] in
            let loaded = await MediaServices.current.loadLottie(parsed)
            guard let self, self.state?.token == token else { return }
            if let source = loaded.source {
                self.lottieSource = source
                self.markVisible(token: token)
            } else {
                self.abandonMedia(token: token, reason: "lottie failed to load", cause: loaded.failureCause)
            }
        }
    }

    /// Watches for playback reaching the end so `onMediaEnd` can act on it. `loop`
    /// media never reaches this (its own end-of-item observer just seeks back to
    /// zero) — which is also why `stopOn: experienceCompleted` fires on the first
    /// loop and not on every one.
    private func onVideoEnded(token: Int64) {
        guard let active = state, active.token == token, !mediaEnded else { return }
        mediaEnded = true
        // Non-looping media reaching its end completes the showing unconditionally —
        // even one that was never expanded. This mirrors an explicitly
        // flagged-but-unresolved product question already logged in
        // `ai_docs/pip-campaign-design.md` §5.4; ported as-is rather than "fixed"
        // independently here, since it is a product decision, not an iOS bug.
        complete()
        switch active.config.behavior.onMediaEnd {
        case .dismiss: dismiss(.mediaEnd)
        case .collapse: collapse()
        case .keepLastFrame, .loop: break
        }
    }

    /// (Re)arms the collapsed-state timeout. Called on start and on collapse;
    /// cancelled on expand and on dismiss.
    private func restartAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        guard let afterMs = state?.config.behavior.autoDismissAfterMs, surface != .expanded else { return }
        autoDismissTask = Task { [weak self] in
            // Audit P0-08/C-3: saturating — never UInt64(x) * 1e6 by hand.
            do {
                if let sleep = Self.autoDismissSleepForTesting {
                    try await sleep(DigiaSafe.nanoseconds(ms: afterMs))
                } else {
                    try await Task.sleep(nanoseconds: DigiaSafe.nanoseconds(ms: afterMs))
                }
            } catch { return }
            guard !Task.isCancelled, ShieldPoint.pass(.floater, .timer, self?.state?.payload) else { return }
            self?.dismiss(.autoTimeout)
        }
    }

    /// Whether something covers the window right now (`SDKInstance.syncFloatersObscured`'s rule),
    /// read once as a showing starts. Set by `SDKInstance`.
    var isObscuredAtStart: () -> Bool = { false }

    /// Whether a nudge, survey or guide is on screen. A collapsed window can sit
    /// under one (surface rule) but must not open over it. Set by `SDKInstance`.
    var isCoveredByBlockingCampaign: () -> Bool = { false }

    func expand() {
        guard let active = state, !closing, surface != .expanded,
              !isCoveredByBlockingCampaign(),
              ShieldPoint.pass(.floater, .callback, active.payload)
        else { return }
        showVideoAgainIfLost()
        surface = .expanded
        expandCount += 1
        everExpanded = true
        expandedStartedAtMs = now()
        // The auto-dismiss timeout is a collapsed-state affordance: someone who
        // opened full screen is watching, and closing it under them would be rude.
        restartAutoDismiss()
        if active.config.expanded.unmuteOnExpand { setMuted(false) }
        onStepViewed(active)
    }

    func collapse() {
        guard let active = state, !closing, surface != .collapsed else { return }
        accumulateExpandedMs()
        surface = .collapsed
        restartAutoDismiss()
        onStepDismissed(active)
    }

    /// Flips the showing's mute state. The window's `MediaVideo` applies it to the player
    /// (mute and volume are the content's, T9).
    func setMuted(_ value: Bool) {
        guard state != nil, muted != value else { return }
        muted = value
    }

    /// Play/pause, for the optional playback-controls chrome button. No-op for
    /// non-playable media (image/GIF have no `player` to toggle).
    func togglePlayback() {
        if lostVideo != nil {
            showVideoAgainIfLost()
            return
        }
        guard let player else { return }
        // Through the window's `MediaVideo`, never the player directly: a direct pause kept the
        // playback (the inline video it preempted stayed paused) and a direct play took none (two
        // Digia videos played at once).
        if player.avPlayer.timeControlStatus != .paused {
            videoPlayRequested = false
        } else {
            videoPlayRequested = true
            // A user's play (`userPlay`): also takes the playback back from a later video.
            videoShowAgain += 1
        }
    }

    /// Records where the user left the window. Called once per drag release, not per
    /// pointer move.
    func moveTo(_ fraction: FloaterFraction) {
        guard state != nil else { return }
        dragFraction = fraction.clamped()
        moveCount += 1
    }

    /// Marks the window covered by another campaign or a host modal. Playback pauses
    /// unconditionally (Scenario 3A, matching Flutter and Android): a video must never
    /// keep playing under something the user is looking at, whatever
    /// `pauseWhenObscured` says. A video that was playing plays again when the cover
    /// leaves; one the user had paused stays paused (#442). The campaign lives.
    ///
    /// The pause is the window's `MediaVideo`'s (`videoHeld`): its `VideoShowing` keeps meaning to
    /// play and keeps its place in the pool's `PlaybackOwner`, so a video that started over the
    /// cover (a story page) and then ended hands the playback back to the PiP, not to the inline
    /// video below it, and the cover leaving never plays both (R-03).
    func setObscured(_ value: Bool) {
        guard state != nil, !closing, obscured != value else { return }
        obscured = value
        if surface == .expanded {
            if value {
                accumulateExpandedMs()
            } else if appActive {
                expandedStartedAtMs = expandedStartedAtMs ?? now()
            }
        }
        refreshVideoHeld()
    }

    /// Pause/resume across app lifecycle. Never restarts from zero. `false` on resign active and
    /// on entering the background; `true` only once the app is active again
    /// (`didBecomeActiveNotification`), never on `willEnterForeground`, where the app is still
    /// inactive (R-26B). A cover still up keeps the video held (R-26A).
    func setAppForegrounded(_ foregrounded: Bool) {
        guard appActive != foregrounded else { return }
        appActive = foregrounded
        if state != nil, !closing, surface == .expanded {
            if !foregrounded {
                accumulateExpandedMs()
            } else if !obscured {
                expandedStartedAtMs = expandedStartedAtMs ?? now()
            }
        }
        refreshVideoHeld()
    }

    private func refreshVideoHeld() {
        let held = obscured || !appActive
        if videoHeld != held { videoHeld = held }
    }

    /// The corner the window is resting in, for the `last_position` property.
    /// Derived from the drag fraction rather than tracked separately, so the
    /// reported corner can never disagree with where the window actually is.
    func restingCorner() -> FloaterCorner {
        guard let config = state?.config else { return .bottomRight }
        guard let drag = dragFraction else { return config.collapsed.position }
        let right = drag.x >= 0.5
        let bottom = drag.y >= 0.5
        switch (bottom, right) {
        case (true, true): return .bottomRight
        case (true, false): return .bottomLeft
        case (false, true): return .topRight
        case (false, false): return .topLeft
        }
    }

    /// Ends the floater and releases the player. Idempotent. When the campaign has
    /// an exit animation, the state is kept alive for its duration so the window can
    /// animate out — `closing` is `true` throughout, and every mutator above is a
    /// no-op during it. Teardown then runs exactly as it does in the instant path.
    func dismiss(_ reason: FloaterDismissReason) {
        guard let active = state, !closing else { return }

        autoDismissTask?.cancel()
        autoDismissTask = nil
        // Closes out any open expanded span first, so `engagedMs` is whole when the
        // snapshot below reads it.
        accumulateExpandedMs()

        // Reaching full screen counts as completing: the user saw the content, which
        // is as much as a floater asks for. Evaluated HERE and nowhere else, so a
        // showing completes exactly once, at its end — a CTA tap does not complete
        // mid-showing and retire the campaign while it is still on screen.
        //
        // Keyed on `everExpanded` rather than `expandCount` so a campaign that opened
        // full screen still completes; the user never expanded it, but they saw
        // exactly the same thing.
        //
        // Completed is emitted before Dismissed so the terminal event stays last in
        // the stream.
        if everExpanded { complete() }

        // A showing that never painted reports no Digia analytics — no Viewed or
        // Dismissed. The CEP slot is released separately so an accepted campaign
        // cannot strand the queue.
        onDismissed(active, reason, metricsSnapshot(), drawnToken == active.token)

        let exit = active.config.collapsed.exitAnimation
        // Full screen fills the display, so animating it "out" to nothing looks like
        // a glitch — only the small window gets an exit.
        let animates = exit.type != .none && surface == .collapsed && !obscured && !Self.disableExitAnimationForTesting
        guard animates else {
            finishDismiss()
            return
        }

        closing = true
        // Paused at once, as the dismissal begins (W8-02): the showing is over, so this teardown
        // pause is no hold to resume from. And through the window's `MediaVideo`, as a pause from
        // the control, so the video it preempted resumes now, not once the window has animated out.
        player?.pause()
        videoPlayRequested = false
        exitTask = Task { [weak self] in
            // Audit P1-05/C-3: saturating — negatives clamp to 0, overflow to .max.
            try? await Task.sleep(nanoseconds: DigiaSafe.nanoseconds(ms: exit.durationMs))
            guard !Task.isCancelled else { return }
            self?.finishDismiss()
        }
    }

    /// Test-only: skip exit/expand animation sleeps so tests don't wait on wall-clock transitions.
    static var disableExitAnimationForTesting = false

    private func finishDismiss() {
        exitTask?.cancel()
        exitTask = nil
        autoDismissTask?.cancel()
        autoDismissTask = nil
        // A floater dismissed before its first frame (screen exit during a slow
        // load) must not have a timer fire into the next showing.
        mediaReadyTask?.cancel()
        mediaReadyTask = nil
        awaitingMedia = false
        state = nil
        surface = .collapsed
        dragFraction = nil
        obscured = false
        refreshVideoHeld()
        closing = false
        mediaEnded = false
        expandedMs = 0
        expandedStartedAtMs = nil
        everExpanded = false
        completed = false
        isPlaying = false
        statusObservation?.invalidate()
        statusObservation = nil
        playingCancellables.removeAll()
        if let endTimeObserverToken { NotificationCenter.default.removeObserver(endTimeObserverToken) }
        endTimeObserverToken = nil
        player?.pause()
        releaseLease()
        player = nil
        lottieSource = nil
    }

    /// Called when the host reports a new current screen. A floater belongs to one
    /// screen, so being told the user is on a different one is the expected end of
    /// the campaign, not an error path. A floater that opened while no screen was
    /// ever set has a `nil` `screenName` and is therefore not screen-scoped — it
    /// survives navigation and ends by close, timeout, or media end instead.
    /// Called when the host reports a new current screen. Ends the showing if the
    /// campaign targets specific screens and the new screen is not in that list.
    /// Global floaters survive navigation.
    func onScreenChanged(_ screenName: String) {
        guard let active = state else { return }
        let targets = active.campaign.targetScreenNames
        if !targets.isEmpty && !targets.contains(screenName) {
            dismiss(.screenExit)
        }
    }

    /// Marks the showing as having achieved its goal. At most once per showing — the
    /// CTA path and the expanded-then-dismissed path both route here, and whichever
    /// lands first wins.
    func complete() {
        guard let active = state, !closing, !completed else { return }
        completed = true
        onCompleted(active)
    }

    private func metricsSnapshot() -> FloaterMetrics {
        FloaterMetrics(
            moves: moveCount, expands: expandCount,
            engagedMs: currentExpandedMs(), lastPosition: restingCorner().wire
        )
    }

    private func currentExpandedMs() -> Int64 {
        guard let startedAt = expandedStartedAtMs else { return expandedMs }
        return expandedMs + (now() - startedAt)
    }

    private func accumulateExpandedMs() {
        guard let startedAt = expandedStartedAtMs else { return }
        expandedMs += now() - startedAt
        expandedStartedAtMs = nil
    }

    /// Immediate, synchronous teardown for host shutdown/test reset — does not wait
    /// for an exit-animation task the way `dismiss` can.
    func dispose() {
        autoDismissTask?.cancel()
        exitTask?.cancel()
        mediaReadyTask?.cancel()
        autoDismissTask = nil
        exitTask = nil
        mediaReadyTask = nil
        statusObservation?.invalidate()
        statusObservation = nil
        playingCancellables.removeAll()
        if let endTimeObserverToken { NotificationCenter.default.removeObserver(endTimeObserverToken) }
        endTimeObserverToken = nil
        player?.pause()
        releaseLease()
        player = nil
        lottieSource = nil
        state = nil
        surface = .collapsed
        dragFraction = nil
        awaitingMedia = false
        closing = false
        obscured = false
        // Host shutdown or a test reset: the next host starts from an active app.
        appActive = true
        refreshVideoHeld()
        mediaEnded = false
        expandedMs = 0
        expandedStartedAtMs = nil
        everExpanded = false
        completed = false
        isPlaying = false
    }
}

/// The pool key the showing's video is held under: the orchestrator's warm-up and the window's
/// `MediaVideo` share it, so they share one player. Per showing (the token), so a later showing of
/// the same campaign starts at 0 rather than resuming where the last one was left.
func floaterVideoPlayerKey(_ state: ActiveFloaterState) -> String {
    "pip-\(state.campaign.campaignKey)-\(state.token)"
}

/// Whether `data` holds more than one frame (an animated GIF, APNG or WebP). `UIImage(data:)`
/// keeps only the first, so such an image is left to `WebImage`, which animates it.
private func isAnimatedImage(_ data: Data) -> Bool {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
    return CGImageSourceGetCount(source) > 1
}
