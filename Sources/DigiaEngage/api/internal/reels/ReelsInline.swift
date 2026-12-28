import Combine
import SwiftUI
internal import DigiaVideoEngine

/// What a reels entry that sits in a slot needs from the reels surface (reels plan I8; Android `ReelsInlineHost`): the
/// entry's reels, whether its player is open, and how a tap opens the player. The `canvas` card's rail widget carries no
/// reel list, so the card's host provides this (``EnvironmentValues/reelsInlineHost``), as the story widget's opener comes
/// from its host. Where nothing provides it (every other campaign type) the rail widget draws nothing.
///
/// `open` is the seam of `Action.openReels`: it opens the player at the reel `index` (clamped there, P7) and returns
/// whether one opened. `handedOver` is the player the rail tile holds and hands over (P11), nil when it holds none.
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

/// Provides ``EnvironmentValues/reelsInlineHost`` for `payload`'s entry (a `canvas` card): its reels are read from the entry's
/// snapshot, so the card's rail and the player play one list. Redraws when the player opens, closes or finishes joining a handover.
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

/// The slot of a reels `inSlot` entry (D16): ``ReelsInSlotPlayer``, the reels player at the slot's size. It never opens a
/// full-screen player: the slot is the player. Nothing is drawn for an entry with no reels.
@MainActor
struct InlineReelsView: View {
    let config: InlineReelsSlotConfig
    let payload: CEPTriggerPayload

    var body: some View {
        if let showing = SDKInstance.shared.reelsSurface.slotShowing(payload) {
            ReelsInSlotPlayer(showing: showing)
                .environment(\.digiaCampaignKey, payload.campaignKey)
                .environment(\.digiaVariables, showing.variables)
        } else {
            ShieldRenderFailureView(surface: .reels, payload: payload)
        }
    }
}

/// What an `inSlot` entry's player needs from its entry (D16; Android `ReelsSlotShowing`): its reels, its player settings and
/// the campaign's variables for its overlay's actions.
struct ReelsSlotShowing {
    let reels: [Reel]
    let player: ReelsPlayerConfig
    let variables: VariableContext
    /// The slot height over its width the campaign sets (D17), nil when it sets none (full width at 9:16).
    var heightPerWidth: CGFloat?
    /// D25: the entry's `adaptToSlotHeight` flag; the slot then takes the height its host offers (see ``reelsSlotHeight``).
    var adaptsToSlotHeight = false
    /// The numbers of the entry's showing (I9), nil when the entry has no snapshot.
    var stats: ReelsShowingStats?
    /// What the entry keeps across the slot view's own life (D24-r1-03): the settled reel, its playhead and the D23 flags.
    var memory = ReelsSlotMemory()
    /// A tap on an overlay or chrome element of reel `page` (the slot's one click path, ``ReelsSurface/reportClick``).
    var onAction: (_ page: Int, _ request: CampaignCanvasActionRequest) -> Void = { _, _ in }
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

// MARK: - The inSlot player

/// Which `inSlot` player may hold players right now (Android `ReelsSlotTurn`). Two `inSlot` campaigns on one screen would
/// hold up to six players, past the pool's size, so one slot plays at a time: the one that wanted to play first keeps its turn
/// until it no longer does, then another that wants it takes it; a tap on a slot that wants to play takes the turn at once
/// (a visible slot never ignores a tap). The others show their posters.
@MainActor
final class ReelsSlotTurn: ObservableObject {
    static let shared = ReelsSlotTurn()

    /// The slot that holds the turn, nil when none does.
    @Published private(set) var holder: ObjectIdentifier?

    func claim(_ slot: AnyObject) { if holder == nil { holder = ObjectIdentifier(slot) } }
    func release(_ slot: AnyObject) { release(ObjectIdentifier(slot)) }
    func release(_ slot: ObjectIdentifier) { if holder == slot { holder = nil } }
    func take(_ slot: AnyObject) { holder = ObjectIdentifier(slot) }
    func reset() { holder = nil }
}

/// The action of a slot state's release, set by the slot view on the main actor and run on it by the state's `deinit`.
@MainActor
final class ReelsSlotTeardown {
    private var action: (@MainActor () -> Void)?

    func set(_ action: @escaping @MainActor () -> Void) { self.action = action }

    func run() { action?() }
}

/// What one slot player instance reports into the entry's stats: its callbacks count only while it owns the visit. Two players of
/// one entry can be alive together for a moment (an animated swap, a row reloaded with a fade); the old one must not feed the new
/// owner's visit (its playhead, its wraps, its frame losses).
@MainActor
final class ReelsSlotObserver: ReelsPlayerObserver {
    private let stats: ReelsShowingStats
    private let owner: Int
    private weak var slot: ReelsSlotState?

    init(stats: ReelsShowingStats, slot: ReelsSlotState) {
        self.stats = stats
        self.owner = slot.owner
        self.slot = slot
    }

    private var owns: Bool { stats.isSlotOwner(owner) }

    func onVisit(_ page: Int) { if owns { stats.onVisit(page) } }
    func onFirstFrame(_ page: Int) { if owns { stats.onFirstFrame(page) } }
    func onFrameLost(_ page: Int) { if owns { stats.onFrameLost(page) } }
    func onFailedLanded(_ page: Int) {
        // A settled page can fail during composition while the slot is still out of sight.
        guard owns, slot?.eligible == true else { return }
        stats.slotActive()
        stats.onFailedLanded(page)
    }
    func onPlayingChanged(_ page: Int, playing: Bool) { if owns { stats.onPlayingChanged(page, playing: playing) } }
    func onSeek(_ page: Int) { if owns { stats.onSeek(page) } }
    func onProgress(_ page: Int, positionMs: Int64, durationMs: Int64?) {
        if owns { stats.onProgress(page, positionMs: positionMs, durationMs: durationMs) }
    }
    func onMuted(_ muted: Bool) { if owns { stats.onMuted(muted) } }
}

/// The play rule of one `inSlot` player (D16), kept out of the view so it is tested without a screen: the slot plays when at
/// least half of it is visible and the app is in front (`exposed`), nothing covers it, it has started (not metered, or tapped)
/// and it holds the slot turn. While idle it holds no player; the player resumes the settled reel where it was.
@MainActor
final class ReelsSlotState: ObservableObject {
    private let turn: ReelsSlotTurn
    private var holderWatch: AnyCancellable?
    private static var tokens = 0

    /// Names this slot player to the entry's stats: its visit is its own, and ends when this state is released (O50).
    let owner: Int
    /// What the entry does when this state is released: ends the visit it owns (set by the slot view). Its own box, because
    /// `deinit` is nonisolated and only holds the reference.
    let teardown = ReelsSlotTeardown()

    @Published var exposed = false { didSet { settle() } }
    @Published var covered = false { didSet { settle() } }
    @Published var metered = false { didSet { settle() } }
    /// A metered link waits for a tap: the first one starts the slot (with sound).
    @Published private(set) var tapped = false
    @Published private(set) var holdsTurn = false

    init(turn: ReelsSlotTurn = .shared) {
        self.turn = turn
        Self.tokens += 1
        owner = Self.tokens
        holderWatch = turn.$holder.sink { [weak self] holder in
            guard let self else { return }
            holdsTurn = holder == ObjectIdentifier(self)
            // The turn came free: a slot that wants it takes it (a turn later: the holder is changing right now).
            if holder == nil { Task { @MainActor [weak self] in self?.settle() } }
        }
    }

    /// The last release may run off the main actor (`assumeIsolated` would trap there): give the turn back on it, at once when
    /// already there.
    deinit {
        let turn = turn, id = ObjectIdentifier(self), teardown = teardown
        if Thread.isMainThread {
            MainActor.assumeIsolated { turn.release(id); teardown.run() }  // trap-safe: checked main thread just above
        } else {
            Task { @MainActor in turn.release(id); teardown.run() }
        }
    }

    /// Poster only, no player and no download, until the first tap on a metered link.
    var started: Bool { !metered || tapped }
    /// Nothing keeps the slot from being seen: the slot's own tap may take the turn.
    var eligible: Bool { exposed && !covered }
    var wantsToPlay: Bool { eligible && started }
    /// The slot holds players and plays.
    var active: Bool { wantsToPlay && holdsTurn }

    /// The slot's part of a tap (the sound is the player's): take the turn when visible, start a metered slot.
    /// Returns whether the slot was playing before the tap (the sound toggles only then).
    @discardableResult
    func tap() -> Bool {
        let wasActive = active
        if eligible { turn.take(self) }
        if !started { tapped = true }
        settle()
        return wasActive
    }

    private func settle() {
        if wantsToPlay { turn.claim(self) } else { turn.release(self) }
    }
}

/// The shape of the `inSlot` player: full width, at the height the campaign sets (D17) or else 9:16, and never taller than the
/// height the slot offers (the slot's own shape wins when it gives less, O24; a host that fixes a smaller height caps the
/// campaign's). A SwiftUI proposal cannot tell a height the host fixed from the room a stack has left, so a slot never takes more
/// than its own height (Android's fixed-height slot may be taller: a recorded difference). An unbounded host (a scroll view)
/// keeps the campaign's height.
///
/// D25 `adaptToSlotHeight` on: the slot takes the OFFERED height when it is finite, so it can be TALLER than the campaign's
/// height. SwiftUI cannot tell a height the host fixed from the room a stack proposes, so a slot in a stack takes the room left
/// over. An unbounded offer keeps the campaign's height. On iOS 15 (no `Layout`) the flag is ignored: the aspect-ratio fallback
/// below cannot read the offered height, so it keeps today's size.
private struct ReelsSlotFrame<Content: View>: View {
    var heightPerWidth: CGFloat?
    var adaptToSlotHeight = false
    @ViewBuilder let content: Content

    var body: some View {
        if #available(iOS 16, *) {
            ReelsSlotLayout(heightPerWidth: heightPerWidth, adaptToSlotHeight: adaptToSlotHeight) { content }
        } else {
            Color.clear.aspectRatio(1 / (heightPerWidth ?? reelsSlotDefaultHeightPerWidth), contentMode: .fit)
                .frame(maxWidth: .infinity).overlay { content }
        }
    }
}

/// The slot's height over its width when the campaign sets none: 9:16.
private let reelsSlotDefaultHeightPerWidth: CGFloat = 1 / 0.5625

@available(iOS 16, *)
private struct ReelsSlotLayout: Layout {
    var heightPerWidth: CGFloat?
    var adaptToSlotHeight = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 360
        let height = reelsSlotHeight(width: width, offeredHeight: proposal.height, heightPerWidth: heightPerWidth,
            adaptToSlotHeight: adaptToSlotHeight)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// The height of a slot `width` wide: the campaign's (`heightPerWidth`, D17) or else 9:16, unless the slot offers less. An
/// unbounded offer (nil, or infinite: a scroll view) keeps the whole height. The old 9:16 cap goes away when the campaign sets one.
///
/// `adaptToSlotHeight` (D25) on: a finite offer is the height, larger or smaller than the campaign's (never negative); an
/// unbounded one still keeps the campaign's. Off is the rule above, unchanged.
func reelsSlotHeight(
    width: CGFloat, offeredHeight: CGFloat?, heightPerWidth: CGFloat? = nil, adaptToSlotHeight: Bool = false
) -> CGFloat {
    let wanted = width * (heightPerWidth ?? reelsSlotDefaultHeightPerWidth)
    guard let offeredHeight, offeredHeight.isFinite else { return wanted }
    return max(adaptToSlotHeight ? offeredHeight : min(offeredHeight, wanted), 0)
}

/// The `inSlot` player (D16): the full-screen player's session, plan, pager, page and seek bar at the slot's size
/// (``ReelsPlayer`` in its embedded mode), never full screen and with no close. Swiping up or down inside the slot changes
/// reels (at the first and last reel the drag passes to the host), a tap toggles the sound, and the reel's overlay and the
/// seek bar show inside the slot. It always starts muted, whatever the campaign says: it plays by itself inside a scrolling page.
///
/// It plays once at least half of the slot is visible and nothing covers it (``ReelsSlotState``), and holds no player below
/// that (D6). On a metered network it shows the poster only until the person taps; that tap plays with sound.
@MainActor
struct ReelsInSlotPlayer: View {
    let showing: ReelsSlotShowing

    @Environment(\.mediaCoverExempt) private var coverExempt
    @Environment(\.storySlowNetwork) private var slowOverride
    @ObservedObject private var coverState = MediaCoverState.shared
    @StateObject private var slot = ReelsSlotState()
    @State private var underPresented = false
    /// Re-reads the network class while the slot is on screen.
    @State private var networkPoll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var network: any SlowNetworkSource { reelsSlowSource(override: slowOverride) }

    /// The entry's numbers run while the slot is composed (even below the fold), as a visit that is no player open; a slot has
    /// no player to close, so it hands no dismiss. A disappearance (a host cover, a tab switch) is idle: the visit stays open
    /// (O50). It ends when the host really tears the slot down (the state is released) or the entry ends.
    private var slotHost: ReelsPlayerHost {
        var host = ReelsPlayerHost()
        host.observer = showing.stats.map { ReelsSlotObserver(stats: $0, slot: slot) }
        host.onAction = showing.onAction
        host.onPlayerAppeared = { [stats = showing.stats, owner = slot.owner] in stats?.slotShown(owner: owner) }
        host.onSlotActive = { [stats = showing.stats] in stats?.slotActive() }
        return host
    }

    var body: some View {
        let covered = underPresented || coverState.covered(exempt: coverExempt)
        var config = showing.player
        config.startMuted = true
        return ReelsSlotFrame(heightPerWidth: showing.heightPerWidth, adaptToSlotHeight: showing.adaptsToSlotHeight) {
            ReelsPlayer(
                reels: showing.reels, startIndex: 0, config: config, host: slotHost,
                embedded: ReelsEmbedded(
                    active: slot.active, exposed: slot.eligible, started: slot.started, tap: { [slot] in slot.tap() }),
                memory: showing.memory)
        }
        .background(SlotExposureReader(onChange: { slot.exposed = $0 }, staysThroughInactive: true))
        .background(MediaHostCoverProbe { underPresented = $0 })
        .onChange(of: covered) { slot.covered = $0 }
        .onAppear {
            slot.teardown.set { [stats = showing.stats, owner = slot.owner] in stats?.slotTornDown(owner: owner) }
            slot.covered = covered
            slot.metered = network.isMetered
        }
        .onReceive(networkPoll) { _ in
            let next = network.isMetered
            if next != slot.metered { slot.metered = next }
        }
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
    /// D31: false keeps every tile on its still (no tile plays, borrows or warms a player); a tap still opens the player.
    var playVideoCards = true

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
                        holdForHandover: host.handoverPending,
                        playVideos: playVideoCards
                    ) { index, handover in
                        _ = host.open(index, handover.map { ReelsHandedOver(index: index, handover: $0) })
                    }
                }
            }
        }
    }
}

/// A reel as a rail tile: a video with its poster as the still (P10) and a fixed turn of ``reelsRailTileMs``; an image reel
/// (D17) is an image tile for the same turn, which plays nothing and so has nothing to hand over.
func reelRailItem(_ reel: Reel) -> StoryItemConfig {
    if let imageUrl = reel.imageUrl {
        return StoryItemConfig(type: .image, url: reelsMediaLink(imageUrl), duration: reelsRailTileMs)
    }
    let poster = reelPoster(reel)
    return StoryItemConfig(
        type: .video,
        url: reelsMediaLink(reel.videoUrl),
        duration: nil,
        thumbnailPlayback: StoryThumbnailPlaybackConfig(
            startTimeMs: 0, durationMode: .fixed, durationMs: Int64(reelsRailTileMs)),  // trap-safe: a constant
        thumbnail: poster.url.map {
            .image(
                source: $0, fit: .cover,
                placeholder: poster.blurHash.map { ImagePlaceholder(type: .blurhash, blurHash: $0) })
        },
        // D20: the rail tile draws this ahead of the poster above; the player's page never reads it.
        railPosterUrl: reel.railPosterUrl)
}
