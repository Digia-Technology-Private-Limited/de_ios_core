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

/// The reels surface: routes a `reels` campaign by its entry kind (the surface rule decides before
/// ``start(_:)`` runs: direct as `.reels`, floating as `.floaterCollapsed`, inline as `.inline`) and
/// opens the full-screen player.
///
/// **There is no player yet (I5–I7).** Until then a routed campaign is dropped, logged, as
/// `invalid_config` with cause ``playerNotBuilt``: it claims no surface, so nothing leaks and nothing
/// throws. I7 replaces ``start(_:)`` with the entry renderers and ``openPlayer(_:requestedIndex:)``
/// with the real open, and makes ``occupants`` report the showing entry and the open player.
@MainActor
final class ReelsSurface: CampaignSurface {
    /// The drop cause of a routed reels campaign while no renderer exists (replaced by I7).
    static let playerNotBuilt = "reels_player_not_built"

    init(_ sdk: SDKInstance) { self.sdk = sdk }

    private unowned let sdk: SDKInstance

    func start(_ request: CampaignRequest) -> RoutingVerdict {
        request.invalidConfig("the reels player is not built yet", cause: Self.playerNotBuilt)
    }

    /// The seam every `Action.openReels` dispatch ends in (floater window, inline canvas).
    /// `requestedIndex` is the authored index as is; it is clamped here (P7). The caller has already
    /// refused the open under a blocking occupant. Returns whether a player opened.
    @discardableResult
    func openPlayer(_ payload: CEPTriggerPayload, requestedIndex: Int) -> Bool {
        guard let reelCount = reelCount(for: payload) else {
            log.w("Reels not opened — the campaign has no reels config", campaign: payload.campaignKey)
            return false
        }
        let index = ReelsOpenIndex.resolve(requestedIndex, reelCount: reelCount)
        if index != requestedIndex {
            log.w(
                "Reels index \(requestedIndex) is out of range (0..\(reelCount - 1)) — opening \(index)",
                campaign: payload.campaignKey)
        }
        log.w("Reels not opened at \(index) — the reels player is not built yet", campaign: payload.campaignKey)
        return false
    }

    /// The reels left after drops in the campaign `SDKInstance.findCampaign` returns for the payload,
    /// or nil when it is not a readable reels campaign. I7 replaces this lookup with the entry snapshot.
    func reelCount(for payload: CEPTriggerPayload) -> Int? {
        guard case .reels(let config)? = sdk.findCampaign(payload)?.config else { return nil }
        return config.reels.count
    }

    var occupants: [SurfaceOccupant] { [] }

    func supersede(_ occupant: SurfaceOccupant) {}

    func dismiss(_ payload: CEPTriggerPayload) {}
}
