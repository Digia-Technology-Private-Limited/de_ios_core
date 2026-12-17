import SwiftUI
internal import DigiaVideoEngine

/// What a reels entry that sits in a slot needs from the reels surface (reels plan I8; Android `ReelsInlineHost`): the
/// entry's reels, whether its player is open, and how a tap opens the player. The `canvas` card's rail widget carries no
/// reel list, so the card's host provides this (``EnvironmentValues/reelsInlineHost``), as the story widget's opener comes
/// from its host. Where nothing provides it (every other campaign type) the rail widget draws nothing.
///
/// `open` is the seam of `Action.openReels`: it opens the player at the reel `index` (clamped there, P7) and returns
/// whether one opened. `handedOver` is the player the preview or tile holds and hands over (P11), nil when it holds none.
struct ReelsInlineHost {
    let reels: [Reel]
    /// This entry's player is open.
    let playerOpen: Bool
    /// The player is open with a handover its start page has not yet joined: a tile that handed its player over keeps
    /// its turn and its player until it has (P11, P4r2-01).
    let handoverPending: Bool
    let open: @MainActor (_ index: Int, _ handedOver: ReelsHandedOver?) -> Bool
}

private struct ReelsInlineHostKey: EnvironmentKey {
    static let defaultValue: ReelsInlineHost? = nil
}

extension EnvironmentValues {
    /// The reels entry the content is drawn for; nil in every other campaign type.
    var reelsInlineHost: ReelsInlineHost? {
        get { self[ReelsInlineHostKey.self] }
        set { self[ReelsInlineHostKey.self] = newValue }
    }
}

/// Provides ``EnvironmentValues/reelsInlineHost`` for `payload`'s entry: its reels are read from the entry's snapshot, so
/// the slot and the player play one list. Redraws when the player opens, closes or finishes joining a handover.
@MainActor
struct ReelsInlineHostScope<Content: View>: View {
    let payload: CEPTriggerPayload
    @ObservedObject private var surface: ReelsSurface
    private let content: Content

    init(
        payload: CEPTriggerPayload, surface: ReelsSurface = SDKInstance.shared.reelsSurface,
        @ViewBuilder content: () -> Content
    ) {
        self.payload = payload
        _surface = ObservedObject(wrappedValue: surface)
        self.content = content()
    }

    var body: some View {
        content.environment(\.reelsInlineHost, host)
    }

    private var host: ReelsInlineHost? {
        guard let reels = surface.inlineReels(payload) else { return nil }
        let own = surface.holds(payload)
        let payload = payload
        return ReelsInlineHost(
            reels: reels, playerOpen: own, handoverPending: own && surface.handoverPending,
            open: { index, handedOver in
                SDKInstance.shared.openReelsFromEntry(payload, index: index, handedOver: handedOver)
            })
    }
}

/// The slot of a reels `inSlot` entry: ``ReelsInSlotPreview`` over the entry's reels. Nothing is drawn for an entry with
/// no reels.
@MainActor
struct InlineReelsView: View {
    let config: InlineReelsSlotConfig
    let payload: CEPTriggerPayload

    var body: some View {
        ReelsInlineHostScope(payload: payload) { ReelsInSlotPreviewHost() }
            .environment(\.digiaCampaignKey, payload.campaignKey)
    }
}

private struct ReelsInSlotPreviewHost: View {
    @Environment(\.reelsInlineHost) private var host

    var body: some View {
        if let host { ReelsInSlotPreview(host: host) }
    }
}

/// Whether the `inSlot` preview plays: at least half of it is visible (`exposed`), nothing covers it, the player is not
/// open and the network is not metered (D6: the poster only on a metered network). While the player is open the preview
/// holds no player of its own: the player's start page has taken the one it held (P11), and on a LOW-class phone a second
/// decoder is not there to spare.
func reelsPreviewPlays(exposed: Bool, covered: Bool, playerOpen: Bool, metered: Bool) -> Bool {
    exposed && !covered && !playerOpen && !metered
}

/// Whether the `inSlot` preview has its video mounted: while it plays, and while a handover of its player is pending (P11),
/// however it is covered meanwhile: the preview never falls back to its poster under the opening player.
func reelsPreviewShowsVideo(plays: Bool, handoverPending: Bool, handedOver: Bool) -> Bool {
    plays || (handoverPending && handedOver)
}

/// How long a rail tile plays before the next one takes its turn: the story rail's default thumbnail duration (5 s).
let reelsRailTileMs = 5_000

/// The largest spacing or corner radius, in points, a rail draws: a huge authored number must not size a tile or a gap out
/// of the row.
let reelsRailMaxPoints: CGFloat = 500
private let reelsRailMinRatio: CGFloat = 0.1
private let reelsRailMaxRatio: CGFloat = 10

/// A rail widget's settings as drawn: the authored values clamped (a non-finite one falls back to the default).
struct ReelsRailMetrics: Equatable {
    let aspectRatio: CGFloat
    let spacing: CGFloat
    let cornerRadius: CGFloat

    init(aspectRatio: CGFloat, spacing: CGFloat, cornerRadius: CGFloat) {
        func clamped(_ value: CGFloat, _ range: ClosedRange<CGFloat>, fallback: CGFloat) -> CGFloat {
            value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
        }
        self.aspectRatio = clamped(aspectRatio, reelsRailMinRatio...reelsRailMaxRatio, fallback: 0.5625)
        self.spacing = clamped(spacing, 0...reelsRailMaxPoints, fallback: 12)
        self.cornerRadius = clamped(cornerRadius, 0...reelsRailMaxPoints, fallback: 12)
    }
}

// MARK: - The inSlot preview

/// The shape of the `inSlot` preview: full width at 9:16, and never taller than the height the slot offers (the slot's own
/// shape wins when it gives less, O24). A SwiftUI proposal cannot tell a height the host fixed from the room a stack has
/// left, so the preview never takes more than 9:16.
private struct ReelsPreviewFrame<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        if #available(iOS 16, *) {
            ReelsPreviewLayout { content }
        } else {
            Color.clear.aspectRatio(0.5625, contentMode: .fit).frame(maxWidth: .infinity).overlay { content }
        }
    }
}

@available(iOS 16, *)
private struct ReelsPreviewLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 360
        let height = reelsPreviewHeight(width: width, offeredHeight: proposal.height)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// The height of a preview `width` wide: 9:16, unless the slot offers less.
func reelsPreviewHeight(width: CGFloat, offeredHeight: CGFloat?) -> CGFloat {
    let natural = width / 0.5625
    guard let offeredHeight, offeredHeight.isFinite else { return natural }
    return max(min(offeredHeight, natural), 0)
}

/// The preview of reel 0 in an `inSlot` slot (P6): the reel's poster, and its video muted and looping, cropped to the slot,
/// once at least half of the slot is visible and the network is not metered. **Video only (O13): no overlay, no chrome, no
/// mute control, no seek bar.** A tap opens the player at reel 0; when the preview plays, the open hands its player over
/// (the player's page joins it under the same pool key and keeps its playhead).
@MainActor
struct ReelsInSlotPreview: View {
    let host: ReelsInlineHost

    @Environment(\.digiaCampaignKey) private var campaignKey
    @Environment(\.mediaServices) private var services
    @Environment(\.mediaCoverExempt) private var coverExempt
    @Environment(\.storySlowNetwork) private var slowOverride
    @ObservedObject private var coverState = MediaCoverState.shared
    @State private var exposed = false
    @State private var underPresented = false
    @State private var metered = false
    @State private var frameShown = false
    @State private var failed = false
    /// The last tap handed the preview's player to the player it opened: the video stays until the player's page has joined it.
    @State private var handedOver = false
    /// Re-reads the network class while the preview is on screen.
    @State private var networkPoll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var network: any SlowNetworkSource { slowOverride ?? PathSlowNetworkSource.shared }

    var body: some View {
        if let reel = host.reels.first {
            let covered = underPresented || coverState.covered(exempt: coverExempt)
            let plays = reelsPreviewPlays(
                exposed: exposed, covered: covered, playerOpen: host.playerOpen, metered: metered)
            let showsVideo = reelsPreviewShowsVideo(plays: plays, handoverPending: host.handoverPending, handedOver: handedOver)
            let poster = reelPoster(reel)
            ReelsPreviewFrame {
                ZStack {
                    mediaVideoBackdrop
                    if let url = poster.url, !showsVideo || reelPosterVisible(firstFrame: frameShown, failed: failed) {
                        // A cover image reports the size of its crop: it is an overlay of a clear frame-sized view, so it
                        // can never grow the preview (the reels page's rule, P3i-r1-02).
                        Color.clear
                            .overlay { MediaImage(url: url, fit: .cover, blurHash: poster.blurHash) }
                            .clipped()
                            .accessibilityIdentifier("ReelsPreviewPoster")
                    }
                    if showsVideo { video(reel) }
                }
                .clipped()
            }
            .contentShape(Rectangle())
            .onTapGesture { open(reel, playing: plays) }
            .background(SlotExposureReader { exposed = $0 })
            .background(MediaHostCoverProbe { underPresented = $0 })
            .onChange(of: host.handoverPending) { if !$0 { handedOver = false } }
            .onAppear { metered = network.isMetered }
            .onReceive(networkPoll) { _ in
                let next = network.isMetered
                if next != metered { metered = next }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Watch reels")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default) { open(reel, playing: plays) }
            .accessibilityIdentifier("ReelsInSlotPreview")
        }
    }

    /// The preview's video, borrowed under the player's own key for reel 0 so the player's page can join it.
    private func video(_ reel: Reel) -> some View {
        MediaVideo(
            url: reel.videoUrl,
            fit: .cover,
            loop: true,
            muted: true,
            autoplay: true,
            bare: true,
            playerKey: reelsPoolKey(namespace: campaignKey, index: 0),
            poolPriority: .onScreen,
            onFirstFrame: { frameShown = true },
            onLost: { frameShown = false },
            onFailure: { failed = true },
            // P2: the preview opts in to the session negative cache, as the player does.
            usesNegativeCache: true,
            showFailedBox: false
        )
        .onDisappear {
            frameShown = false
            failed = false
        }
    }

    /// A tap opens the player at reel 0. A preview that is playing holds its player: the open takes the engine's handover
    /// of it (one more hold on the key), so the player is never freed between the preview and the player's page.
    private func open(_ reel: Reel, playing: Bool) {
        let handover = storyRailHandover(
            url: mediaUsableURL(reel.videoUrl), playing: playing,
            key: reelsPoolKey(namespace: campaignKey, index: 0), pool: services.videoPool)
        let opened = host.open(0, handover.map { ReelsHandedOver(index: 0, handover: $0) })
        handedOver = opened && handover != nil
    }
}

// MARK: - The rail

/// The reels rail on a `canvas` card (D15): the story rail's own view (its start and stop visibility rule, its take-turns
/// rotation with a fixed window per tile) over the entry's reels, at the widget's settings. A tile is one reel with its
/// poster (P10); a tap on tile k opens the player at reel k, and a tile that is playing hands its player over (P11). The
/// tiles borrow under the player's keys, never the story rail's.
///
/// Nothing is drawn, and nothing can be hit, when the widget's `showRail` is off (an `Action.openReels` element opens the
/// reels instead) or when no host provides reels.
@MainActor
struct ReelsRail: View {
    let showRail: Bool
    let metrics: ReelsRailMetrics

    @Environment(\.reelsInlineHost) private var host
    @Environment(\.digiaCampaignKey) private var campaignKey

    var body: some View {
        if showRail, let host, !host.reels.isEmpty {
            let namespace = campaignKey
            // The rail is a scroll view, so it is hosted at its on-screen size; see UnscaledHostBox.
            UnscaledHostBox { size, scale in
                if size.height.isFinite, size.height > 0 {
                    // A tile is as tall as the widget's own box and its width follows from the ratio, as the story rail's does.
                    StoryRail(
                        items: host.reels.map(reelRailItem),
                        cardWidth: size.height * metrics.aspectRatio,
                        cardHeight: size.height,
                        cardCornerRadius: metrics.cornerRadius * scale,
                        cardSpacing: metrics.spacing * scale,
                        overlayOpen: host.playerOpen,
                        fallbackDurationMs: { _ in reelsRailTileMs },
                        poolKeyOf: { reelsPoolKey(namespace: namespace, index: $0) },
                        usesNegativeCache: true,
                        holdForHandover: host.handoverPending
                    ) { index, handover in
                        _ = host.open(index, handover.map { ReelsHandedOver(index: index, handover: $0) })
                    }
                }
            }
        }
    }
}

/// A reel as a rail tile: a video with its poster as the still (P10) and a fixed turn of ``reelsRailTileMs``.
func reelRailItem(_ reel: Reel) -> StoryItemConfig {
    let poster = reelPoster(reel)
    return StoryItemConfig(
        type: .video,
        url: reel.videoUrl,
        duration: nil,
        thumbnailPlayback: StoryThumbnailPlaybackConfig(
            startTimeMs: 0, durationMode: .fixed, durationMs: Int64(reelsRailTileMs)),
        thumbnail: poster.url.map {
            .image(
                source: $0, fit: .cover,
                placeholder: poster.blurHash.map { ImagePlaceholder(type: .blurhash, blurHash: $0) })
        })
}
