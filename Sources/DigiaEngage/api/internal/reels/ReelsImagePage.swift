import SwiftUI

/// The page of an image reel (D17; port of Android `ReelsImagePage`): the picture drawn with the reel's fit over the dark
/// ground, the overlay on top, and no seek bar, no player and no sound. It reports through the callbacks of the video page,
/// so the numbers of a visit need nothing new: the picture drawing is the first frame (`onFirstFrame`), the playing state is
/// the video's (a tap, a long press, the background, a cover and an idle slot all say no), and the elapsed time is its
/// playhead against the duration (`onProgress`).
///
/// The timer runs only while the picture has drawn and the page plays (the settled page, on screen, allowed, not held or
/// tap-paused): ``ReelsPageInput/playing`` through ``ReelsPlayGate``. At the duration it reports 100 % and asks to advance
/// (`onEnded`); the session ignores that for a reel that loops (the loop setting, or the last reel), so a looping image stays.
/// A reel that is no longer the settled one reports its elapsed time (``ReelsPageCallbacks/onLeaving``), and its timer resumes
/// there when it is the page again (``ReelsPageInput/rememberedMs``, D21b). The session decides what is remembered (``ReelsSession/remember(_:positionMs:durationMs:)``): a reel
/// that does not loop and was left within ``reelsResumeEndToleranceMs`` of its end starts again at 0, one that loops stays where it was,
/// at its end too. A slot that comes
/// back from idle resumes at the elapsed time it saved (``ReelsPageInput/resumeAtMs``).
///
/// While it loads, a spinner comes after 400 ms over the dark ground, as a video's. A transport failure (`network`) is not a
/// failure of the reel: the spinner stays, with no time limit, and the picture is asked for again when the connectivity
/// changes or the page settles again (O42, ``ReelsImageLoad``). Any other failure (`http_4xx`, `http_5xx`, `decode`,
/// `invalid_url`) shows the failure label, never advances and is not asked for again here.
struct ReelsImagePage: View {
    let input: ReelsPageInput
    let callbacks: ReelsPageCallbacks
    let env: ReelsPageEnv

    @Environment(\.reelsImageLoadTuning) private var tuning
    @StateObject private var gate = ReelsPlayGate()
    @StateObject private var load: ReelsImageLoad
    /// Held, never observed: the elapsed time changes every tick and nothing draws it.
    @State private var clock = ReelsImageClock()
    /// The HTTP status of the last failure, handed from `onFailureStatus` to `onFailureKind` (called in that order).
    @State private var failureStatus = ReelsImageFailureStatus()
    /// The spinner shows once the load has taken 400 ms; it stays up across the attempts of one load.
    @State private var spinnerDue = false

    init(input: ReelsPageInput, callbacks: ReelsPageCallbacks, env: ReelsPageEnv) {
        self.input = input
        self.callbacks = callbacks
        self.env = env
        // A link the session knows fails with a 4xx is a failed page from its first frame: WebImage starts its request in the
        // body, before `onAppear`, so the decision cannot wait for it (O43).
        let known = input.reel.imageUrl.map { ReelsImageNegativeCache.contains($0) } ?? false
        _load = StateObject(wrappedValue: ReelsImageLoad(knownFailure: known))
    }

    var body: some View {
        let reel = input.reel
        let duration = Int64(reel.imageDurationMs)
        let failed = load.failedKind != nil
        let playingNow = gate.playing(allowed: input.playing)
        // The picture counts as shown once it has drawn (an idle slot has no frame: nothing counts behind it).
        let shown = load.drawn && !failed && input.slotActive
        ZStack {
            mediaVideoBackdrop
            if !input.releasesHeavy, let url = reel.imageUrl {
                if !failed {
                    // A cover image reports the size of its crop, wider than the screen for a picture of another aspect: it is an
                    // overlay of a clear page-sized view, so it can never grow the page and move the overlay and the play button.
                    Color.clear
                        .overlay {
                            MediaImage(
                                url: url, fit: reel.fit.toMediaFit,
                                onSuccess: { load.didDraw() },
                                onFailureKind: { load.didFail(kind: $0, url: url, status: failureStatus.status) },
                                onFailureStatus: { failureStatus.status = $0 }
                            )
                            .id(load.attempt)
                            .accessibilityIdentifier("ReelImage")
                        }
                        .clipped()
                }
                if spinnerDue, load.loading {
                    ProgressView().progressViewStyle(.circular).tint(.white).accessibilityIdentifier("ReelSpinner")
                }
                if failed { failureLabel }
            }
            ReelsGestureLayer(gate: gate, announcesPause: !failed) { pageTap(failed: failed) }
            if !input.releasesHeavy, let overlay = reel.overlay { ReelsOverlayLayer(overlay: overlay, input: input, env: env) }
            ChromePlayButtonLayer(
                spec: env.playButton, shown: playButtonShown(userPaused: gate.userPaused, drawn: load.drawn, failed: failed),
                insets: input.safeInsets, onToggle: { pageTap(failed: failed) })
        }
        .onAppear {
            load.configure(tuning)
            // Only the callbacks: capturing the page would hold its `load`, which holds this closure (a cycle).
            load.onFailedForGood = { [callbacks] in callbacks.onFailed($0) }
            load.reportKnownFailure()
            load.begin()
            // A page that comes back (a cover over it was dismissed) is still drawn: `shown` does not change, so say it again.
            if shown { callbacks.onFirstFrame(true) }
            resume()
        }
        .onDisappear {
            load.stop()
            callbacks.onFirstFrame(false)
            callbacks.onPlayingChanged(false)
        }
        .onChange(of: input.isSettled) { settled in
            if settled {
                load.settledAgain()
                // The timer resumes where the person left it (D21b); a reel never left, or one the session counts as ended, starts at 0.
                clock.elapsedMs = min(input.rememberedMs ?? 0, Int64(input.reel.imageDurationMs))
            } else {
                // The elapsed time stays (the session remembers it); only the timer stops, with the page.
                callbacks.onLeaving(clock.elapsedMs, Int64(input.reel.imageDurationMs))
                gate.reset()
            }
        }
        // The accumulators (I9) follow this same play state: an image is watched while it is on screen and not held.
        .onAppear { callbacks.onPlayingChanged(playingNow) }
        .onChange(of: playingNow) { callbacks.onPlayingChanged($0) }
        .onChange(of: input.releasesHeavy) { releases in
            // A page far from the one on screen lets go of its picture: it has no frame until it is back within reach.
            if releases { load.undraw() }
        }
        .onChange(of: input.resumeAtMs) { _ in resume() }
        .onChange(of: shown) { callbacks.onFirstFrame($0) }
        .task(id: load.loading) {
            // The delay is keyed on the load, not on the attempt: a retry does not hide the spinner again.
            spinnerDue = false
            guard load.loading else { return }
            try? await Task.sleep(nanoseconds: UInt64(MediaVideo.defaultSpinnerDelay * 1_000_000_000))
            if !Task.isCancelled { spinnerDue = true }
        }
        .task(id: TimerKey(settled: input.isSettled, playing: playingNow, drawn: load.drawn, failed: failed, duration: duration)) {
            await tick(playing: playingNow, duration: duration)
        }
    }

    /// What a tap on the page does, whoever makes it: the gesture layer, or a screen reader activating the play button. A tap pauses
    /// the timer; in a slot the player's part comes first (take the turn, start), then the pause as everywhere.
    private func pageTap(failed: Bool) {
        guard !failed else { return }
        if env.embedded {
            if env.onTap?() == true { gate.tap() }
        } else {
            gate.tap()
        }
    }

    private var failureLabel: some View {
        ZStack {
            Color.black.opacity(0.35)
            Text(reelImageFailureLabel)
                .font(Font(DigiaFont.current.resolve(size: 13, weight: 400, italic: false)))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.black.opacity(0.6)))
                .accessibilityIdentifier("ReelFailure")
        }
        .allowsHitTesting(false)
    }

    /// A slot's settled reel that comes back from idle starts where it was (the saved playhead is tied to its reel); a page built
    /// anew starts where the person left its reel (D21b).
    private func resume() {
        guard input.isSettled, let at = input.resumeAtMs ?? input.rememberedMs, at > clock.elapsedMs else { return }
        clock.elapsedMs = min(at, Int64(input.reel.imageDurationMs))
    }

    private struct TimerKey: Equatable {
        let settled: Bool
        let playing: Bool
        let drawn: Bool
        let failed: Bool
        let duration: Int64
    }

    /// The elapsed time is read once at every stop, and ticks while the picture is on screen and not held. At the duration it
    /// reports 100 % and asks to advance once (the session decides: it ignores the ask for a reel that loops, the last one
    /// included); a reel already at its duration (a resume) does not ask again.
    private func tick(playing: Bool, duration: Int64) async {
        guard input.isSettled, load.drawn, load.failedKind == nil else { return }
        callbacks.onProgress(clock.elapsedMs, duration)
        guard playing, clock.elapsedMs < duration else { return }
        var last = tuning.uptimeNs()
        while clock.elapsedMs < duration {
            let step = min(reelsProgressPollMs, UInt64(duration - clock.elapsedMs))
            do { try await Task.sleep(nanoseconds: step * 1_000_000) } catch { return }
            // The time that passed, not the step asked for: a busy main thread must not make the picture stay longer.
            let now = tuning.uptimeNs()
            clock.elapsedMs = min(clock.elapsedMs + Int64((now - last) / 1_000_000), duration)
            last = now
            callbacks.onProgress(clock.elapsedMs, duration)
        }
        callbacks.onEnded()
    }
}

/// An image page's elapsed time. A class, so keeping it never redraws the page.
final class ReelsImageClock {
    var elapsedMs: Int64 = 0
}

/// The HTTP status of an image page's last failed download.
final class ReelsImageFailureStatus {
    var status: Int?
}
