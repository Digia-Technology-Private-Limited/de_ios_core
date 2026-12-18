import SwiftUI
internal import DigiaVideoEngine

/// How often the playhead is read while the reel plays (the seek bar and the analytics accumulators need it then).
let reelsProgressPollMs: UInt64 = 100

/// What the real page needs from the player around it (port of Android `ReelsPageEnv`).
///
/// `showSeekBar` is the campaign's `player.showSeekBar` (the `inSlot` player shows the bar too, D16). `onAction` is how an
/// overlay element's actions run (the player supplies the executor, with `Action.dismiss`, `next` and `previous` wired to
/// it); it is also the one place the analytics hook sees an overlay click. `embedded` is the page of the `inSlot` player
/// (D16): a tap is the player's `onTap` first (it starts or takes the turn), then a pause as everywhere, and there are no safe-area insets.
struct ReelsPageEnv {
    var showSeekBar: Bool
    var onAction: (_ page: Int, _ request: CampaignCanvasActionRequest) -> Void
    var embedded = false
    /// The slot's part of a tap (D16, D21); true when the page then pauses or resumes.
    var onTap: (() -> Bool)?
    var playButton = CampaignCanvasPlayButton.standard
}

/// The reels page (reels plan I6; port of Android `ReelsVideoPage`): the video over the poster, the spinner, the failure
/// state, the overlay canvas, the gestures and the seek bar. The chrome is not here: it is drawn once over the pager
/// (``ReelsChromeLayer``).
///
/// Layers, bottom to top: the dark ground, the poster (held until the video draws its first frame, so a reel that
/// becomes the page shows its poster or its own frame and never an empty one), the video with the engine's spinner
/// (after 400 ms, also over the poster), the failure label, the tap and long-press layer, the overlay canvas (above the
/// seek bar's strip), the seek bar. A reel that holds no player yet shows the poster only; one more than two pages away
/// draws the ground alone (``ReelsPageInput/releasesHeavy``).
struct ReelsVideoPage: View {
    let input: ReelsPageInput
    let callbacks: ReelsPageCallbacks
    let env: ReelsPageEnv

    @Environment(\.mediaServices) private var services
    @StateObject private var gate = ReelsPlayGate()
    @State private var firstFrame = false
    @State private var failed = false
    /// Held, never observed by the page: only the bar redraws on a tick.
    @State private var progress = ReelsProgress()
    @State private var durationMs: Int64?
    /// Bumped to borrow again and play when the page's player was taken (the engine's tap-to-play).
    @State private var showAgain = 0
    /// Where the settled reel's player was when the page lost it (the pool took it, a decoder failed): the playhead its last poll
    /// read. The borrow that follows starts there, not at the start this page mounted with (a restart at 0 otherwise). Cleared
    /// when the page is left.
    @State private var lostAtMs: Int64?

    var body: some View {
        let poster = reelPoster(input.reel)
        let mounts = input.mountsPlayer
        // A page with no player of its own has no frame and no failure of its own.
        let shownFrame = mounts && firstFrame
        let failedNow = mounts && failed
        let playingNow = gate.playing(allowed: input.playing)
        ZStack {
            mediaVideoBackdrop
            if !input.releasesHeavy, let url = poster.url, reelPosterVisible(firstFrame: shownFrame, failed: failedNow) {
                // A cover image reports the size of its crop, wider than the screen for a poster of another aspect: it is
                // an overlay of a clear page-sized view, so it can never grow the page (and move the overlay, the spinner
                // and the label with it, P3i-r1-02). A `.frame(maxWidth:maxHeight:)` does not hold it.
                Color.clear
                    .overlay {
                        // The poster takes the reel's fit, as the video will: nothing jumps at the first frame (D17).
                        MediaImage(url: url, fit: input.reel.fit.toMediaFit, blurHash: poster.blurHash)
                            .accessibilityIdentifier("ReelPoster")
                    }
                    .clipped()
            }
            if mounts, let url = input.reel.videoUrl { video(url: url, playingNow: playingNow) }
            if failedNow { failureLabel }
            gestureLayer(failed: failedNow)
            if !input.releasesHeavy, let overlay = input.reel.overlay { overlayView(overlay) }
            ReelsPlayButtonLayer(
                spec: env.playButton, shown: gate.tapPaused && shownFrame && !failedNow, insets: input.safeInsets,
                onToggle: { gate.tap() })
            if seekBarVisible(
                campaignOn: env.showSeekBar, firstFrame: shownFrame, durationMs: durationMs,
                failed: failedNow)
            {
                seekBar
            }
        }
        // The accumulators (I9) follow this same play state: the gate, the settled page and the anchor term.
        .onAppear { callbacks.onPlayingChanged(playingNow) }
        .onChange(of: playingNow) { callbacks.onPlayingChanged($0) }
        .onDisappear { callbacks.onPlayingChanged(false) }
        .onChange(of: input.isSettled) { settled in
            // A reel resumes where it was left (D21b): the held player (the neighbour hold keeps the playhead) stays paused
            // where it is, with its first frame on, so a swipe back shows no poster and no jump. Only a reel with no place to
            // resume (it ended and does not loop, or was left within the end tolerance of its end) goes back to 0, paused, so
            // its swipe back starts again.
            guard !settled else { return }
            gate.reset()
            let held = services.videoPool.heldPlayer(for: input.playerKey)
            let leave = reelsLeave(
                heldPositionMs: held?.positionMs, drewFrame: firstFrame, durationMs: held?.durationMs ?? durationMs, loops: input.loop,
                lostAtMs: lostAtMs, visitPositionMs: progress.visitPositionMs)
            if let report = leave.reportMs { callbacks.onLeaving(report, held?.durationMs ?? durationMs) }
            if leave.restartsHeldPlayer {
                held?.seek(toMillis: 0)
                // The bar and VoiceOver read the held player's place, not the end it was left at, until the next poll.
                progress.sought(to: 0)
            }
            lostAtMs = nil
            progress.visitPositionMs = nil
        }
        .task(id: PollKey(mounts: mounts, settled: input.isSettled, playing: playingNow, firstFrame: shownFrame)) {
            await poll(playingNow: playingNow)
        }
    }

    // MARK: Video

    private func video(url: String, playingNow: Bool) -> some View {
        mediaVideo(url: url, playingNow: playingNow)
            .onDisappear {
                firstFrame = false
                callbacks.onFirstFrame(false)
            }
    }

    /// The page's video as the engine is asked to show it. Not private, so a test reads the spec it makes.
    func mediaVideo(url: String, playingNow: Bool) -> MediaVideo {
        MediaVideo(
            url: url,
            fit: input.reel.fit.toMediaFit,
            loop: input.loop,
            muted: input.muted,
            autoplay: input.isSettled,
            // A person's pause, hold or drag, the app in the background and a cover all hold the reel where it is; it
            // plays on from there only if it meant to play.
            suspended: !playingNow,
            bare: true,
            playerKey: input.playerKey,
            poolPriority: input.rank,
            showAgain: showAgain,
            // A player this page borrows anew starts at 0, or where the person left the reel in this showing (D21b; ``startMs``).
            startMs: startMs,
            onFirstFrame: {
                firstFrame = true
                failed = false
                callbacks.onFirstFrame(true)
                if input.resumeHandedOver { callbacks.onHandedOverJoined() }
            },
            onLost: {
                firstFrame = false
                // A settled reel that lost its player starts again where its last poll saw it (the engine would start it at the
                // page's own start, where it mounted); one not polled past 0 in this visit has nothing better.
                if input.isSettled, let last = progress.visitPositionMs, last > 0 { lostAtMs = last }
                callbacks.onFirstFrame(false)
            },
            onEnded: callbacks.onEnded,
            onFailure: {
                failed = true
                callbacks.onFailed(nil)
                if input.resumeHandedOver { callbacks.onHandedOverJoined() }
            },
            usesNegativeCache: true,
            // A player borrowed anew is put at its start (``startMs``) by a seek that lands a moment after the layer is ready: the
            // poster stays until it has, or frame 0 would show first and the reel jump.
            holdsFirstFrameForStartSeek: true,
            // The failure is this page's own look: the poster and the label.
            showFailedBox: false,
            // The poster is drawn by this page, not by MediaVideo: a reel shows its spinner after 400 ms with or without one.
            spinnerOverStill: true,
            onMutedByOther: callbacks.onMutedByOther
        )
    }

    /// Where a player this page borrows anew starts: nil keeps the playhead a parked player of the key last had (the handed-over start
    /// page until it joins, and a remount of the settled page that already drew its first frame: a cover took the view out of the
    /// window and back); else where the page lost its player in this visit, the `inSlot` player's saved place, or where the reel was left.
    private var startMs: Int64? {
        reelsPageStartMs(
            resumeHandedOver: input.resumeHandedOver, isSettled: input.isSettled, lostAtMs: lostAtMs, durationMs: durationMs,
            loops: input.loop, resumeAtMs: input.resumeAtMs, resumesRemount: input.resumesRemount, rememberedMs: input.rememberedMs)
    }

    private var failureLabel: some View {
        ZStack {
            Color.black.opacity(0.35)
            Text(reelFailureLabel)
                .font(Font(DigiaFont.current.resolve(size: 13, weight: 400, italic: false)))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.black.opacity(0.6)))
                .accessibilityIdentifier("ReelFailure")
        }
        .allowsHitTesting(false)
    }

    // MARK: Gestures

    /// The tap and the long press of a reel (``ReelsGestureLayer``). A tap on a reel whose player was taken (evicted, decoder
    /// busy) borrows again and plays; otherwise the slot's tap is the sound (and, on a metered link, the start) and the full
    /// screen's is the pause.
    private func gestureLayer(failed: Bool) -> some View {
        ReelsGestureLayer(gate: gate, announcesPause: !failed) {
            guard !failed else { return }
            if input.mountsPlayer, services.videoPool.heldPlayer(for: input.playerKey) == nil {
                showAgain += 1
            } else if env.embedded {
                if env.onTap?() == true { gate.tap() }
            } else {
                gate.tap()
            }
        }
    }

    // MARK: Overlay

    private func overlayView(_ overlay: CampaignCanvas) -> some View {
        ReelsOverlayLayer(overlay: overlay, input: input, env: env)
    }

    // MARK: Seek bar

    private var seekBar: some View {
        let insets = input.safeInsets
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            ReelsSeekBar(
                progress: progress, durationMs: durationMs,
                onEvents: { events in handle(events) },
                onAdjust: { fraction in
                    handle([
                        .seek(fraction: fraction, first: true, last: false),
                        .seek(fraction: fraction, first: false, last: true), .end,
                    ])
                }
            )
            .padding(.leading, insets.leading)
            .padding(.trailing, insets.trailing)
            .padding(.bottom, insets.bottom)
        }
    }

    /// Applies what the bar's touch reports: the reel is held still from the first drag move to the release, the seek
    /// follows the finger and the release lands exactly where it ended. Seeking sends no event of its own.
    private func handle(_ events: [ReelsScrubTracker.Event]) {
        for event in events {
            switch event {
            case let .touch(touching):
                progress.touching = touching
            case let .move(fraction):
                progress.scrubFraction = fraction
            case let .seek(fraction, first, last):
                if first { gate.scrub(true) }
                progress.scrubFraction = last ? nil : fraction
                let target = seekTargetMs(fraction: fraction, durationMs: durationMs ?? 0)
                // Before the player's own seek, so it is no loop and no watch jump (I9).
                callbacks.onSeek()
                // A drag's moves land on a nearby sync frame (cheap to decode while the finger moves); the release lands exactly.
                services.videoPool.heldPlayer(for: input.playerKey)?.seek(toMillis: target, exact: last)
                // The bar shows the target until the playhead catches up: no snap-back, no run-ahead while the seek lands.
                progress.sought(to: target)
                callbacks.onProgress(target, durationMs)
                if last { gate.scrub(false) }
            case .end:
                // A touch that ends without a drag (or a cancelled one) must not leave the reel held.
                progress.touching = false
                if progress.scrubFraction != nil { progress.scrubFraction = nil }
                gate.scrub(false)
            }
        }
    }

    // MARK: Progress

    private struct PollKey: Equatable {
        let mounts: Bool
        let settled: Bool
        let playing: Bool
        let firstFrame: Bool
    }

    /// Polled while the settled reel plays; a paused, covered or backgrounded reel is read once, so the bar and the
    /// report hold its last position and nothing ticks for nothing. The first frame restarts the read: a reel paused
    /// before it was ready had no duration yet. A seek on a paused reel moves the bar and reports by itself (``handle(_:)``).
    private func poll(playingNow: Bool) async {
        guard input.mountsPlayer, input.isSettled else { return progress.holdStill() }
        while !Task.isCancelled {
            if let player = services.videoPool.heldPlayer(for: input.playerKey) {
                let duration = player.durationMs
                progress.sample(
                    positionMs: player.positionMs,
                    advancing: reelsPollAdvancing(playingNow: playingNow, status: player.avPlayer.timeControlStatus))
                if durationMs != duration { durationMs = duration }
                callbacks.onProgress(player.positionMs, duration)
            } else {
                progress.holdStill()
            }
            guard playingNow else { return }
            try? await Task.sleep(nanoseconds: reelsProgressPollMs * 1_000_000)
        }
    }
}

/// The tap and long-press layer of a reel page (the video's and the image's): neither is a click, a tap pauses (the slot has
/// its own) and a long press holds while the finger is down (PRD §6, §8). It sits under the overlay, so an overlay button
/// or tap region takes its own touch first. `onTap` is the page's meaning of a tap.
struct ReelsGestureLayer: View {
    @ObservedObject var gate: ReelsPlayGate
    /// The layer is the page's one accessible "Pause" / "Play" control (D21): a screen reader activates it like a tap.
    var announcesPause = true
    let onTap: () -> Void
    /// A long press fired in the current touch: the release is not a tap.
    @State private var longPressFired = false

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .modifier(ReelsPauseAccessibility(enabled: announcesPause, paused: gate.userPaused, action: onTap))
            .onTapGesture {
                if longPressFired {
                    longPressFired = false
                    return
                }
                onTap()
            }
            .onLongPressGesture(
                minimumDuration: 0.3, maximumDistance: 40,
                perform: {
                    longPressFired = true
                    gate.hold(true)
                },
                onPressingChanged: { pressing in
                    // Every touch starts clean: the release of a long press (or a pan that cancelled it) never reaches the tap.
                    guard !pressing else {
                        longPressFired = false
                        return
                    }
                    gate.hold(false)
                })
    }
}

/// The overlay canvas of a reel page: transparent over the media, anchored to the bottom of the safe area. With the seek
/// bar on, its strip is reserved under the overlay (also before the bar shows, so the overlay does not jump at the first
/// frame): a bottom call to action ends above the strip and a tap on it runs it (P3r1-02). An image page has no bar and
/// keeps the same strip, so an overlay sits where it does on a video.
struct ReelsOverlayLayer: View {
    let overlay: CampaignCanvas
    let input: ReelsPageInput
    let env: ReelsPageEnv

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var theme = CampaignCanvasTheme.shared

    var body: some View {
        let insets = input.safeInsets
        let strip = env.showSeekBar ? reelsSeekBarTouchHeight : 0
        GeometryReader { proxy in
            let width = max(proxy.size.width - insets.leading - insets.trailing, 0)
            let height = max(proxy.size.height - insets.top - insets.bottom - strip, 0)
            if width > 0, height > 0 {
                let scale = overlay.width > 0 ? width / overlay.width : 1
                ScaledCanvasStage(
                    canvas: overlay, width: width, height: max(overlay.height * scale, 0), cornerRadius: 0,
                    isDark: theme.isDark(colorScheme),
                    onAction: { request in env.onAction(input.index, request) },
                    // Transparent over the video: the parse already drops a stored background.
                    showBackground: false
                )
                .frame(width: width, height: height, alignment: .bottom)
                .clipped()
                .padding(.top, insets.top)
                .padding(.leading, insets.leading)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// The page's accessibility for its tap: a button that says what the tap does now, "Pause" while it plays and "Play" after the person's pause.
private struct ReelsPauseAccessibility: ViewModifier {
    let enabled: Bool
    let paused: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content
                .accessibilityElement()
                .accessibilityLabel(paused ? "Play" : "Pause")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(.default, action)
        } else {
            content
        }
    }
}

/// The play button of a page (D21, `digia/playButton`): the floater's button, drawn at its resolved place in the page's safe box
/// while the person has paused. It takes no touch: a tap anywhere, also on it, falls to the page, which resumes. It fades in over
/// 150 ms from 90 % and out over 100 ms; with reduce motion on it just appears and goes.
struct ReelsPlayButtonLayer: View {
    let spec: CampaignCanvasPlayButton
    let shown: Bool
    let insets: EdgeInsets
    /// A screen reader's activation of the button (the same effect as a tap on the page).
    let onToggle: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var theme = CampaignCanvasTheme.shared

    var body: some View {
        GeometryReader { proxy in
            let box = CGSize(
                width: max(proxy.size.width - insets.leading - insets.trailing, 0),
                height: max(proxy.size.height - insets.top - insets.bottom, 0))
            if spec.visible, shown, box.width > 0, box.height > 0 {
                let placed = resolveChromeElement(
                    kind: .playButton, present: true, rect: spec.rect, canvas: spec.canvasSize, box: box, minTouch: 0
                ).rect
                let dark = theme.isDark(colorScheme)
                ChromeButton(
                    glyph: .play,
                    tint: canvasColor(spec.iconColor, dark, .white),
                    scrim: canvasColor(spec.backgroundColor, dark, chromeDefaultScrim),
                    label: "Play", action: onToggle
                )
                .frame(width: placed.width, height: placed.height)
                .position(x: insets.leading + placed.midX, y: insets.top + placed.midY)
                .accessibilityIdentifier("ReelPlayButton")
                .transition(
                    reduceMotion
                        ? .identity
                        : .asymmetric(
                            insertion: AnyTransition.opacity.combined(with: .scale(scale: 0.9)).animation(.easeOut(duration: 0.15)),
                            removal: AnyTransition.opacity.animation(.easeOut(duration: 0.1))))
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false)
    }
}
