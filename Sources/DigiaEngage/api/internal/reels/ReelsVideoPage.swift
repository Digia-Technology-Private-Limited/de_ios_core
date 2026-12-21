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
    /// The chrome's `digia/seekBar` (D21); nil is today's bar.
    var seekBar: CampaignCanvasSeekBar?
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
    /// read in this visit. The borrow that follows starts there, not at the start this page mounted with (a restart at 0 otherwise;
    /// ``reelsPageStartMs``). Cleared when the page is left: a return restarts at 0 (D24-1).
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
                        MediaImage(
                            url: url, fit: input.reel.fit.toMediaFit, blurHash: poster.blurHash,
                            onSuccess: { callbacks.onPosterDrawn(true) }
                        )
                        .accessibilityIdentifier("ReelPoster")
                        .onDisappear { callbacks.onPosterDrawn(false) }
                    }
                    .clipped()
            }
            if mounts, let url = input.reel.videoUrl { video(url: url, playingNow: playingNow) }
            if failedNow { failureLabel }
            gestureLayer(failed: failedNow)
            if !input.releasesHeavy, let overlay = input.reel.overlay { overlayView(overlay) }
            ChromePlayButtonLayer(
                spec: env.playButton,
                shown: playButtonShown(
                    userPaused: gate.userPaused, drawn: reelsVideoDrawn(mounts: mounts, firstFrame: firstFrame, settled: input.isSettled),
                    failed: failedNow),
                insets: input.safeInsets, onToggle: { pageTap(failed: failedNow) })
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
        // An audio interruption (a call) ended and the page is still held (D24 decision c): the engine muted the playing video's player when
        // it began, which is not the person's choice. The session's sound goes back on the player, and the sound is claimed as the person's
        // own play, so that another app's audio still settling is not read as a refusal (it would mute the session); this runs before the
        // page plays again.
        .onChange(of: input.soundResume) { _ in restoreSoundAfterSuspension() }
        .onChange(of: input.soundClaim) { _ in claimSoundAfterInterruption() }
        .onChange(of: input.isSettled) { settled in
            // A reel starts from 0 each time it is moved to (D24-1, as stories): when a page stops being the settled one its held
            // player (the neighbour hold keeps the playhead) goes back to 0 while it is paused, so a swipe back lands on frame 0
            // with nothing to jump and no frame of the old place ever shows. The page is off screen when it stops being settled.
            guard !settled else { return }
            gate.reset()
            // Nothing of this visit carries to the next: no place to resume after a loss, and the bar reads 0 whether or not a player is held.
            lostAtMs = nil
            progress.sought(to: 0)
            guard let player = services.videoPool.heldPlayer(for: input.playerKey), player.positionMs > 0 else { return }
            player.seek(toMillis: 0)
        }
        .task(id: PollKey(mounts: mounts, settled: input.isSettled, playing: playingNow, firstFrame: shownFrame)) {
            await poll(playingNow: playingNow)
        }
    }

    /// The session's sound goes back on the page's player, which the engine muted when the system interrupted or suspended the audio session.
    private func restoreSoundAfterSuspension() {
        guard input.isSettled, input.mountsPlayer, !failed, !input.muted,
              let player = services.videoPool.heldPlayer(for: input.playerKey) else { return }
        player.setMuted(false)
    }

    /// The end of a call: a reel that plays on claims the sound with its play as the person's own; one the person paused stays paused.
    private func claimSoundAfterInterruption() {
        guard input.isSettled, input.mountsPlayer, !failed, !input.muted, !gate.userPaused,
              services.videoPool.heldPlayer(for: input.playerKey) != nil else { return }
        showAgain += 1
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
            // A reel starts from 0 each time it opens (``reelsPageStartMs``). Nil keeps the playhead a parked player of this key last
            // had: only the handed-over start page until it joins, and a remount of the settled page that already drew its first frame
            // in this open (a cover took the view out of the window and back). The settled page that lost its player starts where it was.
            startMs: reelsPageStartMs(
                resumeHandedOver: input.resumeHandedOver, isSettled: input.isSettled, lostAtMs: lostAtMs, durationMs: durationMs,
                loops: input.loop, resumeAtMs: input.resumeAtMs, resumesRemount: input.resumesRemount),
            onFirstFrame: {
                firstFrame = true
                failed = false
                callbacks.onFirstFrame(true)
                if input.resumeHandedOver { callbacks.onHandedOverJoined() }
            },
            onLost: {
                firstFrame = false
                // The settled reel starts again where its last poll saw it; one not polled past 0 in this visit has nothing better.
                if input.isSettled, progress.positionMs > 0 { lostAtMs = progress.positionMs }
                callbacks.onFirstFrame(false)
            },
            onEnded: callbacks.onEnded,
            onFailure: {
                failed = true
                callbacks.onFailed(nil)
                if input.resumeHandedOver { callbacks.onHandedOverJoined() }
            },
            usesNegativeCache: true,
            // A player borrowed anew is put at its start by a seek that lands a moment after the layer is ready (a parked player of
            // the key still carries the place it was left at): the poster stays until it has, so no frame of the old place shows (D24-1).
            holdsFirstFrameForStartSeek: true,
            // The failure is this page's own look: the poster and the label.
            showFailedBox: false,
            // The poster is drawn by this page, not by MediaVideo: a reel shows its spinner after 400 ms with or without one.
            spinnerOverStill: true,
            onMutedByOther: callbacks.onMutedByOther
        )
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
        ReelsGestureLayer(gate: gate, announcesPause: !failed) { pageTap(failed: failed) }
    }

    /// What a tap on the page does, whoever makes it: the gesture layer, or a screen reader activating the play button.
    private func pageTap(failed: Bool) {
        guard !failed else { return }
        if input.mountsPlayer, services.videoPool.heldPlayer(for: input.playerKey) == nil {
            if input.playing { showAgain += 1 }
        } else if env.embedded {
            if env.onTap?() == true { gate.tap() }
        } else {
            gate.tap()
        }
    }

    // MARK: Overlay

    private func overlayView(_ overlay: CampaignCanvas) -> some View {
        ReelsOverlayLayer(overlay: overlay, input: input, env: env)
    }

    // MARK: Seek bar

    @ViewBuilder private var seekBar: some View {
        if let authored = env.seekBar { authoredSeekBar(authored) } else { legacySeekBar }
    }

    private func seekBarView(authored: CampaignCanvasSeekBar? = nil, scale: CGFloat = 1, lift: CGFloat = 0) -> ReelsSeekBar {
        ReelsSeekBar(
            progress: progress, durationMs: durationMs,
            onEvents: { events in handle(events) },
            onAdjust: { fraction in
                handle([
                    .seek(fraction: fraction, first: true, last: false),
                    .seek(fraction: fraction, first: false, last: true), .end,
                ])
            },
            authored: authored, authoredScale: scale, authoredLift: lift)
    }

    /// The authored bar (D21): its resolved touch box in the page's safe box, the line at the bottom of the RECT (lifted inside the touch box at the top edge). It draws above the
    /// overlay and takes the touches of its own box; the rest of the layer is clear and takes none.
    private func authoredSeekBar(_ spec: CampaignCanvasSeekBar) -> some View {
        let insets = input.safeInsets
        return GeometryReader { proxy in
            let box = CGSize(
                width: max(proxy.size.width - insets.leading - insets.trailing, 0),
                height: max(proxy.size.height - insets.top - insets.bottom, 0))
            let placed = resolveChromeElement(
                kind: .seekBar, present: true, rect: spec.rect, canvas: spec.canvasSize, box: box, minTouch: seekBarMinTouch)
            if placed.touch.width > 0, placed.touch.height > 0 {
                let scale = spec.canvasSize.width > 0 ? box.width / spec.canvasSize.width : 1
                seekBarView(authored: spec, scale: scale, lift: max(placed.touch.maxY - placed.rect.maxY, 0))
                    .frame(width: placed.touch.width, height: placed.touch.height)
                    .offset(x: insets.leading + placed.touch.minX, y: insets.top + placed.touch.minY)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    private var legacySeekBar: some View {
        let insets = input.safeInsets
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            seekBarView()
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
            .modifier(PauseAccessibility(enabled: announcesPause, paused: gate.userPaused, action: onTap))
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
private struct PauseAccessibility: ViewModifier {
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
