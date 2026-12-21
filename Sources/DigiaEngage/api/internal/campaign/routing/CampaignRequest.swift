private let log = DigiaLogger()

/// One campaign asking to be shown, plus the driver that asked.
///
/// The gates read this and nothing else about where the campaign came from, so
/// they never learn whether a CEP, a live test, or Digia's rule engine
/// delivered it — only the driver's ``SourcePolicy`` says how they differ.
///
/// platform note: the Dart twin rebuilds the payload with `type` stamped into
/// the metadata. Swift's payload carries a core-minted `presentationId` that a
/// rebuild would lose, so the trigger travels unchanged.
struct CampaignRequest {
    let driver: CampaignDriver
    let campaign: CampaignModel
    let payload: CEPTriggerPayload

    /// The delivering presentation's id, so every presentation asks for
    /// its own gamification chance; nil when absent. Routing passes the
    /// controller's id because the payload stamp lands after routing on
    /// Android. Mirrors Android's `CampaignRequest.presentationId`.
    let presentationId: String?

    init(
        driver: CampaignDriver,
        campaign: CampaignModel,
        payload: CEPTriggerPayload,
        presentationId: String? = nil
    ) {
        self.driver = driver
        self.campaign = campaign
        self.payload = payload
        self.presentationId = presentationId
    }

    /// The drop for a campaign whose own config cannot be rendered, with `cause`
    /// carrying the symbolic reason. Logs it and reports it to the driver first.
    @MainActor
    func invalidConfig(_ detail: String, cause: String) -> RoutingVerdict {
        log.e("Dropped — \(detail)", campaign: campaign.campaignKey)
        driver.policy.onDropped(DropReason.invalidConfig, detail)
        return .dropped(reason: .invalidConfig, detail: detail, cause: cause)
    }
}

extension CampaignModel {
    /// Whether this renders in a host slot, which a suppressed host still allows.
    var isInline: Bool {
        switch config {
        case .inline, .banner, .inlineCanvas, .story: return true
        default: return false
        }
    }

    /// The surface row this campaign arrives on; nil for a config this SDK
    /// cannot render.
    var surfaceArrival: SurfaceKind? {
        switch config {
        case .inline(let cfg): return .inline(slot: cfg.slotKey)
        case .banner(let cfg): return .inline(slot: cfg.slotKey)
        case .inlineCanvas(let cfg): return .inline(slot: cfg.slotKey)
        case .story(let cfg): return .inline(slot: cfg.slotKey)
        case .nudge: return .nudge
        case .survey: return .survey
        case .guide: return .guide
        case .floater, .floaterStory: return .floaterCollapsed
        case .gamification(let cfg):
            switch cfg.entryKind {
            case .direct: return .gamification
            case .inlineTeaser:
                if case .inline(let entry)? = cfg.entryCanvas { return .inline(slot: entry.slotKey) }
                return nil
            case .floating: return .floaterCollapsed
            case .unknown: return nil
            }
        case .reels(let cfg):
            // direct opens the blocking player; floating and inline claim the entry's own surface
            // (the player opens later, from the entry, and is refused then if a blocker is up).
            switch cfg.entry {
            case .direct: return .reels
            case .floating: return .floaterCollapsed
            case .inSlot(let slotKey, _, _): return .inline(slot: slotKey)
            case .inlineCanvas(let card): return .inline(slot: card.slotKey)
            }
        case .unsupported, .splash, .invalidConfig: return nil
        }
    }
}
