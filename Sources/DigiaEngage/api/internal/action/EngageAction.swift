import Foundation

private let log = DigiaLogger()

enum EngageAction: Equatable {
    case openUrl(String)
    case openDeeplink(String)
    case copyToClipboard(String)
    case share(String)
    case customKV([String: String])
    case dismiss
    case next
    case previous
    case requestReview
    /// Open a canvas story's viewer at this 0-based index.
    ///
    /// The escape hatch for a story campaign whose rail is switched off: with
    /// nothing on the card to tap, any element the author draws can open the
    /// stories instead. Handled by the canvas stage rather than the shared
    /// action runner — it is the only thing that knows which stories to open.
    case showStory(Int)
    /// Open the game of the gamification campaign whose entry canvas this is.
    ///
    /// Handled by the canvas host, like `showStory`: only it knows which
    /// campaign the canvas belongs to. Anywhere else it is a no-op.
    case openGame
    /// Open the reels player of the reels campaign whose entry canvas carries this action, at this
    /// 0-based index, as authored: out of range is clamped when it runs (P7), so a negative one is kept.
    ///
    /// Handled by the entry host (floater window, inline canvas), which is the only thing that knows
    /// which campaign it belongs to, so the executor ignores it. Ignored in a reel's overlay, in the
    /// player's chrome and in a game.
    case openReels(Int)

    var isOpenReels: Bool {
        if case .openReels = self { return true }
        return false
    }

    var analyticsType: String {
        switch self {
        case .openUrl: "url"
        case .openDeeplink: "deeplink"
        case .copyToClipboard: "copy"
        case .share: "share"
        case .customKV: "customKV"
        case .dismiss: "dismiss"
        case .next: "next"
        case .previous: "previous"
        case .requestReview: "request_review"
        case .showStory: "show_story"
        case .openGame: "open_game"
        case .openReels: "open_reels"
        }
    }

    /// Whether a link, copy or share has an empty value.
    var hasEmptyPayload: Bool {
        switch self {
        case .openUrl(let value), .openDeeplink(let value), .copyToClipboard(let value), .share(let value):
            value.isEmpty
        default: false
        }
    }

    var analyticsURL: String? {
        switch self {
        case .openUrl(let url), .openDeeplink(let url): url
        default: nil
        }
    }

    func resolved(with context: VariableContext?) -> EngageAction {
        switch self {
        case .openUrl(let value): .openUrl(interpolate(value, context: context))
        case .openDeeplink(let value): .openDeeplink(interpolate(value, context: context))
        case .copyToClipboard(let value): .copyToClipboard(interpolate(value, context: context))
        case .share(let value): .share(interpolate(value, context: context))
        case .customKV(let payload):
            .customKV(payload.reduce(into: [String: String]()) { result, entry in
                result[interpolate(entry.key, context: context)] = interpolate(entry.value, context: context)
            })
        default: self
        }
    }

}

struct EngageActionParser {
    func parse(_ onClick: [String: Any]?) -> [EngageAction] {
        parseReportingUnknown(onClick).actions
    }

    /// Parses canvas steps, also reporting whether any step was unknown or
    /// malformed. The canvas itself skips those; the game bridge answers them
    /// as `unsupported` instead.
    func parseReportingUnknown(_ onClick: [String: Any]?) -> (
        actions: [EngageAction], hasUnknown: Bool
    ) {
        guard let steps = onClick?["steps"] as? [Any] else { return ([], false) }
        var actions: [EngageAction] = []
        actions.reserveCapacity(steps.count)
        var hasUnknown = false
        for raw in steps {
            guard let step = raw as? [String: Any] else {
                log.w(
                    "Malformed action step skipped (not an object)",
                    campaign: CampaignParseScope.current?.campaignKey,
                    stage: .parse
                )
                hasUnknown = true
                continue
            }
            if let action = parseStep(step) { actions.append(action) }
            else { hasUnknown = true }
        }
        return (actions, hasUnknown)
    }

    private func parseStep(_ step: [String: Any]) -> EngageAction? {
        let data = step["data"] as? [String: Any] ?? [:]
        // `Action.*` is the dashboard wire format; unprefixed names keep previously stored
        // guide and nudge action payloads readable while campaigns migrate to canonical steps.
        let type = step["type"] as? String ?? ""
        switch type {
        case "Action.openUrl":
            guard let url = string(in: data, keys: ["url"]) ?? string(in: step, keys: ["url"]) else {
                return unsupported(type)
            }
            let launchMode = string(in: data, keys: ["launchMode", "launch_mode"])
                ?? string(in: step, keys: ["launchMode", "launch_mode"])
                ?? ""
            return ["externalApplication", "inAppBrowser"].contains(launchMode)
                ? .openUrl(url) : .openDeeplink(url)
        case "open_url":
            return (string(in: data, keys: ["url"]) ?? string(in: step, keys: ["url"]))
                .map(EngageAction.openUrl) ?? unsupported(type)
        case "deep_link":
            return (string(in: data, keys: ["url"]) ?? string(in: step, keys: ["url"]))
                .map(EngageAction.openDeeplink) ?? unsupported(type)
        case "Action.copyToClipBoard", "copy":
            return (text(from: data) ?? text(from: step)).map(EngageAction.copyToClipboard) ?? unsupported(type)
        case "Action.share", "share":
            return (text(from: data) ?? text(from: step)).map(EngageAction.share) ?? unsupported(type)
        // `Action.hideInline` is an inline canvas closing itself: there is no
        // overlay to pop, so the host clears the slot for the session. Same
        // authored intent as the overlay spellings, so the same action.
        case "Action.hideBottomSheet", "Action.dismissDialog", "Action.hideInline",
             "Action.dismiss", "dismiss", "hide": return .dismiss
        case "Action.next", "next": return .next
        case "Action.previous", "previous", "back", "prev": return .previous
        case "Action.requestReview", "requestReview", "request_review": return .requestReview
        case "Action.showStory":
            let raw = data["index"] ?? step["index"]
            let index = (raw as? NSNumber)?.intValue ?? Int("\(raw ?? "")") ?? 0
            return .showStory(max(0, index))
        case "Action.openGame": return .openGame
        case "Action.openReels":
            // Unlike showStory, a negative index is kept: it is clamped when it runs, and logged (P7).
            let raw = data["index"] ?? step["index"]
            return .openReels((raw as? NSNumber)?.intValue ?? Int("\(raw ?? "")") ?? 0)
        case "Action.customKV":
            guard let action = Self.customKV(from: data["payload"] as? [String: Any]) else {
                return unsupported(type)
            }
            return action
        default: return unsupported(type)
        }
    }

    /// The CTA becomes a no-op. Reported so a dashboard/SDK mismatch is visible.
    private func unsupported(_ type: String) -> EngageAction? {
        log.w(
            "Unsupported action step skipped (type=\(type))",
            campaign: CampaignParseScope.current?.campaignKey,
            stage: .parse,
            reason: TimelineReason.unsupportedActionType,
            extras: ["action_type": type]
        )
        return nil
    }

    static func customKV(from raw: [String: Any]?) -> EngageAction? {
        guard let raw else { return nil }
        let payload = raw.reduce(into: [String: String]()) { result, entry in
            if let value = entry.value as? String { result[entry.key] = value }
        }
        return payload.isEmpty ? nil : .customKV(payload)
    }

    private func text(from data: [String: Any]) -> String? {
        string(in: data, keys: ["message", "text", "value"])
    }

    private func string(in object: [String: Any], keys: [String]) -> String? {
        keys.lazy.compactMap { object[$0] as? String }.first { !$0.isEmpty }
    }
}
