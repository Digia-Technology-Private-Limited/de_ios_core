import Foundation

private let maxServerTimeMs = 4_102_444_800_000.0 // Year 2100
private let log = DigiaLogger("user")

/// Whether the user may see each segment-gated campaign now: the reply's `campaignEligibility`.
struct CampaignEligibility {
    let targetingVersion: String
    var campaigns: [String: [String: Any]]
    let serverTime: Int64?

    /// `reply` is one of `/userContext` or `/eval`. Nil when no campaign has an audience.
    init?(_ reply: [String: Any]?) {
        guard let map = reply?["campaignEligibility"] as? [String: Any], ruleJSONNumber(map["version"]) == 1,
              let version = map["targetingVersion"] as? String, let entries = map["campaigns"] as? [String: Any]
        else { return nil }
        targetingVersion = version
        campaigns = entries.mapValues {
            var entry = $0 as? [String: Any] ?? [:]
            if !["eligible", "notEligible"].contains(entry["status"] as? String ?? "") { entry["status"] = "unknown" }
            return entry
        }
        serverTime = ruleJSONNumber(map["serverTime"] ?? reply?["serverTime"]).flatMap {
            $0 > 0 && $0 < maxServerTimeMs ? Int64($0) : nil
        }
    }

    var json: [String: Any] {
        var json: [String: Any] = ["version": 1, "campaigns": campaigns]
        json["targetingVersion"] = targetingVersion
        json["serverTime"] = serverTime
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

/// The limits of the live check, from `getSdkConfig`.
struct EligibilityLimits: Equatable, Sendable {
    /// How long a trigger, and one /eval call, waits at most.
    let waitMs: Int
    /// Events within this time share one call.
    let groupingDelayMs: Int
    /// The server takes no more. The oldest go first.
    let maxRecentEvents: Int
    /// The server drops an event older than an hour.
    let maxEventAgeMs: Int

    static let defaults = EligibilityLimits(waitMs: 5000, groupingDelayMs: 100, maxRecentEvents: 100, maxEventAgeMs: 3_300_000)
}

/// Keeps the user's `campaignEligibility` up to date while the app is open: which campaigns an event
/// or a passed `validUntil` puts in doubt, and the `/eval` calls that settle them.
@MainActor
final class LiveEligibility {
    var limits = EligibilityLimits.defaults {
        didSet { trimRecentEvents() }
    }
    private static let maxFutureSkewMs: Double = 60_000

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
    private var serverOffsetMs: Double?
    /// The server's time as the campaign bundle gave it, or nil.
    var serverNowMs: () -> Int64? = { nil }

    /// Campaigns to evaluate again. After a failed call they stay, for the next event or trigger.
    private var marked: Set<String> = []
    /// Campaigns whose triggers wait: the running or coming `/eval` call covers them.
    private var evaluating: Set<String> = []
    private var evaluation: Task<Void, Never>?
    private var waiters: [UUID: (keys: Set<String>, then: (Set<String>) -> Void)] = [:]

    init(nowMs: @escaping () -> Int64) { self.nowMs = nowMs }

    /// Calls `then` with each group of `keys` as its check ends.
    func eligibilitySettled(_ keys: Set<String>, then: @escaping (Set<String>) -> Void) {
        let id = UUID()
        waiters[id] = (keys, then)
        Task { [weak self, waitMs = limits.waitMs] in
            await MonotonicClock.sleep(ms: waitMs)
            self?.waiters[id] = nil
        }
        endEvaluations()
    }

    private func endEvaluations() {
        let active = evaluating
        for (id, waiter) in waiters {
            let ready = waiter.keys.subtracting(active)
            guard !ready.isEmpty, waiters[id] != nil else { continue }
            let remaining = waiter.keys.intersection(active)
            waiters[id] = remaining.isEmpty ? nil : (remaining, waiter.then)
            waiter.then(ready)
        }
    }

    func eligibleCampaigns(_ campaigns: [String]) -> [String] {
        guard let listed = eligibility?.campaigns else { return campaigns }
        return campaigns.filter { listed[$0] == nil }
            + listed.filter { $1["status"] as? String == "eligible" && !isUncertain($0, $1) }.keys
    }

    private func isUncertain(_ key: String, _ entry: [String: Any]) -> Bool {
        evaluating.contains(key) || marked.contains(key) || expired(entry)
    }

    /// Device time corrected by the server's, so a phone with a wrong clock behaves like any other.
    private func toServerTime(_ deviceMs: Double) -> Double {
        if let serverOffsetMs { return deviceMs + serverOffsetMs }
        guard let server = serverNowMs(), server > 0, Double(server) < maxServerTimeMs else { return deviceMs }
        return deviceMs + (Double(server) - Double(nowMs()))
    }

    private func expired(_ entry: [String: Any]) -> Bool {
        guard let until = entry["validUntil"], !(until is NSNull) else { return false }
        guard let untilMs = ruleJSONNumber(until), (0...maxServerTimeMs).contains(untilMs) else { return true }
        return toServerTime(Double(nowMs())) >= untilMs
    }

    private func updateEligibility(_ next: CampaignEligibility?) {
        eligibility = next
        serverOffsetMs = next?.serverTime.map { Double($0) - Double(nowMs()) }
    }

    var isCallingForTest: Bool { !evaluating.isEmpty && marked.isEmpty }

    /// Another user, or the start, with the eligibility that was `saved`.
    func reset(saved: CampaignEligibility? = nil, answered: Bool? = nil) {
        self.answered = answered ?? (self.answered && eligibility == nil)
        eligibility = saved
        recentEvents = []
        serverOffsetMs = nil
        marked = []
        evaluating = []
        evaluation?.cancel()
        evaluation = nil
        waiters.removeAll()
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
        endEvaluations()
    }

    /// Marks before the event reaches the trigger engine, so the same trigger waits for its result.
    func record(_ event: [String: Any], occurredAt: Date, isAppEvent: Bool) {
        if answered && eligibility == nil { return }
        let time = (occurredAt.timeIntervalSince1970 * 1000).rounded(.towardZero)
        guard (0...maxServerTimeMs).contains(time) else { return }
        // Neither: an SDK health event.
        guard isAppEvent || event["campaign_id"] != nil else { return }
        let properties = event["properties"] as? [String: Any]
        var recent: [String: Any] = ["source": isAppEvent ? "app" : "campaign"]
        recent["id"] = event["event_id"]
        recent["name"] = event["event_name"]
        recent["occurredAt"] = time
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
        trimRecentEvents()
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

    private func trimRecentEvents() {
        let extra = recentEvents.count - limits.maxRecentEvents
        if extra > 0 { recentEvents.removeFirst(extra) }
    }

    private func isTooOld(_ event: [String: Any]) -> Bool {
        let age = Double(nowMs()) - (event["occurredAt"] as? Double ?? 0)
        return !(-Self.maxFutureSkewMs...Double(limits.maxEventAgeMs)).contains(age)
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
            while let delay = self?.limits.groupingDelayMs {
                // Groups the events of one action.
                await MonotonicClock.sleep(ms: delay)
                await self?.manager?.awaitProfile()
                if await self?.evaluateMarked() != true { break }
            }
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
        endEvaluations()
        return again
    }

    /// One `/eval` call. False when its reply was not applied.
    private func evaluate() async throws -> Bool {
        guard let manager, let held = eligibility, let events = recentEventsForRequest() else { return false }
        let targetingVersion = held.targetingVersion
        let version = contextVersion
        guard let (response, reply) = try await manager.post(
            DigiaEndpoints.eval, timeout: Double(limits.waitMs) / 1000, ["targetingVersion": targetingVersion, "recentEvents": events]),
            response.statusCode == 200, contextVersion == version, let reply
        else { return false }
        if ruleIsBool(reply["targetingOutdated"]), reply["targetingOutdated"] as? Bool == true {
            await manager.refreshContext()
            return false
        }
        guard let next = CampaignEligibility(reply),
              next.targetingVersion == targetingVersion, eligibility?.targetingVersion == targetingVersion,
              held.campaigns.keys.allSatisfy({ next.campaigns[$0] != nil })
        else { return false }
        updateEligibility(next)
        invalidate(marked)
        manager.saveContext()
        return true
    }

    /// Events the stored counts may miss, for both evaluation and grantChance. Nil when no campaign has an audience.
    func recentEventsForRequest() -> [[String: Any]]? {
        guard let eligibility else { return nil }
        recentEvents.removeAll(where: isTooOld)
        return recentEvents.compactMap { event in
            guard !eligibility.campaignsChangedBy(event).isEmpty, let time = event["occurredAt"] as? Double else { return nil }
            let corrected = toServerTime(time)
            guard (0...maxServerTimeMs).contains(corrected) else { return nil }
            return event.merging(["occurredAt": Int64(corrected)]) { $1 }
        }
    }
}
