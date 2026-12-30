import Foundation

private let log = DigiaLogger("user")

/// Whether the user may see each segment-gated campaign now: the reply's `campaignEligibility`.
struct CampaignEligibility {
    let targetingVersion: String?
    var campaigns: [String: [String: Any]]
    let serverTime: Int64?

    /// `reply` is one of `/userContext` or `/eval`. Nil when the feature is off.
    init?(_ reply: [String: Any]?) {
        guard let map = reply?["campaignEligibility"] as? [String: Any], ruleJSONNumber(map["version"]) == 1,
              let entries = map["campaigns"] as? [String: Any]
        else { return nil }
        targetingVersion = map["targetingVersion"] as? String
        campaigns = entries.mapValues { $0 as? [String: Any] ?? [:] }
        serverTime = ruleJSONNumber(map["serverTime"] ?? reply?["serverTime"]).flatMap { Int64(exactly: $0.rounded()) }
    }

    var json: [String: Any] {
        var json: [String: Any] = ["version": 1, "campaigns": campaigns]
        json["targetingVersion"] = targetingVersion
        return json
    }

    /// The campaigns with an entry in `reevaluateOn` that matches `event`.
    func campaignsChangedBy(_ event: [String: Any]) -> [String] {
        campaigns.filter { _, entry in
            (entry["reevaluateOn"] as? [Any] ?? []).contains { item in
                guard let on = item as? [String: Any] else { return false }
                let campaignId = on["campaignId"] as? String
                return on["source"] as? String == event["source"] as? String
                    && on["name"] as? String == event["name"] as? String
                    && (campaignId == nil || campaignId == event["campaignId"] as? String)
            }
        }.map(\.key)
    }
}

/// Keeps the user's `campaignEligibility` up to date while the app is open: which campaigns an event
/// or a passed `validUntil` puts in doubt, and the `/eval` calls that settle them.
@MainActor
final class LiveEligibility {
    private static let maxRecentEvents = 100
    /// The server refuses a call with an event older than an hour.
    private static let maxEventAgeMs: Int64 = 55 * 60_000
    private static let maxFutureSkewMs: Int64 = 60_000

    private let nowMs: () -> Int64
    /// Owns the user and sends the requests.
    weak var manager: UserContextManager?

    private(set) var eligibility: CampaignEligibility?
    /// Whether this session has a `/userContext` reply for the user. Until then every event is kept.
    private var answered = false
    private var contextVersion = 0
    /// The user's events of the last hour, as `/eval` takes them.
    private var recentEvents: [[String: Any]] = []

    /// Set by a reply of this session. Nil: none yet, so ``serverNowMs`` tells.
    private var serverOffsetMs: Int64?
    /// The server's time as the campaign bundle gave it, or nil.
    var serverNowMs: () -> Int64? = { nil }

    /// Campaigns to evaluate again. After a failed call they stay, for the next event or trigger.
    private var marked: Set<String> = []
    /// Campaigns whose triggers wait: the running or coming `/eval` call covers them.
    private var evaluating: Set<String> = []
    private var evaluation: Task<Void, Never>?
    /// When there were last too many events for `/eval`, so `/userContext` was fetched instead.
    private var refreshedInsteadAt: Int64 = 0

    private var waiters: [(keys: Set<String>, then: (Set<String>) -> Void)] = []

    init(nowMs: @escaping () -> Int64) { self.nowMs = nowMs }

    /// Calls `then` with each group of `keys` as its check ends.
    func eligibilitySettled(_ keys: Set<String>, then: @escaping (Set<String>) -> Void) {
        waiters.append((keys, then))
    }

    private func evaluationDone() {
        let current = waiters
        waiters = current.map { ($0.keys.intersection(evaluating), $0.then) }.filter { !$0.0.isEmpty }
        // Read before the first call: one can mark campaigns again.
        let ready = current.map { $0.keys.subtracting(evaluating) }
        for (waiter, keys) in zip(current, ready) where !keys.isEmpty { waiter.then(keys) }
    }

    func uncertain(_ key: String) -> Bool {
        guard let entry = eligibility?.campaigns[key] else { return false }
        return evaluating.contains(key) || marked.contains(key) || expired(entry)
    }

    /// Device time corrected by the server's, so a phone with a wrong clock behaves like any other.
    private func toServerTime(_ deviceMs: Int64) -> Int64 {
        let now = nowMs()
        return deviceMs + (serverOffsetMs ?? (serverNowMs() ?? now) - now)
    }

    private func expired(_ entry: [String: Any]) -> Bool {
        guard let until = entry["validUntil"], !(until is NSNull) else { return false }
        guard let untilMs = ruleJSONNumber(until) else { return true }
        return Double(toServerTime(nowMs())) >= untilMs
    }

    private func updateEligibility(_ next: CampaignEligibility?) {
        eligibility = next
        serverOffsetMs = next?.serverTime.map { $0 - nowMs() }
    }

    var isCallingForTest: Bool { !evaluating.isEmpty && marked.isEmpty }

    /// Another user, or the start, with the eligibility that was `saved`.
    func reset(_ saved: CampaignEligibility? = nil) {
        eligibility = saved
        answered = false
        recentEvents = []
        serverOffsetMs = nil
        marked = []
        evaluating = []
        evaluation?.cancel()
        evaluation = nil
        refreshedInsteadAt = 0
    }

    /// A `/userContext` reply was applied. `marks` is false for one that `/eval` asked for: that could loop.
    func contextApplied(_ next: CampaignEligibility?, marks: Bool) {
        updateEligibility(next)
        answered = true
        recentEvents.removeAll { isTooOld($0) || campaignsChangedBy($0).isEmpty }
        if !marks, next != nil {
            // A version refresh cannot confirm the events that prompted this check.
            invalidate(evaluating)
            return
        }
        contextVersion += 1
        let unresolved = marked.union(evaluating).filter { key in
            guard let entry = next?.campaigns[key] else { return false }
            return entry["status"] as? String == "unknown" || expired(entry)
        }
        marked = []
        evaluating = []
        mark(unresolved.union(recentEvents.flatMap(campaignsChangedBy)))
        invalidate(marked)
        evaluationDone()
    }

    /// Marks before the event reaches the trigger engine, so the same trigger waits for its result.
    func record(_ event: [String: Any], occurredAt: Date, isAppEvent: Bool) {
        // Neither: an SDK health event.
        guard isAppEvent || event["campaign_id"] != nil else { return }
        let properties = event["properties"] as? [String: Any]
        var recent: [String: Any] = ["source": isAppEvent ? "app" : "campaign"]
        recent["id"] = event["event_id"]
        recent["name"] = event["event_name"]
        recent["occurredAt"] = Int64(occurredAt.timeIntervalSince1970 * 1000)
        if isAppEvent {
            recent["properties"] = properties
        } else {
            recent["campaignId"] = event["campaign_id"]
            recent["campaignType"] = event["campaign_type"]
            recent["displayStyle"] = properties?["display_style"]
            recent["ctaRole"] = properties?["cta_role"]
        }
        let affected = Set(campaignsChangedBy(recent))
        if answered, affected.isEmpty { return }
        recentEvents.append(recent)
        // One over the limit is enough to know that `/eval` cannot take them.
        if recentEvents.count > Self.maxRecentEvents + 1 { recentEvents.removeFirst() }
        mark(affected)
        if invalidate(affected) { manager?.saveContext() }
    }

    /// Whether a trigger of `campaignKey` waits for ``eligibilitySettled(_:then:)``. One that failed to update,
    /// or whose `validUntil` has passed, is evaluated again from here.
    func awaits(_ campaignKey: String) -> Bool {
        guard let entry = eligibility?.campaigns[campaignKey] else { return false }
        let isDue = marked.contains(campaignKey) || entry["status"] as? String == "unknown" || expired(entry)
        if isDue, !evaluating.contains(campaignKey) { mark([campaignKey]) }
        return evaluating.contains(campaignKey)
    }

    private func campaignsChangedBy(_ event: [String: Any]) -> [String] {
        eligibility?.campaignsChangedBy(event) ?? []
    }

    private func isTooOld(_ event: [String: Any]) -> Bool {
        let age = nowMs() - (event["occurredAt"] as? Int64 ?? 0)
        return !(-Self.maxFutureSkewMs...Self.maxEventAgeMs).contains(age)
    }

    /// The cached decision must stay closed if the app exits during the check.
    @discardableResult
    private func invalidate(_ keys: Set<String>) -> Bool {
        let known = keys.filter {
            guard let entry = eligibility?.campaigns[$0] else { return false }
            return entry["status"] as? String != "unknown"
        }
        for key in known { eligibility?.campaigns[key]?["status"] = "unknown" }
        return !known.isEmpty
    }

    /// Marks `keys` and starts the call that covers them, unless one is running: then one more follows it.
    private func mark(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        marked.formUnion(keys)
        evaluating.formUnion(marked)
        guard evaluation == nil else { return }
        evaluation = Task { [weak self] in
            repeat {
                // Groups the events of one action.
                await MonotonicClock.sleep(ms: 100)
                await self?.manager?.awaitProfile()
            } while await self?.evaluateMarked() == true
        }
    }

    /// Returns whether campaigns were marked during the call.
    private func evaluateMarked() async -> Bool {
        guard !Task.isCancelled else { return false }
        guard !marked.isEmpty else {
            evaluation = nil
            return false
        }
        let version = contextVersion
        let keys = marked
        marked = []
        var applied = false
        do {
            applied = try await evaluate()
        } catch {
            guard !Task.isCancelled else { return false }
            log.w("Eligibility check failed — skipping affected campaigns", error: error.localizedDescription)
        }
        guard !Task.isCancelled else { return false }
        let again = !marked.isEmpty
        evaluating = marked
        // A newer context may already have answered an expiry check.
        if !applied, contextVersion == version, eligibility != nil { marked.formUnion(keys) }
        if !again { evaluation = nil }
        // Only now: until here the campaigns still count as uncertain.
        if applied { manager?.onContextSettled?() }
        evaluationDone()
        return again
    }

    /// One `/eval` call. False when its reply was not applied.
    private func evaluate() async throws -> Bool {
        guard let manager, let held = eligibility, let targetingVersion = held.targetingVersion else { return false }
        let version = contextVersion
        recentEvents.removeAll(where: isTooOld)
        if recentEvents.count > Self.maxRecentEvents {
            guard abs(nowMs() - refreshedInsteadAt) >= 60_000 else { return false }
            refreshedInsteadAt = nowMs()
            await manager.refresh(force: true, holdsCampaigns: false, marksCampaigns: false)
            return false
        }
        // The server refuses events its own clock finds too old or in the future.
        let events = recentEvents.filter { !held.campaignsChangedBy($0).isEmpty }.map { event in
            event.merging(["occurredAt": toServerTime(event["occurredAt"] as? Int64 ?? 0)]) { $1 }
        }
        guard let (response, reply) = try await manager.post(
            DigiaEndpoints.eval, timeout: 5, ["targetingVersion": targetingVersion, "recentEvents": events])
        else { return false }
        if response.statusCode == 409 {
            await manager.refresh(force: true, holdsCampaigns: false, marksCampaigns: false)
            return false
        }
        guard response.statusCode == 200, contextVersion == version, let next = CampaignEligibility(reply),
              next.targetingVersion == targetingVersion, eligibility?.targetingVersion == targetingVersion,
              held.campaigns.keys.allSatisfy({ next.campaigns[$0] != nil })
        else { return false }
        updateEligibility(next)
        invalidate(marked)
        manager.saveContext()
        return true
    }
}
