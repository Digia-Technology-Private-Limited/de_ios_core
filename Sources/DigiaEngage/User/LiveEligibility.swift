import Foundation

private let log = DigiaLogger("user")

/// Whether the user may see each segment-gated campaign now (`campaignEligibility`).
struct CampaignEligibility {
    let targetingVersion: String
    /// The entries as received, but an unknown status keeps the one held before.
    let campaigns: [String: [String: Any]]
    /// What each event can change, by ``key(_:)``. Read for every event, so parsed once.
    private let changedBy: [String: [(campaignKey: String, campaignId: String?)]]

    /// Nil turns the feature off. `held` is what the phone knew before this reply.
    init?(_ raw: Any?, held: CampaignEligibility?) {
        guard let map = raw as? [String: Any], (map["version"] as? NSNumber)?.intValue == 1,
              let version = map["targetingVersion"] as? String, let entries = map["campaigns"] as? [String: Any]
        else { return nil }
        targetingVersion = version
        var changedBy: [String: [(campaignKey: String, campaignId: String?)]] = [:]
        campaigns = Dictionary(uniqueKeysWithValues: entries.map { key, value in
            var entry = value as? [String: Any] ?? [:]
            if !["eligible", "notEligible"].contains(entry["status"] as? String) {
                entry["status"] = held?.status(key)
            }
            for on in entry["reevaluateOn"] as? [[String: Any]] ?? [] {
                changedBy[Self.key(on), default: []].append((key, on["campaignId"] as? String))
            }
            return (key, entry)
        })
        self.changedBy = changedBy
    }

    private static func key(_ event: [String: Any]) -> String { "\(event["source"] ?? "")/\(event["name"] ?? "")" }

    var json: [String: Any] { ["version": 1, "targetingVersion": targetingVersion, "campaigns": campaigns] }

    func status(_ campaignKey: String) -> String? { campaigns[campaignKey]?["status"] as? String }

    /// The campaigns that `event` can change.
    func campaigns(changedBy event: [String: Any]) -> [String] {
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
    var onEvaluationEnded: (() -> Void)?
    /// The server's time, where the SDK knows it.
    var serverNowMs: (() -> Int64?)?

    /// The last known eligibility. Nil while the feature is off.
    private(set) var current: CampaignEligibility?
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
        guard queued["user_id"] != nil, isAppEvent || queued["campaign_id"] != nil else { return }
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
        let changed = current?.campaigns(changedBy: event) ?? []
        if answered && changed.isEmpty { return }
        recentEvents.append(event)
        // One over the limit is enough to know that there are too many.
        if recentEvents.count > Self.maxRecentEvents + (answered ? 1 : 0) { recentEvents.removeFirst() }
        mark(changed)
    }

    /// Whether a trigger of `campaignKey` waits for an evaluation. Starts one if none is on its way.
    func awaits(_ campaignKey: String) -> Bool {
        guard let entry = current?.campaigns[campaignKey] else { return false }
        let validUntil = (entry["validUntil"] as? NSNumber)?.int64Value ?? .max
        guard marked.contains(campaignKey) || validUntil < serverNowMs?() ?? nowMs() else { return false }
        if evaluation == nil || !marked.contains(campaignKey) { mark([campaignKey]) }
        return true
    }

    /// The saved context of the last run is in use until the first reply.
    func restore(_ raw: Any?) { current = CampaignEligibility(raw, held: nil) }

    /// A `/userContext` reply was applied. `marksRecent` is false when an evaluation asked for it: that could loop.
    func contextApplied(_ raw: Any?, marksRecent: Bool) {
        answered = true
        current = CampaignEligibility(raw, held: current)
        guard let current else { return stop() }
        recentEvents.removeAll { current.campaigns(changedBy: $0).isEmpty }
        // The stored counts may miss what just happened.
        if marksRecent { mark(recentEvents.flatMap(current.campaigns(changedBy:))) }
    }

    /// The user left. Decides the triggers that wait, so call it when nothing of that user is left.
    func reset() {
        current = nil
        answered = false
        stop()
    }

    private func stop() {
        evaluation?.cancel()
        evaluation = nil
        calling = false
        marked = []
        recentEvents = []
        overflowRefreshAtMs = 0
        onEvaluationEnded?()
    }

    private func mark(_ campaignKeys: [String]) {
        guard !campaignKeys.isEmpty else { return }
        marked.formUnion(campaignKeys)
        if calling { markedDuringCall.formUnion(campaignKeys) }
        guard evaluation == nil else { return }
        evaluation = Task { [weak self] in
            // Groups the events of one action.
            await MonotonicClock.sleep(ms: 100)
            while let self, !Task.isCancelled {
                self.markedDuringCall = []
                self.calling = true
                let updated = await self.evaluate()
                guard !Task.isCancelled else { return }
                self.calling = false
                if updated { self.marked = self.markedDuringCall }
                let again = !self.markedDuringCall.isEmpty
                if !again { self.evaluation = nil }
                self.onEvaluationEnded?()
                if !again { return }
            }
        }
    }

    /// One `/eval` call. False when it changed nothing: the campaigns stay marked for the next event or trigger.
    private func evaluate() async -> Bool {
        guard let manager, let userId = manager.userId, let held = current,
              let url = URL(string: DigiaEndpoints.eligibility) else { return false }
        // Later than now means the clock was set back; the server refuses that too.
        let allowed = nowMs() - Self.recentEventAgeMs ... nowMs()
        recentEvents.removeAll { !allowed.contains($0["occurredAt"] as? Int64 ?? 0) }
        let events = recentEvents.filter { !held.campaigns(changedBy: $0).isEmpty }
        if events.count > Self.maxRecentEvents {
            // At most once a minute; until then this counts as a failed call.
            guard !(0..<60_000).contains(nowMs() - overflowRefreshAtMs) else { return false }
            overflowRefreshAtMs = nowMs()
            await manager.refreshNow(force: true, holdsCampaigns: false, marksRecent: false)
            return false
        }
        var body: [String: Any] = [
            "userId": userId, "targetingVersion": held.targetingVersion, "recentEvents": events,
        ]
        body["userHash"] = manager.userHash
        let ticket = manager.takeTicket()
        do {
            let (statusCode, reply) = try await Self.fetch(url, UncheckedSendable((body: body, held: held)), networkClient)
            guard manager.isNewest(ticket) else { return false }
            if statusCode == 409 {
                await manager.refreshNow(force: true, holdsCampaigns: false, marksRecent: false)
                return false
            }
            guard statusCode == 200, let fresh = reply.value, fresh.targetingVersion == current?.targetingVersion else {
                log.d("Eligibility not updated (HTTP \(statusCode))")
                return false
            }
            current = fresh
            manager.eligibilityChanged(ticket)
            log.d("Eligibility updated (events=\(events.count))")
            return true
        } catch {
            log.d("Eligibility not updated — \(error.localizedDescription)")
            return false
        }
    }

    /// Builds the request and reads the reply off the main thread: up to 100 events, and every gated campaign.
    private nonisolated static func fetch(
        _ url: URL, _ call: UncheckedSendable<(body: [String: Any], held: CampaignEligibility)>, _ client: any NetworkClient
    ) async throws -> (statusCode: Int, reply: UncheckedSendable<CampaignEligibility?>) {
        let response = try await client.execute(request: NetworkRequest(
            url: url, method: .post, headers: ["Content-Type": "application/json"],
            body: try JSONSerialization.data(withJSONObject: call.value.body), connectTimeout: 10, readTimeout: 10))
        return (response.statusCode, UncheckedSendable(CampaignEligibility(
            UserContextManager.payload(of: response.body)?["campaignEligibility"], held: call.value.held)))
    }
}
