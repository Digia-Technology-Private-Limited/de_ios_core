import Foundation
import Testing
@testable import DigiaEngage

/// Port of Flutter `test/dmc_campaign_picker_test.dart`.
@Suite("DMC campaign picker")
struct DMCCampaignPickerTests {

    static func pick(
        _ campaigns: [CampaignModel],
        currentScreen: String = "",
        isWaiting: (String) -> Bool = { _ in false },
        inAudience: (CampaignModel) -> Bool = { _ in true },
        capped: (CampaignModel) -> Bool = { _ in false }
    ) -> RuleDecision {
        pickCampaign(
            campaigns,
            signal: .event("cart_landed", [:]),
            attributes: [:],
            device: [:],
            currentScreen: currentScreen,
            isWaiting: isWaiting,
            inAudience: inAudience,
            capped: capped)
    }

    static func order(_ decision: RuleDecision) -> [String?] {
        [decision.winner?.campaignKey] + decision.heldBack.map(\.campaignKey)
    }

    static func slots(_ decision: RuleDecision) -> [String] {
        decision.inlineWinners.map { "\($0.slot):\($0.campaign.campaignKey)" }
    }

    // dmc-case: dmc.trigger.highest_priority_wins_rest_held
    @Test("the highest priority wins; the rest are held back highest first")
    func highestPriorityWins() {
        let decision = Self.pick([
            Self.campaign("low", 400),
            Self.campaign("top", 1000),
            Self.campaign("mid", 600),
        ])
        #expect(Self.order(decision) == ["top", "mid", "low"])
    }

    // dmc-case: dmc.trigger.tie_breaks_by_campaign_key
    @Test("a tie goes to the campaign key that sorts first")
    func tieByKey() {
        let decision = Self.pick([
            Self.campaign("b_tip", 600),
            Self.campaign("B_tip", 600),
            Self.campaign("a_tip", 600),
        ])
        // Code-unit order: uppercase sorts before lowercase.
        #expect(Self.order(decision) == ["B_tip", "a_tip", "b_tip"])
    }

    // dmc-case: dmc.rule_who.default_priority_600
    @Test("a missing or invalid priority counts as 600")
    func defaultPriority() {
        let decision = Self.pick([
            Self.campaign("missing", nil),
            Self.campaign("above", 601),
            Self.campaign("invalid", "high"),
            Self.campaign("below", 599),
        ])
        #expect(Self.order(decision) == ["above", "invalid", "missing", "below"])
        var defaulted: [String: Bool] = [:]
        for campaign in [decision.winner!] + decision.heldBack {
            if case .valid(let rule)? = campaign.rule {
                defaulted[campaign.campaignKey] = rule.priorityDefaulted
            }
        }
        #expect(
            defaulted == [
                "above": false, "invalid": true, "missing": true, "below": false,
            ])
    }

    // MARK: - inline campaigns (D5)

    // dmc-case: dmc.priority.inline_slot_winners_beside_overlay
    @Test("one winner per slot, besides the single overlay winner")
    func inlineSlots() {
        let decision = Self.pick([
            Self.campaign("nudge_a", 600),
            Self.campaign("nudge_b", 900),
            Self.inline("hero_low", "hero", 400),
            Self.inline("hero_high", "hero", 800),
            Self.inline("rail", "rail", 100),
        ])
        #expect(decision.winner?.campaignKey == "nudge_b")
        #expect(Self.slots(decision) == ["hero:hero_high", "rail:rail"])
        #expect(
            decision.inlineWinners.first?.heldBack.map(\.campaignKey) == ["hero_low"])
    }

    // dmc-case: dmc.priority.inline_slot_winners_beside_overlay
    @Test("a tie in a slot goes to the campaign key that sorts first")
    func inlineTie() {
        let decision = Self.pick([
            Self.inline("b_hero", "hero", 600),
            Self.inline("a_hero", "hero", 600),
        ])
        #expect(Self.slots(decision) == ["hero:a_hero"])
    }

    // dmc-case: dmc.priority.inline_slot_winners_beside_overlay
    @Test("inline does not take the overlay winner place")
    func inlineDoesNotWinOverlay() {
        let decision = Self.pick([Self.inline("hero", "hero", 1000)])
        #expect(decision.winner == nil)
        #expect(Self.slots(decision) == ["hero:hero"])
    }

    // dmc-case: dmc.priority.inline_wait_ignored_W8
    @Test("a wait on an inline campaign is ignored")
    func inlineWaitIgnored() {
        let decision = Self.pick([
            Self.inline("hero", "hero", 400, wait: true),
            Self.campaign("nudge", 900),
        ])
        #expect(Self.slots(decision) == ["hero:hero"])
        #expect(decision.waiting.isEmpty)
        #expect(decision.winner?.campaignKey == "nudge")
    }

    // MARK: - ineligible campaigns (§4.5)

    // dmc-case: dmc.trigger.failed_rule_never_falls_back
    @Test("each verdict becomes its own gating reason")
    func verdictReasons() {
        let decision = Self.pick(
            [
                Self.campaign(
                    "failed", 600,
                    conditions: [
                        "type": "attribute", "key": "plan", "op": "eq", "value": "gold",
                    ]),
                Self.campaign("broken", 900, triggers: [["type": "event_ever"]]),
                Self.campaign("malformed", 900, conditions: "vip"),
                Self.campaign("gated", 900),
                Self.campaign("capped", 900),
            ],
            inAudience: { $0.campaignKey != "gated" },
            capped: { $0.campaignKey == "capped" })

        #expect(decision.winner == nil)
        #expect(decision.heldBack.isEmpty)
        var reasons: [String: TimelineReason] = [:]
        for skip in decision.skipped {
            if case .ineligible(let campaign, let reason, _) = skip {
                reasons[campaign.campaignKey] = reason
            }
        }
        #expect(
            reasons == [
                "failed": .conditionFailed,
                "broken": .unsupportedFeature,
                "malformed": .malformedRule,
                "gated": .notInAudience,
                "capped": .capped,
            ])
        var failedDetail: String?
        for skip in decision.skipped {
            if case .ineligible(let campaign, _, let detail) = skip,
               campaign.campaignKey == "failed"
            {
                failedDetail = detail
            }
        }
        #expect(failedDetail == "attribute.plan")
    }

    // dmc-case: dmc.trigger.failed_rule_never_falls_back
    @Test("a campaign whose rule fails never falls back to a lower one")
    func noFallback() {
        let decision = Self.pick([
            Self.campaign("broken", 900, conditions: "vip"),
            Self.campaign("fine", 400),
        ])
        #expect(decision.winner?.campaignKey == "fine")
        #expect(decision.skipped.count == 1)
        if case .ineligible(let campaign, _, _) = decision.skipped.first {
            #expect(campaign.campaignKey == "broken")
        }
    }

    // dmc-case: dmc.wait_cancel.pick_reports_already_waiting
    @Test("a campaign already waiting reports already_waiting, not held_back")
    func alreadyWaiting() {
        let decision = Self.pick(
            [
                Self.campaign("waiting", 900, wait: ["type": "delay", "ms": 1000]),
                Self.campaign("fresh", 400, wait: ["type": "delay", "ms": 5000]),
            ],
            isWaiting: { $0 == "waiting" })

        guard case .alreadyWaiting(let campaign)? = decision.skipped.first else {
            Issue.record("expected already_waiting")
            return
        }
        #expect(campaign.campaignKey == "waiting")
        #expect(decision.waiting.count == 1)
        #expect(decision.waiting.first?.0.campaignKey == "fresh")
        #expect(decision.heldBack.isEmpty)
        #expect(decision.winner == nil)
    }

    // dmc-case: dmc.trigger.cep_campaign_left_alone
    @Test("a campaign with no rule belongs to a CEP and is left alone")
    func cepCampaign() {
        var json = Self.campaignJson("cep_owned", 900)
        json["rule"] = NSNull()
        let cep = try! CampaignModel.fromJson(json)!
        let decision = Self.pick([cep, Self.campaign("ours", 600)])
        #expect(decision.skipped.isEmpty)
        #expect(decision.winner?.campaignKey == "ours")
    }

    // dmc-case: dmc.trigger.cep_campaign_left_alone
    @Test("evaluateOne answers for a Digia campaign and nil for a CEP one")
    func evaluateOneOwnership() {
        let ours = Self.campaign("ours", 600)
        var json = Self.campaignJson("cep_owned", 900)
        json["rule"] = NSNull()
        let cep = try! CampaignModel.fromJson(json)!
        #expect(
            evaluateOne(
                ours, trigger: .event("cart_landed", [:]),
                attributes: [:], device: [:])?.kind == .eligible)
        #expect(
            evaluateOne(
                cep, trigger: .event("cart_landed", [:]),
                attributes: [:], device: [:]) == nil)
    }

    // Fails if `CampaignModel.inlineSlotKey` is nil for an inline reels entry: both fall into the single overlay
    // contest, one loses to the other by key (D24-8) and `inlineWinners` is empty.
    @Test("two inline reels in two slots on one trigger both win their slot")
    func twoInlineReelsTwoSlots() {
        let decision = Self.pick([
            Self.reels("reels_b", "inSlot", slot: "home_banner_2", 600),
            Self.reels("reels_a", "inSlot", slot: "home_banner", 600),
        ])
        #expect(decision.winner == nil)
        #expect(Self.slots(decision) == ["home_banner:reels_a", "home_banner_2:reels_b"])
    }

    // Fails if an inline reels canvas entry is left out of `inlineSlotKey` (the `.inlineCanvas` branch).
    @Test("an inline reels canvas entry takes its slot beside an overlay")
    func inlineReelsCanvasBesideNudge() {
        let decision = Self.pick([
            Self.campaign("nudge_a", 600),
            Self.reels("reels_c", "canvas", slot: "home_banner", 600),
        ])
        #expect(decision.winner?.campaignKey == "nudge_a")
        #expect(Self.slots(decision) == ["home_banner:reels_c"])
    }

    // Fails if `inlineSlotKey` reports a slot for a direct or floating entry: it would leave the overlay contest.
    @Test("a direct or floating reels still competes as one overlay")
    func directReelsStaysOverlay() {
        let decision = Self.pick([
            Self.reels("reels_direct", "direct", slot: nil, 600),
            Self.reels("reels_float", "floating", slot: nil, 600),
            Self.reels("reels_slot", "inSlot", slot: "home_banner", 600),
        ])
        #expect(Self.order(decision) == ["reels_direct", "reels_float"])
        #expect(Self.slots(decision) == ["home_banner:reels_slot"])
    }

    // Fails if the same-slot tie no longer resolves to one winner for inline reels.
    @Test("two inline reels in one slot resolve to one winner by key")
    func inlineReelsSameSlotTie() {
        let decision = Self.pick([
            Self.reels("reels_b", "inSlot", slot: "home_banner", 600),
            Self.reels("reels_a", "inSlot", slot: "home_banner", 600),
        ])
        #expect(Self.slots(decision) == ["home_banner:reels_a"])
    }

    // Fails if the target-screen check still applies to an inline reels entry (it skips on an unset screen).
    @Test("an inline reels entry skips the target-screen check")
    func inlineReelsIgnoresScreens() {
        var withScreens = Self.reelsJson("reels_s", "inSlot", slot: "home_banner", 600)
        var rule = withScreens["rule"] as! [String: Any]
        rule["screens"] = ["only_here"]
        withScreens["rule"] = rule
        let decision = Self.pick([try! CampaignModel.fromJson(withScreens)!], currentScreen: "other")
        #expect(Self.slots(decision) == ["home_banner:reels_s"])
    }

    // D24-r1-02. Fails if the pick-time cap check skips every campaign with a slot key again (not only `campaignType == "inline"`): the
    // capped reels (priority 700) would win the slot, the router would drop it as capped, and the banner (600) would never show.
    @Test("a capped inline reels does not win its slot over an inline banner; a capped inline banner is still not cap-checked")
    func cappedInlineReelsLosesSlot() {
        let reels = Self.reels("reels_hi", "inSlot", slot: "home_banner", 700)
        let banner = Self.inline("banner_lo", "home_banner", 600)
        let decision = Self.pick([reels, banner], capped: { $0.campaignKey == "reels_hi" })
        #expect(Self.slots(decision) == ["home_banner:banner_lo"])
        #expect(decision.inlineWinners.first?.heldBack.isEmpty == true)
        // The inline banner is exempt from the pick-time cap, as at the router.
        let exempt = Self.pick([reels, banner], capped: { $0.campaignKey == "banner_lo" })
        #expect(Self.slots(exempt) == ["home_banner:reels_hi"])
    }

    // MARK: - Fixtures

    static func reelsJson(_ key: String, _ kind: String, slot: String?, _ priority: Any?) -> [String: Any] {
        var json = campaignJson(key, priority)
        json["campaignType"] = "reels"
        json["status"] = "active"
        let inline = kind == "inSlot" || kind == "canvas"
        var template: [String: Any] = [
            "templateType": "reels",
            "entry": inline ? ["kind": "inline", "inlineStyle": kind] : ["kind": kind],
            "reels": [["id": "r0", "videoUrl": "https://cdn.test/0.mp4"]],
        ]
        if let slot { template["slotKey"] = slot }
        if kind == "canvas" {
            template["card"] = [
                "designWidth": 360,
                "canvas": ["version": 2, "canvasWidth": 360, "canvasHeight": 200, "children": [Any]()] as [String: Any],
            ] as [String: Any]
        }
        if kind == "floating" {
            template["teaser"] = [
                "designWidth": 360,
                "canvas": ["version": 2, "canvasWidth": 360, "canvasHeight": 500, "children": [Any]()] as [String: Any],
            ] as [String: Any]
        }
        json["templateConfig"] = template
        return json
    }

    static func reels(_ key: String, _ kind: String, slot: String?, _ priority: Any?) -> CampaignModel {
        try! CampaignModel.fromJson(reelsJson(key, kind, slot: slot, priority))!
    }

    static func campaign(
        _ key: String,
        _ priority: Any?,
        conditions: Any? = nil,
        triggers: [[String: Any]]? = nil,
        wait: [String: Any]? = nil
    ) -> CampaignModel {
        try! CampaignModel.fromJson(
            campaignJson(
                key, priority, conditions: conditions, triggers: triggers, wait: wait)
        )!
    }

    static func campaignJson(
        _ key: String,
        _ priority: Any?,
        conditions: Any? = nil,
        triggers: [[String: Any]]? = nil,
        wait: [String: Any]? = nil
    ) -> [String: Any] {
        var rule: [String: Any] = [
            "trigger": ["any": triggers ?? [["type": "event", "name": "cart_landed"]]],
            "conditions": conditions ?? ["all": []],
        ]
        if let priority { rule["priority"] = priority }
        if let wait { rule["wait"] = wait }
        return [
            "id": "id-\(key)",
            "campaignKey": key,
            "campaignType": "nudge",
            "rule": rule,
            "templateConfig": [
                "templateType": "nudge",
                "layoutMode": "canvas",
                "container": ["displayType": "dialog"],
                "canvas": [
                    "version": 2,
                    "canvasWidth": 320,
                    "canvasHeight": 200,
                    "children": [],
                ],
                "variables": [],
            ],
        ]
    }

    static func inline(
        _ key: String, _ slot: String, _ priority: Any?, wait: Bool = false
    ) -> CampaignModel {
        var json = campaignJson(key, priority)
        json["campaignType"] = "inline"
        json["templateConfig"] = [
            "templateType": "banner",
            "slotKey": slot,
            "image": ["url": "https://cdn.example.com/a.png"],
        ]
        if wait {
            var rule = json["rule"] as? [String: Any] ?? [:]
            rule["wait"] = ["type": "delay", "ms": 5000]
            json["rule"] = rule
        }
        return try! CampaignModel.fromJson(json)!
    }
}
