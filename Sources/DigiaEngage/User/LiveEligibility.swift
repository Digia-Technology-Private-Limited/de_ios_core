import Foundation

private let log = DigiaLogger("user")

/// Whether the user may see each segment-gated campaign now (`campaignEligibility`).
struct CampaignEligibility {
    let targetingVersion: String
    let campaigns: [String: [String: Any]]
    /// What each event can change, by ``key(_:)``. Read for every event, so parsed once.
    private let changedBy: [String: [(campaignKey: String, campaignId: String?)]]

    init?(_ raw: Any?) {
        guard let map = raw as? [String: Any], ruleJSONNumber(map["version"]) == 1,
              let version = map["targetingVersion"] as? String, !version.isEmpty,
              let entries = map["campaigns"] as? [String: Any]
        else { return nil }
        targetingVersion = version
        var changedBy: [String: [(campaignKey: String, campaignId: String?)]] = [:]
        campaigns = Dictionary(uniqueKeysWithValues: entries.map { key, value in
            let entry = value as? [String: Any] ?? [:]
            for on in entry["reevaluateOn"] as? [[String: Any]] ?? [] {
                changedBy[Self.key(on), default: []].append((key, on["campaignId"] as? String))
            }
            return (key, entry)
        })
        self.changedBy = changedBy
    }

    private static func key(_ event: [String: Any]) -> String { "\(event["source"] ?? "")/\(event["name"] ?? "")" }

    func cached(excluding marked: Set<String>) -> [String: Any] {
        var entries = campaigns
        for key in marked { entries[key]?["status"] = "unknown" }
        return ["version": 1, "targetingVersion": targetingVersion, "campaigns": entries]
    }

    func status(_ campaignKey: String) -> String? { campaigns[campaignKey]?["status"] as? String }

    /// The campaigns that `event` can change.
    func campaignsChangedBy(_ event: [String: Any]) -> [String] {
        (changedBy[Self.key(event)] ?? [])
            .filter { $0.campaignId == nil || $0.campaignId == event["campaignId"] as? String }.map(\.campaignKey)
    }
}

/// Keeps the current user's eligibility up to date between two user contexts: asks `/eval` again when
/// something happened that can change it.
@MainActor
final class LiveEligibility {
    static let maxRecentEvents = 100
    /// The server refuses a call with an event older than an hour.
    private static let recentEventAgeMs: Int64 = 55 * 60_000

    private let networkClient: any NetworkClient
    private let nowMs: () -> Int64
    /// Owns the user, the request tickets and the `/userContext` call.
    weak var manager: UserContextManager?

    /// Called when an evaluation ended, good or bad.
    var onEligibilitySettled: ((Set<String>) -> Void)?
    /// The server's time, where the SDK knows it.
    var serverNowMs: (() -> Int64?)?
    private var evaluationTime: TrustedTimeAnchor?

    /// The last known eligibility. Nil while the feature is off.
    private(set) var current: CampaignEligibility?
    var cached: [String: Any]? { current?.cached(excluding: marked) }
    /// Whether this user had a reply since the launch or the switch. Before it nobody knows which events matter.
    private var answered = false
    /// Events of the signed-in user the server may not have counted, as `/eval` takes them, oldest first.
    private var recentEvents: [[String: Any]] = []
    /// Campaigns whose eligibility may be out of date.
    private var marked: Set<String> = []
    /// Those marked again while a call was running.
    private var markedDuringCall: Set<String> = []
    private(set) var calling = false
    private var evaluation: Task<Void, Never>?
    /// The last refresh made because there were too many recent events.
    private var overflowRefreshAtMs: Int64 = 0

    init(networkClient: any NetworkClient, nowMs: @escaping () -> Int64) {
        self.networkClient = networkClient
        self.nowMs = nowMs
    }

    /// Notes an event queued for `/track`, and marks the campaigns it can change.
    func record(_ queued: [String: Any], occurredAt: Date, isAppEvent: Bool) {
        guard let user = queued["user_id"] as? String,
              user == manager?.userId || manager?.userId == nil,
              isAppEvent || queued["campaign_id"] != nil else { return }
        let properties = queued["properties"] as? [String: Any]
        var event: [String: Any] = ["source": isAppEvent ? "app" : "campaign"]
        event["id"] = queued["event_id"]
        event["name"] = queued["event_name"]
        event["occurredAt"] = Int64(occurredAt.timeIntervalSince1970 * 1000)
        if isAppEvent {
            event["properties"] = properties
        } else {
            event["campaignId"] = queued["campaign_id"]
            event["campaignType"] = queued["campaign_type"]
            event["displayStyle"] = properties?["display_style"]
            event["ctaRole"] = properties?["cta_role"]
        }
        let changed = current?.campaignsChangedBy(event) ?? []
        if answered && changed.isEmpty { return }
        recentEvents.append(event)
        // One over the limit is enough to know that there are too many.
        if recentEvents.count > Self.maxRecentEvents + (answered ? 1 : 0) { recentEvents.removeFirst() }
        let priorCount = marked.count
        mark(changed)
        if marked.count != priorCount { manager?.storeEligibility() }
    }

    private func needsEvaluation(_ key: String) -> Bool {
        guard let entry = current?.campaigns[key] else { return false }
        if marked.contains(key) || !["eligible", "notEligible"].contains(entry["status"] as? String) { return true }
        guard let until = entry["validUntil"], !(until is NSNull) else { return false }
        guard let expiry = ruleJSONNumber(until) else { return true }
        return expiry <= Double(toServerTime(nowMs()))
    }

    /// Device time corrected by the server's, so a phone with a wrong clock behaves like any other.
    private func toServerTime(_ deviceMs: Int64) -> Int64 {
        let now = nowMs()
        return deviceMs - now + (evaluationTime?.nowMs() ?? serverNowMs?() ?? now)
    }

    func isEligible(_ key: String) -> Bool {
        current?.status(key) == "eligible" && !needsEvaluation(key)
    }

    func awaits(_ campaignKey: String) -> Bool {
        guard needsEvaluation(campaignKey) else { return false }
        if evaluation == nil || !marked.contains(campaignKey) { mark([campaignKey]) }
        return true
    }

    /// The saved context of the last run is in use until the first reply.
    func restore(_ raw: Any?) { current = CampaignEligibility(raw) }

    /// A `/userContext` reply was applied. It outranks a running call, so the triggers it resolves are decided now.
    /// `marksRecent` is false when an evaluation asked for it: that could loop.
    func contextApplied(_ raw: Any?, marksRecent: Bool) {
        answered = true
        current = CampaignEligibility(raw)
        guard let current else { return stop() }
        recentEvents.removeAll { current.campaignsChangedBy($0).isEmpty }
        guard marksRecent else { return }
        let stillInDoubt = marked
        marked = []
        markedDuringCall = []
        // The stored counts may miss what just happened.
        mark(recentEvents.flatMap(current.campaignsChangedBy) + stillInDoubt.filter { needsEvaluation($0) })
        onEligibilitySettled?(marked)
    }

    /// Discards the previous user’s events and in-flight evaluation.
    func reset() {
        current = nil
        answered = false
        stop()
    }

    private func stop() {
        evaluation?.cancel()
        evaluation = nil
        calling = false
        evaluationTime = nil
        marked = []
        recentEvents = []
        overflowRefreshAtMs = 0
        onEligibilitySettled?([])
    }

    private func mark(_ campaignKeys: [String]) {
        guard !campaignKeys.isEmpty else { return }
        marked.formUnion(campaignKeys)
        if calling { markedDuringCall.formUnion(campaignKeys) }
        guard evaluation == nil else { return }
        evaluation = Task { [weak self] in
            // Groups the events of one action.
            await MonotonicClock.sleep(ms: 100)
            await self?.evaluateMarked()
        }
    }

    /// Evaluates until nothing was marked during the last call.
    private func evaluateMarked() async {
        while !Task.isCancelled {
            await manager?.awaitProfile()
            guard !Task.isCancelled else { return }
            markedDuringCall = []
            calling = true
            await evaluate()
            guard !Task.isCancelled else { return }
            calling = false
            let isDone = markedDuringCall.isEmpty
            if isDone { evaluation = nil }
            onEligibilitySettled?(markedDuringCall)
            if isDone { return }
        }
    }

    /// A failed call leaves campaigns marked until the next event or trigger.
    private func evaluate() async {
        guard !marked.isEmpty, let manager, let userId = manager.userId, let held = current,
              let url = URL(string: DigiaEndpoints.eval) else { return }
        // Allow a minute for events stamped with server time, as on Android and Flutter.
        let now = nowMs()
        let allowed = now - Self.recentEventAgeMs ... (now + 60_000)
        recentEvents.removeAll { !allowed.contains($0["occurredAt"] as? Int64 ?? 0) }
        let events = recentEvents.filter { !held.campaignsChangedBy($0).isEmpty }
        if events.count > Self.maxRecentEvents {
            // At most once a minute; until then this counts as a failed call.
            guard !(0..<60_000).contains(nowMs() - overflowRefreshAtMs) else { return }
            overflowRefreshAtMs = nowMs()
            await manager.refreshNow(force: true, holdsCampaigns: false, marksRecent: false)
            return
        }
        var body: [String: Any] = [
            "userId": userId, "targetingVersion": held.targetingVersion,
            // The server refuses events its own clock finds too old or in the future.
            "recentEvents": events.map { event in
                event.merging(["occurredAt": toServerTime(event["occurredAt"] as? Int64 ?? now)]) { $1 }
            },
        ]
        body["userHash"] = manager.userHash
        let ticket = manager.takeTicket()
        do {
            let (statusCode, reply, serverTime) = try await Self.fetch(url, UncheckedSendable(body), networkClient)
            guard manager.isCurrent(ticket) else { return }
            if statusCode == 409 {
                await manager.refreshNow(force: true, holdsCampaigns: false, marksRecent: false)
                return
            }
            guard statusCode == 200, let fresh = reply.value, fresh.targetingVersion == current?.targetingVersion,
                  held.campaigns.keys.allSatisfy({ fresh.campaigns[$0] != nil }) else {
                log.d("Eligibility not updated (HTTP \(statusCode))")
                return
            }
            if let anchor = TrustedTimeAnchor.capture(serverTime) { evaluationTime = anchor }
            current = fresh
            marked = markedDuringCall
            manager.eligibilityChanged(ticket)
            log.d("Eligibility updated (events=\(events.count))")
        } catch {
            log.d("Eligibility not updated — \(error.localizedDescription)")
        }
    }

    /// Builds the request and reads the reply off the main thread: up to 100 events, and every gated campaign.
    private nonisolated static func fetch(
        _ url: URL, _ call: UncheckedSendable<[String: Any]>, _ client: any NetworkClient
    ) async throws -> (statusCode: Int, reply: UncheckedSendable<CampaignEligibility?>, serverTime: Int64?) {
        let response = try await client.execute(request: NetworkRequest(
            url: url, method: .post, headers: ["Content-Type": "application/json"],
            body: try JSONSerialization.data(withJSONObject: call.value), connectTimeout: 5, readTimeout: 5))
        let payload = UserContextManager.payload(of: response.body)
        let serverTime = ruleJSONNumber(payload?["serverTime"]).flatMap { Int64(exactly: $0) }
        return (response.statusCode, UncheckedSendable(CampaignEligibility(payload?["campaignEligibility"])), serverTime)
    }
}
