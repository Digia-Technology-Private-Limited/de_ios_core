import Foundation

/// One campaign on screen, with the surface that draws it.
struct ShieldOccupant: Equatable, Sendable {
    let surface: ShieldSurface
    let campaign: ShieldCampaign
}

/// Which campaigns a failure closes, and what the record says about it.
struct ShieldAttribution: Equatable, Sendable {
    var targets: [ShieldCampaign] = []
    var campaignKey: String? = nil
    var surface: ShieldSurface? = nil
    /// `hint` / `context` / `surface` / `single`, or nil when no campaign was named.
    var by: String? = nil
}

/// Contract §3, first match wins. Pure.
enum CampaignAttribution {
    static func attribute(
        occupants: [ShieldOccupant],
        hint: ShieldCampaign?,
        mark: ShieldCampaign?,
        surface: ShieldSurface?,
        isRender: Bool
    ) -> ShieldAttribution {
        if let hint { return named(hint, by: "hint", occupants: occupants, surface: surface) }
        if let mark { return named(mark, by: "context", occupants: occupants, surface: surface) }

        var seen = Set<String>()
        let onScreen = occupants.filter { seen.insert($0.campaign.cepCampaignId).inserted }
        let ofKind = surface.map { kind in onScreen.filter { kind.matches($0.surface) } } ?? []
        if ofKind.count == 1 {
            return named(ofKind[0].campaign, by: "surface", occupants: occupants, surface: surface)
        }
        guard isRender else { return ShieldAttribution(surface: surface) }
        if onScreen.count == 1 {
            return named(onScreen[0].campaign, by: "single", occupants: occupants, surface: surface)
        }
        // Several candidates and a source that repeats every frame: leaving the
        // failing one up would fail again, so close them all.
        let closing = ofKind.isEmpty ? onScreen.filter { !$0.surface.isInline } : ofKind
        return ShieldAttribution(targets: closing.map(\.campaign), surface: surface)
    }

    private static func named(
        _ campaign: ShieldCampaign, by: String, occupants: [ShieldOccupant], surface: ShieldSurface?
    ) -> ShieldAttribution {
        let occupant = occupants.first { $0.campaign.cepCampaignId == campaign.cepCampaignId }
        var target = campaign
        if target.presentationId == nil { target.presentationId = occupant?.campaign.presentationId }
        let key = campaign.campaignKey ?? occupant?.campaign.campaignKey
        return ShieldAttribution(
            targets: [target],
            // The dashboard key, never the delivery id.
            campaignKey: key?.isEmpty == false ? key : nil,
            surface: surface ?? occupant?.surface,
            by: by)
    }
}
