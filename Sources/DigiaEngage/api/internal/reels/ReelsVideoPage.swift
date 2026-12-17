import SwiftUI
internal import DigiaVideoEngine

/// How often the playhead is read while the reel plays (the seek bar and the analytics accumulators need it then).
let reelsProgressPollMs: UInt64 = 100

/// What the real page needs from the player around it (port of Android `ReelsPageEnv`).
///
/// `showSeekBar` is the campaign's `player.showSeekBar` (the `inSlot` player shows the bar too, D16). `onAction` is how an
/// overlay element's actions run (the player supplies the executor, with `Action.dismiss`, `next` and `previous` wired to
/// it); it is also the one place the analytics hook sees an overlay click. `embedded` is the page of the `inSlot` player
/// (D16): a tap is the player's `onTap` (it toggles the sound) instead of a pause, and there are no safe-area insets.
struct ReelsPageEnv {
    var showSeekBar: Bool
    var onAction: (_ page: Int, _ request: CampaignCanvasActionRequest) -> Void
    var embedded = false
    var onTap: (() -> Void)?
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
    @State private var failure = FailureKindBox()
    /// Tells the accumulators when the video runs out of data (I9); held, never observed.
    @State private var stall = ReelsStallWatch()
    /// Held, never observed by the page: only the bar redraws on a tick.
    @State private var progress = ReelsProgress()
    @State private var durationMs: Int64?
    /// Bumped to borrow again and play when the page's player was taken (the engine's tap-to-play).
    @State private var showAgain = 0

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
            // A reel starts from 0 each time it is moved to: when a page stops being the settled one its held
            // player (the neighbour hold keeps the playhead) goes back to 0 while it is paused, so a swipe back
            // lands on frame 0 with nothing to jump.
            guard !settled else { return }
            gate.reset()
            guard let player = services.videoPool.heldPlayer(for: input.playerKey), player.positionMs > 0 else { return }
            player.seek(toMillis: 0)
        }
        .task(id: PollKey(mounts: mounts, settled: input.isSettled, playing: playingNow, firstFrame: shownFrame)) {
            await poll(playingNow: playingNow)
        }
    }

    // MARK: Video

    private func video(url: String, playingNow: Bool) -> some View {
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
            // A reel starts from 0 each time it opens. Nil keeps the playhead a parked player of this key last had: only
            // the handed-over start page until it joins, and a remount of the settled page that already drew its first
            // frame in this open (a cover took the view out of the window and back).
            startMs: input.resumeHandedOver ? nil : (input.resumeAtMs ?? (input.resumesRemount ? nil : 0)),
            onFirstFrame: {
                firstFrame = true
                failed = false
                stall.attach(services.videoPool.heldPlayer(for: input.playerKey), report: callbacks.onStall)
                callbacks.onFirstFrame(true)
                if input.resumeHandedOver { callbacks.onHandedOverJoined() }
            },
            onLost: {
                firstFrame = false
                stall.detach()
                callbacks.onFirstFrame(false)
            },
            onEnded: callbacks.onEnded,
            onFailure: { [failure] in
                failed = true
                callbacks.onFailed(failure.kind)
                if input.resumeHandedOver { callbacks.onHandedOverJoined() }
            },
            onFailureKind: { [failure] in failure.kind = $0 },
            usesNegativeCache: true,
            // The failure is this page's own look: the poster and the label.
            showFailedBox: false,
            // The poster is drawn by this page, not by MediaVideo: a reel shows its spinner after 400 ms with or without one.
            spinnerOverStill: true,
            onMutedByOther: callbacks.onMutedByOther
        )
        .onDisappear {
            firstFrame = false
            stall.detach()
            callbacks.onFirstFrame(false)
        }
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
        ReelsGestureLayer(gate: gate) {
            guard !failed else { return }
            if input.mountsPlayer, services.videoPool.heldPlayer(for: input.playerKey) == nil {
                showAgain += 1
            } else if env.embedded {
                env.onTap?()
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
            case let .seek(fraction, first, last):
                if first { gate.scrub(true) }
                progress.scrubFraction = last ? nil : fraction
                let target = seekTargetMs(fraction: fraction, durationMs: durationMs ?? 0)
                // Before the player's own seek, so it is no loop, no rebuffer and no watch jump (I9).
                callbacks.onSeek()
                services.videoPool.heldPlayer(for: input.playerKey)?.seek(toMillis: target)
                progress.positionMs = target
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
        guard input.mountsPlayer, input.isSettled else { return }
        while !Task.isCancelled {
            if let player = services.videoPool.heldPlayer(for: input.playerKey) {
                let duration = player.durationMs
                progress.positionMs = player.positionMs
                if durationMs != duration { durationMs = duration }
                callbacks.onProgress(player.positionMs, duration)
            }
            guard playingNow else { return }
            try? await Task.sleep(nanoseconds: reelsProgressPollMs * 1_000_000)
        }
    }
}

/// Tells the accumulators when the page's player waits for data (I9): the engine's `isBuffering`, from the player the page holds
/// once it has drawn. The engine keeps its observers weakly, so the page holds this one.
@MainActor
final class ReelsStallWatch: DigiaVideoPlayerObserver {
    private weak var player: DigiaVideoPlayer?
    private var report: (Bool) -> Void = { _ in }
    private var stalled = false

    func attach(_ player: DigiaVideoPlayer?, report: @escaping (Bool) -> Void) {
        detach()
        guard let player else { return }
        self.player = player
        self.report = report
        player.add(observer: self)
    }

    /// The page lost its player or left: a stall that was going on has ended with it.
    func detach() {
        player?.remove(observer: self)
        player = nil
        if stalled {
            stalled = false
            report(false)
        }
        report = { _ in }
    }

    func videoPlayer(_ player: DigiaVideoPlayer, isBuffering: Bool) {
        guard isBuffering != stalled else { return }
        stalled = isBuffering
        report(isBuffering)
    }
}

/// The tap and long-press layer of a reel page (the video's and the image's): neither is a click, a tap pauses (the slot has
/// its own) and a long press holds while the finger is down (PRD §6, §8). It sits under the overlay, so an overlay button
/// or tap region takes its own touch first. `onTap` is the page's meaning of a tap.
struct ReelsGestureLayer: View {
    @ObservedObject var gate: ReelsPlayGate
    let onTap: () -> Void
    /// A long press fired in the current touch: the release is not a tap.
    @State private var longPressFired = false

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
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
