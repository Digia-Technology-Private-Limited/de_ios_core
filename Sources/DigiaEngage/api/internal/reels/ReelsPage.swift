import SwiftUI
internal import DigiaVideoEngine

/// What the pager tells one page (the page contract I6 fills in; port of Android `ReelsPageInput`). Every field
/// follows the *settled* reel, never the one being passed.
struct ReelsPageInput {
    let reel: Reel
    let index: Int
    let count: Int
    /// Whether this page holds a real player (a page the plan holds a player for, the settled one included; see
    /// ``ReelsWindow/mountsPlayer(_:mounted:)``); otherwise it shows its poster only.
    let mountsPlayer: Bool
    /// The pool rank the page's player must hold; changing it re-ranks the live showing in place (no remount).
    let rank: PoolPriority
    /// This page is the reel on screen.
    let isSettled: Bool
    /// The page may play now: it is the settled reel and nothing covers the player.
    let playing: Bool
    let muted: Bool
    /// The reel replays itself at its end (`loop`, or the last reel under `advance`).
    let loop: Bool
    /// The pool key the player is borrowed under.
    let playerKey: String
    /// The reel is more than two away from the page on screen: draw a lightweight placeholder, keep no decoded
    /// poster and no overlay content (``ReelsWindow/releasesHeavyContent(_:anchor:)``). Never true for a page that
    /// mounts a player.
    let releasesHeavy: Bool
    /// The device's safe area, where the overlay and the chrome may draw (the player reads it once, above the pager).
    var safeInsets = EdgeInsets()
    /// The player on this page was handed over by a rail tile under the same pool key (P11): the
    /// page joins it where it is (it opens with no start of its own, so the playhead is kept) and reports it joined
    /// (``ReelsPageCallbacks/onHandedOverJoined``). True only for the page the open started at.
    var resumeHandedOver = false
    /// The settled page drew its first frame in this open and has not been left since, so a remount of it (the story
    /// layer's view left the window under a `.fullScreen` cover and came back) keeps the playhead: no start of its own.
    var resumesRemount = false
    /// The `inSlot` player's own playhead for ``resumesRemount``: the position the page last reported. The remount starts
    /// there, so it seeks the parked player or another one the pool re-pointed to the key (a lost slot turn) alike; "keep the
    /// parked player's playhead" (a nil start) holds only while that same player is still parked.
    var resumeAtMs: Int64?
    /// Where the person left this reel earlier in the showing (D21b), nil for a reel never left (or one that ended and does not
    /// loop): a player the page borrows anew is put there instead of 0 (the engine defers the first frame until that seek has
    /// landed, so the poster stays up and then the reel plays on from where it was), and an image's timer starts there. A player
    /// the page still holds is not seeked at all.
    var rememberedMs: Int64?
    /// The player may play now: always, in the full-screen player (which keeps its frames while covered); the `inSlot` player only
    /// while the slot is active. An image page has no player to give back, so it counts as shown only while this holds (D17).
    var slotActive = true
}

/// What a page reports to the player (port of Android `ReelsPageCallbacks`).
struct ReelsPageCallbacks {
    /// The page's first-frame state: true once its video drew a frame, false when it lost it or the page unmounted.
    /// Read at every settle by the plan, never remembered from an event.
    let onFirstFrame: (_ shown: Bool) -> Void
    /// A reel that does not loop reached its end.
    let onEnded: () -> Void
    /// The reel failed for good; `kind` is an image's P5 `failure_kind` value, nil for a video (which has none).
    let onFailed: (_ kind: String?) -> Void
    /// The engine took this page's sound away.
    let onMutedByOther: () -> Void
    /// Playhead and length of the page's video, for the accumulators (I9): polled every ``reelsProgressPollMs`` while the
    /// settled reel plays, read once at each stop (pause, cover, background) and once when the first frame draws, and
    /// reported once at every seek (a scrub move, its release, VoiceOver's adjust), also while paused; nil duration
    /// when unknown, and for a live stream.
    var onProgress: (_ positionMs: Int64, _ durationMs: Int64?) -> Void = { _, _ in }
    /// The page marked ``ReelsPageInput/resumeHandedOver`` has taken its hold on the player the rail tile handed over
    /// (it drew a frame, or failed): the tile's hold may go now, and not before (P11).
    var onHandedOverJoined: () -> Void = {}
    /// Whether the page plays now (I9): its own play gate, which a person's pause, hold or scrub, the app in the background, a
    /// cover and a drag past the point where the next reel takes over all say no. Reported at every change, `false` when the page
    /// leaves; it may toggle often.
    var onPlayingChanged: (_ playing: Bool) -> Void = { _ in }
    /// The person moved the playhead (a scrub move, its release, VoiceOver's adjust): sent before the player's own seek, so
    /// the accumulators can tell it from a loop and from watch time (I9).
    var onSeek: () -> Void = {}
    /// The page stopped being the settled one at this playhead and length (D21b); the session remembers it for the next visit.
    /// Not sent when the page has no playhead to report.
    var onLeaving: (_ positionMs: Int64, _ durationMs: Int64?) -> Void = { _, _ in }
}

/// Draws one reel page. The player's default is ``ReelsVideoPage``; ``DefaultReelsPage`` is the minimal page the pager tests use.
typealias ReelsPageContent = @MainActor (ReelsPageInput, ReelsPageCallbacks) -> AnyView

/// The pool key of reel `index` in the campaign `namespace`; the plan and the page borrow under the same key.
func reelsPoolKey(namespace: String?, index: Int) -> String {
    guard let namespace, !namespace.isEmpty else { return "reel-\(index)" }
    return "\(namespace)/reel-\(index)"
}

/// The minimal page: the dark ground or the reel's poster and, on a page that holds a player, the video; an
/// optional `overlay` slot over it. Enough to exercise the pager; the player draws ``ReelsVideoPage``.
///
/// A page that ``ReelsPageInput/releasesHeavy`` draws the ground alone: no poster, no overlay.
struct DefaultReelsPage: View {
    let input: ReelsPageInput
    let callbacks: ReelsPageCallbacks
    var overlay: ((Reel) -> AnyView)?

    @Environment(\.mediaServices) private var services

    var body: some View {
        let poster = input.reel.posterUrl ?? input.reel.poster?.url
        ZStack {
            mediaVideoBackdrop
            if input.mountsPlayer, let videoUrl = input.reel.videoUrl {
                MediaVideo(
                    url: videoUrl,
                    fit: input.reel.fit.toMediaFit,
                    thumbnailUrl: poster,
                    blurHash: input.reel.poster?.blurHash,
                    loop: input.loop,
                    muted: input.muted,
                    autoplay: input.playing,
                    playerKey: input.playerKey,
                    poolPriority: input.rank,
                    onFirstFrame: {
                        callbacks.onFirstFrame(true)
                        if input.resumeHandedOver { callbacks.onHandedOverJoined() }
                    },
                    onLost: { callbacks.onFirstFrame(false) },
                    onEnded: callbacks.onEnded,
                    onFailure: { callbacks.onFailed(nil) },
                    usesNegativeCache: true,
                    onMutedByOther: callbacks.onMutedByOther
                )
                .onDisappear { callbacks.onFirstFrame(false) }
            } else if !input.releasesHeavy, let poster {
                Color.clear.overlay { MediaImage(url: poster, fit: input.reel.fit.toMediaFit) }.clipped()
            }
            if !input.releasesHeavy, let overlay { overlay(input.reel) }
        }
        .onChange(of: input.isSettled) { settled in
            // The leave half of D21b only (this page is the pager tests'): the held player (the neighbour hold keeps the playhead)
            // stays paused where it is, and a reel with no place to resume goes back to 0, paused. It never seeks a player it
            // borrows anew to the remembered place (``ReelsVideoPage`` does, ``ReelsPageInput/rememberedMs``).
            guard !settled, let player = services.videoPool.heldPlayer(for: input.playerKey) else { return }
            let position = player.positionMs
            callbacks.onLeaving(position, player.durationMs)
            if position > 0, reelsResumeMs(positionMs: position, durationMs: player.durationMs, loops: input.loop) == nil {
                player.seek(toMillis: 0)
            }
        }
    }
}
