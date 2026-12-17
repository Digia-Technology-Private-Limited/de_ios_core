import Foundation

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

    init(
        token: Int64, payload: CEPTriggerPayload, campaign: CampaignModel, config: ReelsConfig, startIndex: Int,
        direct: Bool
    ) {
        self.token = token
        self.payload = payload
        self.campaign = campaign
        self.config = config
        self.startIndex = startIndex
        self.direct = direct
        variables = buildVariableContext(schemas: campaign.variableSchemas, cepVars: payload.variables)
    }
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
/// - inline: not built until I8; a routed inline entry drops as `invalid_config`, cause ``inlineNotBuilt``.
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
    /// The drop cause of an inline reels entry until I8 draws it.
    static let inlineNotBuilt = "reels_inline_not_built"

    init(_ sdk: SDKInstance) { self.sdk = sdk }

    private unowned let sdk: SDKInstance

    private struct Entry {
        let payload: CEPTriggerPayload
        let campaign: CampaignModel
    }

    private var entries: [String: Entry] = [:]
    private var tokens: Int64 = 0

    /// The open player, if any.
    @Published private(set) var player: ReelsPlayerShowing?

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
        // I8 draws the inline entries.
        case .inSlot, .inlineCanvas:
            return request.invalidConfig("the reels inline entries are not built yet", cause: Self.inlineNotBuilt)
        }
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
    @discardableResult
    func openPlayer(_ payload: CEPTriggerPayload, requestedIndex: Int) -> Bool {
        guard let campaign = entryCampaign(payload), let config = reelsConfig(payload) else {
            log.w("Reels not opened — the campaign has no reels config", campaign: payload.campaignKey)
            return false
        }
        let index = ReelsOpenIndex.resolve(requestedIndex, reelCount: config.reels.count)
        if index != requestedIndex {
            log.w(
                "Reels index \(requestedIndex) is out of range (0..\(config.reels.count - 1)) — opening \(index)",
                campaign: payload.campaignKey)
        }
        guard open(payload, campaign, config, startIndex: index, direct: false) else {
            log.d("Reels not opened — a player is already open", campaign: payload.campaignKey)
            return false
        }
        return true
    }

    private func open(
        _ payload: CEPTriggerPayload, _ campaign: CampaignModel, _ config: ReelsConfig, startIndex: Int,
        direct: Bool
    ) -> Bool {
        guard player == nil else { return false }
        tokens += 1
        player = ReelsPlayerShowing(
            token: tokens, payload: payload, campaign: campaign, config: config, startIndex: startIndex,
            direct: direct)
        return true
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
