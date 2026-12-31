/// The campaign whose content the SDK is running right now (contract §3 `context`).
/// Set only around synchronous SDK work, so it can never outlive its scope.
@MainActor
enum CampaignMark {
    private static var stack: [ShieldCampaign] = []

    static var current: ShieldCampaign? { stack.last }

    static func run<T>(_ campaign: ShieldCampaign, _ body: () throws -> T) rethrows -> T {
        stack.append(campaign)
        defer { _ = stack.popLast() }
        return try body()
    }
}
