import Foundation

extension DigiaEndpoints {
    static var gamificationGetRewards: String {
        "\(baseUrl)/api/v1/engage/sdk/gamification/getRewards"
    }
}

/// The chance the rewards page asks to open: the ids it names. The page plays the
/// chance it holds, so nothing else about the chance is read.
struct GameRewardChance: Equatable, Sendable {
    let chanceId: String
    let campaignId: String
}

/// The `getRewards` response fields the SDK reads: `{ campaigns, page }`. A
/// chance whose campaign is paused or ended is not in the campaign bundle; its
/// campaign comes in `campaigns` in the same shape as the bundle. Every other
/// field, including the `widget` an older backend may still send, is ignored.
struct GameRewardsResponse {
    /// Raw campaign JSONs for paused/ended campaigns, same shape as the
    /// bundle. Parsed by `SDKInstance` when the response is stored.
    let campaigns: [[String: Any]]
    /// `page.url`: where the hosted rewards page lives for this environment.
    var pageUrl: String? = nil

    static func fromJson(_ raw: [String: Any]) -> GameRewardsResponse {
        GameRewardsResponse(
            campaigns: raw.objectArray("campaigns"),
            pageUrl: raw.object("page")?.nonBlankString("url")
        )
    }
}
