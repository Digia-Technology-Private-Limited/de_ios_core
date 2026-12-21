import AVFoundation
import SwiftUI
import UIKit
internal import DigiaVideoEngine

extension StoryMediaFit {
    var toMediaFit: MediaFit {
        switch self {
        case .cover: .cover
        case .contain: .contain
        case .fill: .fill
        }
    }
}

/// One rail card (T8): obeys play/pause only. A playing video card borrows its player from the
/// pool at the rail rank under `poolKey`, the key the viewer's page borrows under, so a tap hands
/// the same player over. Whenever it has no player it shows its still. Mirrors Android
/// `StoryThumbnail`.
@MainActor
struct StoryThumbnail: View {
    let item: StoryItemConfig
    let poolKey: String
    /// Opts the card's video in to the session negative cache (reels plan P2).
    var usesNegativeCache = false
    let playing: Bool
    let repeatWindow: Bool
    let restartGeneration: Int
    /// How long a card whose video may heal (network, 5xx) stays on its still before handing over.
    let fallbackDurationMs: Int
    let onWindowCompleted: @MainActor () -> Void
    let onFailed: @MainActor () -> Void
    let onSkipped: @MainActor () -> Void
    /// True while the rail holds for a handover: the tapped tile's player now belongs to the page that took it over, so a
    /// window end neither seeks nor plays it. Off by default (the story rail).
    var holding: () -> Bool = { false }

    var body: some View {
        // The tile's own still (D20 rail poster chain); the viewer's page keeps reading `item`.
        let tile = storyRailItem(item)
        ZStack {
            // Contained media leaves letterbox space: opaque black, as on `main`.
            Color.black
            if item.type == .video, playing {
                StoryThumbnailVideo(
                    item: tile,
                    poolKey: poolKey,
                    usesNegativeCache: usesNegativeCache,
                    repeatWindow: repeatWindow,
                    fallbackDurationMs: fallbackDurationMs,
                    onWindowCompleted: onWindowCompleted,
                    onFailed: onFailed,
                    onSkipped: onSkipped,
                    holding: holding
                )
                // A rail restart starts every card's window again.
                .id(restartGeneration)
            } else {
                StoryThumbnailStill(item: tile)
            }
        }
    }
}

/// The item a rail card draws its still from (D20). A video with a `railPosterUrl` shows that plain image (no
/// BlurHash, so the dark backdrop holds while it loads) in the card's own fit, ahead of its own thumbnail and the
/// generated poster; any other item is returned as it is. The viewer never calls this: it keeps reading `thumbnail`.
func storyRailItem(_ item: StoryItemConfig) -> StoryItemConfig {
    guard let rail = item.railPosterUrl else { return item }
    var tile = item
    tile.thumbnail = .image(source: rail, fit: item.thumbnailBoxFit, placeholder: nil)
    return tile
}

extension StoryItemConfig {
    /// A video the creator gave no thumbnail (image or colour) gets the poster the backend
    /// generated for its URL as its thumbnail, drawn like an image thumbnail the creator chose:
    /// at the rail's fit here, at the page's fit through `StoryThumbnailStill.fitOverride`. Any
    /// other item is returned as it is.
    func withGeneratedPoster(_ posters: VideoPosters) -> StoryItemConfig {
        guard type == .video, thumbnail == nil, let poster = posters.poster(forVideoUrl: url) else { return self }
        var item = self
        item.thumbnail = .image(
            source: poster.url,
            fit: thumbnailBoxFit,
            placeholder: poster.blurHash.map { ImagePlaceholder(type: .blurhash, blurHash: $0) }
        )
        return item
    }
}

/// What a story card or page shows when its video is not playing (or not yet): an image story
/// its picture, a video story its thumbnail (`withGeneratedPoster`), else the dark backdrop.
/// No frame is cut from the video (Q1). `fitOverride` is the page's fit, which the viewer draws
/// the thumbnail in, as `main` did.
@MainActor
struct StoryThumbnailStill: View {
    let item: StoryItemConfig
    var fitOverride: StoryMediaFit? = nil
    @Environment(\.digiaVideoPosters) private var videoPosters

    var body: some View {
        let item = item.withGeneratedPoster(videoPosters)
        ZStack {
            if item.type == .image {
                StoryImage(url: item.url, fit: (fitOverride ?? item.thumbnailBoxFit).toMediaFit)
            } else {
                mediaVideoBackdrop
                switch item.thumbnail {
                case let .color(value):
                    Color(hex: value) ?? mediaVideoBackdrop
                case let .image(source, fit, placeholder):
                    MediaImage(
                        url: source,
                        fit: (fitOverride ?? fit).toMediaFit,
                        blurHash: placeholder?.type == .blurhash ? placeholder?.blurHash : nil
                    )
                case nil:
                    EmptyView()
                }
            }
        }
        .clipped()
    }
}

/// A story picture through `MediaImage`, on the dark ground only while it loads: once drawn, a
/// letterbox shows the black behind it, as `main`'s story image did.
@MainActor
struct StoryImage: View {
    let url: String
    let fit: MediaFit

    @State private var loaded = false

    var body: some View {
        ZStack {
            if !loaded { mediaVideoBackdrop }
            MediaImage(url: url, fit: fit, onSuccess: { loaded = true })
        }
    }
}

/// A story video through `MediaVideo` on the pool. A thumbnail (`withGeneratedPoster`) is
/// drawn over the player until the first frame, and a failed video goes back to its still, over
/// `MediaVideo`'s "Video couldn't be loaded." box (T8: a story page shows its still and runs its
/// timer). With no
/// thumbnail a page shows `MediaVideo`'s dark backdrop and spinner rule (T2). A rail tile (`bare`)
/// draws its still beneath a bare `MediaVideo` and never covers it; an image still gives way to the
/// dark backdrop at the first frame, so it never shows around a contained video. After the first
/// frame a page's letterbox is `groundAfterFirstFrame`: black by default (OD-16), #1A1A1A on the
/// inline story's page as on `main` (OD-18).
@MainActor
struct StoryVideoSurface: View {
    let item: StoryItemConfig
    let fit: StoryMediaFit
    var stillFit: StoryMediaFit? = nil
    let poolKey: String
    let priority: PoolPriority
    let muted: Bool
    let playing: Bool
    var suspended = false
    var loop = false
    var groundAfterFirstFrame: Color = .black
    var bare = false
    var usesNegativeCache = false
    let startMs: Int64?
    var onReady: (DigiaVideoPlayer) -> Void = { _ in }
    var onEnded: () -> Void = {}
    var onFailure: () -> Void = {}
    /// Called before `onFailure`: whether the failure cannot heal (it reported health).
    var onFailureUnrecoverable: (Bool) -> Void = { _ in }
    var onLost: () -> Void = {}
    var onMutedByOther: () -> Void = {}

    @State private var firstFrameShown = false
    @State private var failed = false
    @Environment(\.digiaVideoPosters) private var videoPosters

    var body: some View {
        let item = item.withGeneratedPoster(videoPosters)
        ZStack {
            if bare {
                // While the video shows its frames an image still goes: a contain fit
                // letterboxes the video, and the image would show in the letterbox. The tile's
                // ground stays: an authored colour, else the dark backdrop (OD-18).
                if firstFrameShown, !failed, case .image = item.thumbnail {
                    mediaVideoBackdrop
                } else {
                    StoryThumbnailStill(item: item, fitOverride: stillFit)
                }
            }
            MediaVideo(
                url: item.url,
                fit: fit.toMediaFit,
                loop: loop,
                muted: muted,
                autoplay: playing,
                suspended: suspended,
                groundAfterFirstFrame: groundAfterFirstFrame,
                bare: bare,
                playerKey: poolKey,
                poolPriority: priority,
                // The thumbnail covers the player until its first frame, under the engine's spinner:
                // a video waiting for the network shows the spinner over it.
                cover: !bare && !firstFrameShown && item.thumbnail != nil
                    ? AnyView(StoryThumbnailStill(item: item, fitOverride: stillFit)) : nil,
                startMs: startMs,
                onFirstFrame: { firstFrameShown = true },
                onReady: onReady,
                onLost: {
                    firstFrameShown = false
                    onLost()
                },
                onEnded: onEnded,
                onFailure: {
                    failed = true
                    onFailure()
                },
                onFailureUnrecoverable: onFailureUnrecoverable,
                usesNegativeCache: usesNegativeCache,
                onMutedByOther: onMutedByOther
            )
            if failed {
                StoryThumbnailStill(item: item, fitOverride: stillFit)
            }
        }
    }
}

private let storyRailPollInterval: UInt64 = 100_000_000
/// A playing card whose playhead does not move for this long is given up on. Buffering is limited
/// by the card's own time instead (`StoryThumbnailVideo.startDriver`).
private let storyRailStallLimit: TimeInterval = 10
private let storyRailSeekRevealTolerance: Int64 = 250

/// A playing rail video and its take-turns window: from the authored start, for the authored
/// length (or to the end), then the turn passes on, or loops in place when the rail says so.
/// A start the video never reaches falls back to 0 once. A refused borrow or an evicted holder
/// skips the turn (`onSkipped`); only a real failure removes the card (`onFailed`).
@MainActor
private struct StoryThumbnailVideo: View {
    let item: StoryItemConfig
    let poolKey: String
    let usesNegativeCache: Bool
    let repeatWindow: Bool
    let fallbackDurationMs: Int
    let onWindowCompleted: @MainActor () -> Void
    let onFailed: @MainActor () -> Void
    let onSkipped: @MainActor () -> Void
    let holding: () -> Bool

    @State private var driver: Task<Void, Never>?
    @State private var unrecoverable = false
    @State private var failureWait: Task<Void, Never>?
    @State private var player: DigiaVideoPlayer?
    @State private var startMs: Int64 = 0
    @State private var startRevalidated = false
    @State private var retriedAtZero = false
    @State private var completed = false
    /// A window-start seek is on its way: the playhead still reads the old window.
    @State private var seeking = false
    /// Set when the card unmounts: a late poll belongs to a torn-down turn and stays silent.
    @State private var gone = false

    private var authoredStartMs: Int64 { max(item.thumbnailPlayback.startTimeMs, 0) }
    private var windowMs: Int64? {
        item.thumbnailPlayback.durationMode == .fixed ? item.thumbnailPlayback.durationMs : nil
    }

    var body: some View {
        StoryVideoSurface(
            item: item,
            fit: item.thumbnailBoxFit,
            poolKey: poolKey,
            // A rail card is Stage 2 like any other video on screen (OD-24): no rank of its own.
            priority: .onScreen,
            muted: true,
            playing: true,
            // A lone full window from 0 loops natively; any other window ends through the driver.
            loop: repeatWindow && item.thumbnailPlayback.durationMode == .full && authoredStartMs == 0,
            bare: true,
            usesNegativeCache: usesNegativeCache,
            startMs: authoredStartMs,
            onReady: { ready in
                failureWait?.cancel()
                player = ready
                startDriver(ready)
            },
            onEnded: { windowEnded() },
            onFailure: {
                stopDriver()
                guard !gone else { return }
                if unrecoverable {
                    // Failed for good (it reported health): skipped for the session.
                    onFailed()
                    return
                }
                waitThenHandOver()
            },
            onFailureUnrecoverable: { unrecoverable = $0 },
            onLost: {
                stopDriver()
                if !gone { onSkipped() }
            }
        )
        .onAppear {
            gone = false
            startMs = authoredStartMs
            // A video that shows no first frame within the card's time is handed over like one
            // that failed and may heal. The first frame (`onReady`) ends this wait.
            if storyThumbnailFailureWaitMs(item, fallbackDurationMs: fallbackDurationMs) > 0 {
                waitThenHandOver()
            }
        }
        .onDisappear {
            gone = true
            stopDriver()
            failureWait?.cancel()
        }
    }

    /// May heal (network, 5xx, a stall): keep the turn for the card's time, then hand over; the
    /// card's next turn opens it again.
    private func waitThenHandOver() {
        let waitMs = storyThumbnailFailureWaitMs(item, fallbackDurationMs: fallbackDurationMs)
        failureWait?.cancel()
        failureWait = Task { @MainActor in
            // The story timers' clock: the YAML driver's fake one in tests.
            let nanoseconds = UInt64(max(waitMs, 0)) * 1_000_000
            if let sleep = StoryPageTimer.tickSleepForTesting {
                try? await sleep(nanoseconds)
            } else {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled, !gone else { return }
            onWindowCompleted()
        }
    }

    private func windowEnded() {
        guard !completed, !gone, !holding(), let player else { return }
        // A start past the end of a short video: from the top, once.
        if !retriedAtZero, startMs > 0, !startRevalidated {
            retriedAtZero = true
            startMs = 0
            seek(player, to: 0, thenPlay: true)
            return
        }
        if repeatWindow {
            seek(player, to: startMs, thenPlay: true)
            return
        }
        completed = true
        stopDriver()
        onWindowCompleted()
    }

    private func startDriver(_ video: DigiaVideoPlayer) {
        stopDriver()
        let player = video.avPlayer
        driver = Task { @MainActor in
            var lastPosition = milliseconds(player.currentTime())
            var lastProgressAt = MonotonicClock.nowSeconds()
            var bufferingSince: TimeInterval?
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: storyRailPollInterval)
                guard !Task.isCancelled, !gone else { return }
                if seeking { continue }
                let position = milliseconds(player.currentTime())
                let duration = player.currentItem.map { milliseconds($0.duration) } ?? 0
                if !startRevalidated, duration > 0 {
                    startRevalidated = true
                    if startMs > 0, startMs >= duration, !retriedAtZero {
                        retriedAtZero = true
                        startMs = 0
                        seek(video, to: 0, thenPlay: true)
                        lastProgressAt = MonotonicClock.nowSeconds()
                        continue
                    }
                }
                let now = MonotonicClock.nowSeconds()
                // Buffering is not a stall, but it does not hold the turn longer than the card's
                // time: the engine's own give-up on a stall is not relied on.
                if player.storyWaitingForData {
                    // On the story timers' clock, as `waitThenHandOver` waits: the card's time.
                    let storyNow = StoryPageTimer.clock
                    let since = bufferingSince ?? storyNow
                    bufferingSince = since
                    let waitMs = storyThumbnailFailureWaitMs(item, fallbackDurationMs: fallbackDurationMs)
                    if waitMs > 0, storyNow - since >= TimeInterval(waitMs) / 1_000 {
                        stopDriver()
                        onWindowCompleted()
                        return
                    }
                } else {
                    bufferingSince = nil
                }
                if position != lastPosition {
                    lastPosition = position
                    lastProgressAt = now
                } else if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                    lastProgressAt = now
                } else if player.rate > 0, now - lastProgressAt >= storyRailStallLimit {
                    if !retriedAtZero, startMs > 0 {
                        // A start the video never reaches (deeper than its frames): from the top.
                        retriedAtZero = true
                        startMs = 0
                        seek(video, to: 0, thenPlay: true)
                        lastProgressAt = now
                        continue
                    }
                    stopDriver()
                    // A stall may heal: wait the card's time, hand over, try again next turn.
                    waitThenHandOver()
                    return
                }
                let reachedStart = startMs == 0 || position + storyRailSeekRevealTolerance >= startMs
                if reachedStart, let windowMs, position - startMs >= windowMs {
                    windowEnded()
                    if completed { return }
                }
            }
        }
    }

    private func seek(_ video: DigiaVideoPlayer, to ms: Int64, thenPlay: Bool) {
        seeking = true
        video.avPlayer.seek(to: CMTime(value: ms, timescale: 1_000), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            Task { @MainActor in
                seeking = false
                if thenPlay, !gone { video.play() }
            }
        }
    }

    private func stopDriver() {
        driver?.cancel()
        driver = nil
    }

    private func milliseconds(_ time: CMTime) -> Int64 {
        guard time.isNumeric, time.seconds.isFinite else { return 0 }
        return Int64(time.seconds * 1_000)
    }
}

/// A failed card's wait under the owner rule: its fixed thumbnail window, else the story default.
func storyThumbnailFailureWaitMs(_ item: StoryItemConfig, fallbackDurationMs: Int) -> Int {
    let playback = item.thumbnailPlayback
    if playback.durationMode == .fixed, let fixed = playback.durationMs { return Int(fixed) }
    return fallbackDurationMs
}
