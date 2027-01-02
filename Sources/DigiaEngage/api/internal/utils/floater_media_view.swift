import SwiftUI

internal import Lottie

/// The PIP window's content, shared by both states. This view is only ever a child of the one
/// container in `FloaterSessionView` that animates size and position; it must never itself be
/// swapped for a different view identity between states (see that file's top comment), so the
/// media never re-appears here as an `if expanded` branch.
///
/// Video is a `MediaVideo` borrowing the showing's player from the pool under `videoPlayerKey`,
/// the key `FloaterOrchestrator` already holds for its warm-up: the window joins that held player
/// (same item, same playhead), so growing, collapsing or a remount never restarts it (N2). It is
/// an on-screen borrow, so a full pool makes an extra player rather than refuse (OD-1). Mute, volume
/// and loop are the content's; errors after the window is shown are `MediaVideo`'s (OD-4).
struct FloaterMediaView: View {
    let media: FloaterMediaConfig
    let videoPlayerKey: String
    /// Bumped when the video's player was taken and it is shown again: the `MediaVideo` borrows.
    var videoShowAgain: Int = 0
    /// Whether the video means to play (`FloaterOrchestrator.videoPlayRequested`): the content's
    /// autoplay, then the play/pause control. Nil: the content's autoplay.
    var videoPlayRequested: Bool? = nil
    /// The video is held paused (`FloaterOrchestrator.videoHeld`: a cover over the window, or the
    /// app not active). Held through the `MediaVideo`'s `VideoShowing`, never the player.
    var videoHeld: Bool = false
    let muted: Bool
    let cover: Bool
    let resolvedUrl: String
    /// The orchestrator's already-decoded image, drawn in place of a `WebImage` load.
    var preloadedImage: UIImage? = nil
    var lottieSource: LottieAnimationSource? = nil
    /// Another Digia video took the window's sound: the window shows itself muted.
    var onMutedByOther: () -> Void = {}
    /// The video lost its player (decoder busy, or the pool took it) and is on its still
    /// (`FloaterOrchestrator.windowVideoLost`).
    var onVideoLost: () -> Void = {}
    @Environment(\.digiaVideoPosters) private var videoPosters

    var body: some View {
        switch media.kind {
        case .video:
            // The creator's image (`media.poster`), else the poster generated for this URL.
            let still = videoPosters.still(own: media.poster, forVideoUrl: resolvedUrl)
            MediaVideo(
                url: resolvedUrl,
                fit: cover ? .cover : .contain,
                thumbnailUrl: still?.url,
                blurHash: still?.blurHash,
                loop: media.loop,
                muted: muted,
                volume: media.volume,
                autoplay: videoPlayRequested ?? media.autoplay,
                suspended: videoHeld,
                // The window owns the ground: its own background shows between ready and the first
                // frame (no #1A1A1A backdrop, no spinner: OD-20) and letterboxes the video after
                // it (the expanded background), as on `main`.
                bare: true,
                playerKey: videoPlayerKey,
                poolPriority: .onScreen,
                showAgain: videoShowAgain,
                onLost: onVideoLost,
                onMutedByOther: onMutedByOther
            )
        case .lottie:
            lottieView
        case .image, .gif:
            imageView
        }
    }

    private var lottieView: some View {
        MediaLottie(
            url: resolvedUrl,
            fit: cover ? .cover : .contain,
            loop: media.loop,
            autoplay: media.autoplay,
            preloadedSource: lottieSource
        )
    }

    private var imageView: some View {
        // The orchestrator only reveals the window once its media has loaded into the cache
        // `MediaImage` reads, and drops the campaign outright when it could not, so a failure
        // here is rare, and leaves the box empty.
        MediaImage(url: resolvedUrl, fit: cover ? .cover : .contain)
    }
}
