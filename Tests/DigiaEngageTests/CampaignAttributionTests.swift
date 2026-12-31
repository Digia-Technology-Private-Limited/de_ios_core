import Testing
@testable import DigiaEngage

/// Contract §3: which campaigns one failure closes. Production:
/// `CampaignAttribution.attribute`.
@Suite("Shield attribution")
struct CampaignAttributionTests {
    private func on(_ surface: ShieldSurface, _ id: String) -> ShieldOccupant {
        ShieldOccupant(surface: surface, campaign: ShieldCampaign(cepCampaignId: id, campaignKey: "key-\(id)"))
    }

    private func attribute(
        _ occupants: [ShieldOccupant], hint: String? = nil, mark: String? = nil,
        surface: ShieldSurface? = nil, render: Bool = false
    ) -> ShieldAttribution {
        CampaignAttribution.attribute(
            occupants: occupants, hint: hint.map { ShieldCampaign(cepCampaignId: $0) },
            mark: mark.map { ShieldCampaign(cepCampaignId: $0) }, surface: surface, isRender: render)
    }

    private func ids(_ attribution: ShieldAttribution) -> [String] {
        attribution.targets.map(\.cepCampaignId)
    }

    @Test("hint beats the mark, the mark beats the surface")
    func order() {
        let screen = [on(.nudge, "a"), on(.survey, "b")]
        let hinted = attribute(screen, hint: "b", mark: "a", surface: .nudge)
        #expect(ids(hinted) == ["b"] && hinted.by == "hint" && hinted.campaignKey == "key-b")
        let marked = attribute(screen, mark: "b", surface: .nudge)
        #expect(ids(marked) == ["b"] && marked.by == "context")
        let bySurface = attribute(screen, surface: .survey)
        #expect(ids(bySurface) == ["b"] && bySurface.by == "surface")
    }

    @Test("a failure outside rendering closes nothing it cannot name")
    func nonRenderWithoutMatch() {
        #expect(ids(attribute([on(.nudge, "a")])).isEmpty)
        #expect(ids(attribute([on(.inline, "a"), on(.inline, "b")], surface: .inline)).isEmpty)
        #expect(ids(attribute([on(.nudge, "a")], surface: .survey)).isEmpty)
    }

    @Test("a render failure with one campaign on screen closes it")
    func renderSingle() {
        let result = attribute([on(.nudge, "a")], render: true)
        #expect(ids(result) == ["a"] && result.by == "single")
    }

    @Test("a render failure with several closes those of its kind, else every overlay")
    func renderSeveral() {
        let screen = [on(.inline, "i1"), on(.inline, "i2"), on(.nudge, "n")]
        // A story is an inline campaign.
        let kind = attribute(screen, surface: .story, render: true)
        #expect(ids(kind) == ["i1", "i2"] && kind.campaignKey == nil && kind.by == nil)
        #expect(ids(attribute(screen, render: true)) == ["n"])
    }
}
