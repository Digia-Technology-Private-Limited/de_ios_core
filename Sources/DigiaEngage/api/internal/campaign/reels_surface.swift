import Foundation
internal import DigiaVideoEngine

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

/// Which reel opens for `Action.openReels { index }` (reels plan P7): an index out of range opens the
/// nearest valid reel. A tap never fails for data reasons.
enum ReelsOpenIndex {
    static func resolve(_ requested: Int, reelCount: Int) -> Int {
        reelCount <= 0 ? 0 : min(max(requested, 0), reelCount - 1)
    }
}

/// What a tap on an entry canvas did, for the host that sent it (the floater window, the inline card).
enum ReelsEntryTap: Equatable {
    /// Not a reels entry, or a tap without `Action.openReels`: an ordinary tap, with its generic click.
    case notReels
    /// A reels entry's `openReels` tap that opened no player (a blocking surface, an open player, an unreadable
    /// campaign). The host sends no generic click either way (P4r1-03).
    case refused
    /// A reels entry's `openReels` tap that opened the player.
    case opened
}

/// One open of the full-screen player. The surface holds it, not the view: a size change or a scene resize
/// re-lays the same player out, so it is the same open (no second open, no second impression).
@MainActor
final class ReelsPlayerShowing {
    /// Distinguishes this open from the next of the same entry.
    let token: Int64
    /// The entry's own payload: every lifecycle event of the entry carries it.
    let payload: CEPTriggerPayload
    let campaign: CampaignModel
    let config: ReelsConfig
    /// Already clamped (P7).
    let startIndex: Int
    /// True for a `direct` campaign: the player IS the campaign, and closing it ends the campaign.
    let direct: Bool
    let variables: VariableContext
    fileprivate(set) var shownReported = false
    /// The reel whose player a rail tile handed over with this open (P11), kept only when it is
    /// the reel the open starts at; nil for every other open. The player's page for it joins the player where it is.
    let handedOverIndex: Int?
    /// The hold that keeps the handed-over player alive until the page has joined it (the engine's `StoryHandover`).
    private var handover: StoryHandover?

    init(
        token: Int64, payload: CEPTriggerPayload, campaign: CampaignModel, config: ReelsConfig, startIndex: Int,
        direct: Bool, handedOver: ReelsHandedOver? = nil
    ) {
        self.token = token
        self.payload = payload
        self.campaign = campaign
        self.config = config
        self.startIndex = startIndex
        self.direct = direct
        variables = buildVariableContext(schemas: campaign.variableSchemas, cepVars: payload.variables)
        handedOverIndex = handedOver?.index
        handover = handedOver?.handover
    }

    var holdsHandover: Bool { handover != nil }

    /// Gives the handed-over player's hold back (idempotent): the page has joined it, the open ended, or it never came.
    fileprivate func releaseHandover() {
        handover?.release()
        handover = nil
    }
}

/// The player a rail tile hands to the player it opens, and the reel it shows (P11).
struct ReelsHandedOver {
    let index: Int
    let handover: StoryHandover
}

/// The reels surface (reels plan I7; Android `ReelsSurface`). The surface rule decides before ``start(_:)`` runs:
/// `direct` is `.reels`, `floating` is `.floaterCollapsed`, inline is `.inline` (I8).
///
/// **What shows when**
/// - `direct`: ``start(_:)`` opens the player at reel 0 at once. The player is the occupant (`.reels`, blocking);
///   closing it ends the campaign.
/// - `floating`: ``start(_:)`` hands the entry to the story-floater surface (a story-less floater, as gamification's
///   floating entry is). The floater is the occupant until a tap on it (`Action.openReels`) opens the player above
///   it: ``openPlayer(_:requestedIndex:)``. While the player is open it is a `.reels` occupant too (blocking), and
///   the floater is untouched; closing the player returns to the floater as it was. Closing the floater itself
///   follows today's floater rules and ends its player with it (``onFloaterEnded(_:)``).
/// - inline: the entry shows in its slot through the inline machinery the other inline campaigns use (the inline
///   controller's slot, so the slot's occupancy, supersede, cancel and removal are the inline surface's own): the reels
///   player inside the slot for `inSlot` (D16: it never opens a full-screen player), the card with its reels rail for
///   `canvas`. A rail tile's tap opens the player through ``openPlayer(_:requestedIndex:handedOver:)``; when the slot
///   clears, its snapshot and open player end with it (``onInlineEnded(_:)``). The campaign model's `inlineSlotKey` stays nil for reels, so the O17 gates are unchanged.
///
/// **The entry snapshot.** ``start(_:)`` stores the campaign it started with under ``entryKey(_:)``;
/// ``openPlayer(_:requestedIndex:)`` reads it first, so the clamp and the player use the list the entry started
/// with, whatever happened to the bundle or to `liveTestCampaigns` since (a live test leaves that map once it
/// reports shown). A live-test payload never falls back to the campaign store: it carries the published campaign's
/// key, and the store would open the published reels instead of the draft under test. An organic payload falls
/// back to `SDKInstance.findCampaign` only when no snapshot exists. The snapshot is dropped when the entry ends,
/// when a newer live-test send of the same campaign replaces it, and on a user change.
///
/// **Identity.** A payload is a value on iOS: two are the same delivery when they have the same CEP campaign id and
/// the same core-minted presentation id (a live test's has none and is one delivery per id).
///
/// The player is drawn by ``ReelsRenderer`` (mounted in `DigiaHost`). **Resize and background:** iOS has no
/// activity recreate: the open lives here, the session lives with the player's view, and a size change re-pins the
/// pager to the settled page (see ``ReelsPlayer``).
@MainActor
final class ReelsSurface: ObservableObject, CampaignSurface {
    /// How long a handed-over player's hold waits for the player's page to join it before it lets go anyway (a page
    /// that never mounts must not hold the tile's player for ever). Tests shorten it.
    nonisolated(unsafe) static var handoverJoinTimeoutNanoseconds: UInt64 = 2_000_000_000

    /// How long the entry keeps looking as it did after the player's page has joined: the player fades in over it
    /// (``storyFadeInDuration``, and the presentation before it), and a tile that fell back to its poster at the join
    /// would show it through the fade. The engine's hold itself is let go at the join.
    nonisolated(unsafe) static var handoverFadeNanoseconds: UInt64 = 500_000_000

    init(_ sdk: SDKInstance) { self.sdk = sdk }

    private unowned let sdk: SDKInstance

    private struct Entry {
        let payload: CEPTriggerPayload
        let campaign: CampaignModel
    }

    private var entries: [String: Entry] = [:]
    private var tokens: Int64 = 0

    /// The open player, if any. Whenever it changes the old open's handover hold is given back.
    @Published private(set) var player: ReelsPlayerShowing? {
        didSet {
            guard oldValue !== player else { return }
            oldValue?.releaseHandover()
            handoverPending = player?.holdsHandover == true
        }
    }

    /// The open player carries a handover its start page has not yet joined, or has joined but is still fading in over
    /// the entry: a rail that handed a tile over keeps the tile's turn and player until
    /// the player is up (P11, P4r2-01), so the entry never shows its still under the opening player.
    @Published private(set) var handoverPending = false

    /// The key an entry's snapshot is stored under: the live-test cep id for a live-test send, else the campaign
    /// key. A test send and the published campaign share a campaign key, so keying both by it would let one
    /// overwrite the other's.
    func entryKey(_ payload: CEPTriggerPayload) -> String {
        isLiveTestCepId(payload.cepCampaignId) ? payload.cepCampaignId : payload.campaignKey
    }

    func start(_ request: CampaignRequest) -> RoutingVerdict {
        guard case .reels(let config) = request.campaign.config else {
            return request.invalidConfig("campaign has no reels config", cause: "missing_config")
        }
        switch config.entry {
        case .direct: return startDirect(request, config)
        case .floating(let floater): return startFloating(request, floater)
        case .inSlot(let slotKey, _):
            return startInline(request) { sdk.inlineSurface.startReelsSlot(request, InlineReelsSlotConfig(slotKey: slotKey)) }
        case .inlineCanvas(let card):
            return startInline(request) { sdk.inlineSurface.startCanvas(request, card) }
        }
    }

    /// An inline entry takes its slot through the inline surface; the snapshot is stored first so the slot's very first
    /// render reads it.
    private func startInline(_ request: CampaignRequest, _ route: () -> RoutingVerdict) -> RoutingVerdict {
        rememberEntry(request.payload, request.campaign)
        let verdict = route()
        if case .dropped = verdict { forgetEntry(request.payload) }
        return verdict
    }

    /// What the `inSlot` player of `payload`'s entry plays (D16): its snapshot's reels and player settings, and the
    /// campaign's variables for its overlay's actions. Nil when the entry has no reels.
    func slotShowing(_ payload: CEPTriggerPayload) -> ReelsSlotShowing? {
        guard let campaign = entryCampaign(payload), case .reels(let config) = campaign.config, !config.reels.isEmpty else {
            return nil
        }
        var heightPerWidth: CGFloat?
        if case .inSlot(_, let ratio) = config.entry { heightPerWidth = ratio }
        return ReelsSlotShowing(
            reels: config.reels, player: config.player,
            variables: buildVariableContext(schemas: campaign.variableSchemas, cepVars: payload.variables),
            heightPerWidth: heightPerWidth)
    }

    /// The reels an inline entry of `payload` shows (its snapshot), or nil when the entry has none.
    func inlineReels(_ payload: CEPTriggerPayload) -> [Reel]? {
        guard let reels = reelsConfig(payload)?.reels, !reels.isEmpty else { return nil }
        return reels
    }

    private func startDirect(_ request: CampaignRequest, _ config: ReelsConfig) -> RoutingVerdict {
        let payload = request.payload
        rememberEntry(payload, request.campaign)
        guard open(payload, request.campaign, config, startIndex: 0, direct: true) else {
            forgetEntry(payload)
            return request.invalidConfig("the reels player could not be opened", cause: "start_failed")
        }
        return .accepted(payload: payload, kind: .modal)
    }

    private func startFloating(_ request: CampaignRequest, _ floater: FloaterStoryConfig) -> RoutingVerdict {
        let campaign = request.campaign
        let payload = request.payload
        // The story-floater surface wants a floater campaign: the same key, so payloads, caps and analytics stay
        // the campaign's own.
        let entry = CampaignModel(
            id: campaign.id,
            campaignKey: campaign.campaignKey,
            campaignType: "floater",
            config: .floaterStory(floater),
            targetScreenNames: campaign.targetScreenNames,
            variableSchemas: campaign.variableSchemas,
            frequency: campaign.frequency,
            audienceGated: campaign.audienceGated,
            rule: campaign.rule)
        rememberEntry(payload, campaign)
        let verdict = sdk.floaterStorySurface.start(
            CampaignRequest(
                driver: request.driver, campaign: entry, payload: payload, presentationId: request.presentationId))
        if case .dropped = verdict { forgetEntry(payload) }
        return verdict
    }

    /// Stores the campaign `payload`'s entry started with. A newer live-test send replaces an older one of the same
    /// campaign.
    private func rememberEntry(_ payload: CEPTriggerPayload, _ campaign: CampaignModel) {
        let key = entryKey(payload)
        if isLiveTestCepId(payload.cepCampaignId) {
            for (other, entry) in entries
            where other != key && isLiveTestCepId(other) && entry.campaign.campaignKey == campaign.campaignKey {
                entries.removeValue(forKey: other)
            }
        }
        entries[key] = Entry(payload: payload, campaign: campaign)
    }

    /// Drops the snapshot of `payload`'s entry, unless a newer showing of the same key has replaced it.
    private func forgetEntry(_ payload: CEPTriggerPayload) {
        let key = entryKey(payload)
        guard let entry = entries[key], sameDelivery(entry.payload, payload) else { return }
        entries.removeValue(forKey: key)
    }

    private func sameDelivery(_ a: CEPTriggerPayload, _ b: CEPTriggerPayload) -> Bool {
        a.cepCampaignId == b.cepCampaignId && a.presentationId == b.presentationId
    }

    /// The campaign `payload`'s entry opens: its snapshot first. A live-test payload never reaches the store (its
    /// own `liveTestCampaigns` entry is the draft itself); an organic one falls back to `findCampaign` only when no
    /// snapshot exists.
    func entryCampaign(_ payload: CEPTriggerPayload) -> CampaignModel? {
        if let snapshot = entries[entryKey(payload)]?.campaign { return snapshot }
        return isLiveTestCepId(payload.cepCampaignId)
            ? sdk.liveTestCampaigns[payload.cepCampaignId] : sdk.findCampaign(payload)
    }

    private func reelsConfig(_ payload: CEPTriggerPayload) -> ReelsConfig? {
        guard case .reels(let config)? = entryCampaign(payload)?.config else { return nil }
        return config
    }

    /// Whether `payload`'s entry is a reels entry. `Action.openReels` parses in any canvas, so a tap carrying it is
    /// a reels open only here: for any other campaign type it stays an ordinary tap with its generic click
    /// (P4r1-03).
    func isReelsEntry(_ payload: CEPTriggerPayload) -> Bool { reelsConfig(payload) != nil }

    /// The seam every `Action.openReels` dispatch ends in (floater window, inline canvas). `requestedIndex` is the
    /// authored index as is; it is clamped here (P7). The caller has already refused the open under a blocking
    /// occupant. Returns whether a player opened: false for an unreadable campaign and while a player is already
    /// open.
    ///
    /// `handedOver` is the player a rail tile holds for its reel (P11): kept only when that reel
    /// is the one the open starts at, and given back at once when the open is refused or starts elsewhere; otherwise
    /// the open owns it until its page has joined it (``handoverJoined(token:)``) or the open ends.
    @discardableResult
    func openPlayer(_ payload: CEPTriggerPayload, requestedIndex: Int, handedOver: ReelsHandedOver? = nil) -> Bool {
        guard let campaign = entryCampaign(payload), let config = reelsConfig(payload) else {
            log.w("Reels not opened — the campaign has no reels config", campaign: payload.campaignKey)
            handedOver?.handover.release()
            return false
        }
        // An `inSlot` entry is the player itself, in its slot: it never opens a full-screen one (D16).
        if case .inSlot = config.entry {
            log.d("Reels not opened — an inSlot entry is its own player", campaign: payload.campaignKey)
            handedOver?.handover.release()
            return false
        }
        let index = ReelsOpenIndex.resolve(requestedIndex, reelCount: config.reels.count)
        if index != requestedIndex {
            log.w(
                "Reels index \(requestedIndex) is out of range (0..\(config.reels.count - 1)) — opening \(index)",
                campaign: payload.campaignKey)
        }
        // Only the reel the open starts at can be a handover (a tile hands over its own reel).
        let kept = handedOver.flatMap { $0.index == index ? $0 : nil }
        guard open(payload, campaign, config, startIndex: index, direct: false, handedOver: kept) else {
            log.d("Reels not opened — a player is already open", campaign: payload.campaignKey)
            handedOver?.handover.release()
            return false
        }
        if handedOver != nil, kept == nil { handedOver?.handover.release() }
        return true
    }

    private func open(
        _ payload: CEPTriggerPayload, _ campaign: CampaignModel, _ config: ReelsConfig, startIndex: Int,
        direct: Bool, handedOver: ReelsHandedOver? = nil
    ) -> Bool {
        guard player == nil else { return false }
        tokens += 1
        let showing = ReelsPlayerShowing(
            token: tokens, payload: payload, campaign: campaign, config: config, startIndex: startIndex,
            direct: direct, handedOver: handedOver)
        player = showing
        if showing.holdsHandover { giveUpHandoverIfNotJoined(token: showing.token) }
        return true
    }

    /// The handed-over player's page has taken its hold on the player (it mounted its video): the tile's hold is
    /// let go now, and not before, so the player is never freed between the two (P11). Idempotent per open.
    func handoverJoined(token: Int64) {
        guard let showing = player, showing.token == token, showing.holdsHandover else { return }
        showing.releaseHandover()
        let fade = Self.handoverFadeNanoseconds
        Task { @MainActor [weak self, weak showing] in
            try? await Task.sleep(nanoseconds: fade)
            if let self, let showing, self.player === showing { self.handoverPending = false }
        }
    }

    /// A handover whose page never joins (it never mounted, or the entry has no host) must not hold the player for ever.
    private func giveUpHandoverIfNotJoined(token: Int64) {
        let timeout = Self.handoverJoinTimeoutNanoseconds
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeout)
            self?.handoverJoined(token: token)
        }
    }

    /// The player drew (the renderer's first appearance of it). Idempotent per open. For `direct` this is the
    /// campaign's impression: its dwell clock starts, the show counts, and the CEP hears shown (which also answers
    /// a live test and disarms the acceptance watchdog). A floating entry was impressed by its floater.
    ///
    /// I9 replaces the CEP-only stand-in below with `Experience Viewed` (`reels_direct`) under its own
    /// first-impression rule and adds the player's opens for `floating`.
    func markPlayerShown(token: Int64) {
        guard let showing = player, showing.token == token, !showing.shownReported else { return }
        showing.shownReported = true
        guard showing.direct else { return }
        let payload = showing.payload
        sdk.surfaceContext.dwell.markViewed(payload.cepCampaignId)
        sdk.surfaceContext.recordShow(campaignKey: payload.campaignKey, cepCampaignId: payload.cepCampaignId)
        sdk.events.toCep(.impressed, payload: payload)
    }

    /// Closes the player of open `token` as `reason` (idempotent: back, the close button and an overlay
    /// `Action.dismiss` may all arrive). A `direct` campaign ends with its player; a `floating` entry stays as it
    /// was.
    func closePlayer(token: Int64, reason: DismissReason) {
        guard let showing = player, showing.token == token else { return }
        close(showing, reason: reason)
    }

    private func close(_ showing: ReelsPlayerShowing, reason: DismissReason) {
        guard player === showing else { return }
        player = nil
        guard showing.direct else { return }
        let payload = showing.payload
        // A player that never reported shown owes nothing: no CEP `Dismissed`, no dwell (a cancel, a supersede or a
        // JS reload before the first draw settles as a drop, as a nudge's does). Digia's own `Experience Dismissed`
        // (dwell, opens, reels watched) is I9's.
        if showing.shownReported {
            _ = sdk.surfaceContext.dwell.consumeDwellMs(payload.cepCampaignId)
            sdk.events.toCep(.dismissed(reason: reason), payload: payload)
        }
        forgetEntry(payload)
    }

    /// The story floater of `payload` ended (its own reporting is done): its snapshot goes, and its player with it.
    func onFloaterEnded(_ payload: CEPTriggerPayload) {
        guard let entry = entries[entryKey(payload)], sameDelivery(entry.payload, payload) else { return }
        forgetEntry(payload)
        if let showing = player, sameDelivery(showing.payload, payload) { player = nil }
    }

    /// The inline slot of `payload` was cleared: its snapshot goes, and its player with it. Every cleared slot comes
    /// through here (the controller's removal hook): only a reels entry's own is this surface's to end.
    func onInlineEnded(_ payload: CEPTriggerPayload) {
        onFloaterEnded(payload)
    }

    /// A user change: no snapshot outlives the user whose session started it.
    func clearForUserChange() { entries.removeAll() }

    /// Host shutdown and test reset.
    func reset() {
        entries.removeAll()
        player = nil
    }

    /// Whether the player of exactly `payload` is open.
    func holds(_ payload: CEPTriggerPayload) -> Bool {
        guard let showing = player else { return false }
        return sameDelivery(showing.payload, payload)
    }

    /// The occupant that refuses an `Action.openReels` tap of `payload`'s entry: any blocking occupant, the entry's
    /// own excepted (its floater, or its player, must never count as blocking against the entry's own open).
    static func blockingOccupant(_ occupants: [SurfaceOccupant], for payload: CEPTriggerPayload) -> SurfaceOccupant? {
        occupants.first { $0.kind.isBlocking && $0.cepCampaignId != payload.cepCampaignId }
    }

    // MARK: - CampaignSurface

    var occupants: [SurfaceOccupant] {
        guard let showing = player else { return [] }
        return [sdk.occupant(.reels, showing.payload)]
    }

    func supersede(_ occupant: SurfaceOccupant) { end(occupant, reason: .superseded) }

    /// Takes the player `occupant` names off the screen as `reason`, as a close the user did not make.
    func end(_ occupant: SurfaceOccupant, reason: DismissReason) {
        guard occupant.kind == .reels, let showing = player,
            showing.payload.cepCampaignId == occupant.cepCampaignId,
            showing.payload.presentationId == occupant.presentationId
        else { return }
        close(showing, reason: reason)
    }

    /// Takes the player of delivery `payload` off the screen: a CEP cancel of one on screen ends it like any close
    /// (the CEP hears `cancelled`); a watchdog's teardown reaches here already settled, unseen, and stays silent.
    func dismiss(_ payload: CEPTriggerPayload) {
        guard let showing = player, surfaceOwns(showing.payload, payload: payload) else { return }
        if sdk.coordinator.ownerOf(payload)?.state == .displaying {
            close(showing, reason: .cancelled)
            return
        }
        player = nil
        if showing.direct { forgetEntry(showing.payload) }
    }
}
