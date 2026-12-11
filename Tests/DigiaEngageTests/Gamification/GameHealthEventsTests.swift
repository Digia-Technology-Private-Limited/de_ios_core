import Foundation
import Testing

@testable import DigiaEngage

/// The `game_*` health events are a wire contract: analytics reads these event names and property
/// keys. Optional facts ride only when known, and free text is capped, so a noisy skin cannot
/// inflate the payload.
@Suite("Game health events wire contract", .tags(.unit, .gamification))
struct GameHealthEventsTests {
    private let health = GameHealthContext(
        campaignId: "c1", skinId: "wheel", skinVersion: 3, entry: "rewards")

    // Fails if the 500-character cap in `GameSkinErrorEvent.properties` changes.
    @Test("a skin error message is capped at 500 characters")
    func skinErrorMessageIsTruncated() {
        let long = String(repeating: "x", count: 501)
        let event = GameSkinErrorEvent(health: health, message: long)
        let message = event.properties["message"] as? String
        #expect(message?.count == 500)
        #expect(GameSkinErrorEvent(health: health, message: "short").properties["message"] as? String == "short")
    }

    // Fails if `if let status` / `if let type` is made unconditional: an unknown HTTP status or
    // message type must be absent, never a null the backend has to special-case.
    @Test("status and type ride only when known")
    func optionalFactsAreOmittedWhenUnknown() {
        let http = { (status: Int?) in
            GameHttpFailedEvent(
                health: health, method: "POST", path: "play", code: "timeout", status: status,
                durationMs: 12).properties
        }
        #expect(http(nil)["status"] == nil)
        #expect(http(503)["status"] as? Int == 503)

        let rewards = { (status: Int?) in
            GameRewardsFailedEvent(
                health: health, op: "rewards", code: "status", status: status, durationMs: 9).properties
        }
        #expect(rewards(nil)["status"] == nil)
        #expect(rewards(404)["status"] as? Int == 404)

        let dropped = { (type: String?) in
            GameBridgeDroppedEvent(health: health, reason: "malformed", type: type).properties
        }
        #expect(dropped(nil)["type"] == nil)
        #expect(dropped("http")["type"] as? String == "http")
    }

    // Fails if an event name or a shared campaign key is renamed: analytics queries them by these
    // exact strings (cross-stack with Android).
    @Test("event names and the shared campaign facts are the wire spelling")
    func wireNamesAndCampaignFacts() {
        let events: [(any EngageAnalyticsEvent, String)] = [
            (GameHttpFailedEvent(health: health, method: "GET", path: "state", code: "network", status: nil, durationMs: 1), "game_http_failed"),
            (GameRewardsFailedEvent(health: health, op: "state", code: "network", status: nil, durationMs: 1), "game_rewards_failed"),
            (GameGrantFailedEvent(health: health, code: "network"), "game_grant_failed"),
            (GameSkinErrorEvent(health: health, message: "m"), "game_skin_error"),
            (GameBridgeDroppedEvent(health: health, reason: "oversize", type: nil), "game_bridge_dropped"),
        ]
        for (event, name) in events {
            #expect(event.eventName == name)
            #expect(event.properties["campaignId"] as? String == "c1")
            #expect(event.properties["skinId"] as? String == "wheel")
            #expect(event.properties["skinVersion"] as? Int == 3)
            #expect(event.properties["entry"] as? String == "rewards")
        }
        // A prefetch has no campaign: only the skin facts and the reason.
        let prefetch = GameSkinPrefetchFailedEvent(skinId: "wheel", skinVersion: 3, reason: "download_failed")
        #expect(prefetch.eventName == "game_skin_prefetch_failed")
        #expect(prefetch.properties.keys.sorted() == ["reason", "skinId", "skinVersion"])
    }
}
