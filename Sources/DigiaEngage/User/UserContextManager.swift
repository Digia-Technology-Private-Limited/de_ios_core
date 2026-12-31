import CryptoKit
import Foundation

private let log = DigiaLogger("user")

private let contextKey = "context"
/// The user the cached context and attributes describe.
private let ownerKey = "context_owner"

/// The context's life when the backend names none.
private let defaultExpirySeconds = 900

/// A short digest of `userId`: lets the health sink tell one user's
/// `user_hash_unverified` from another's without the id itself leaving the
/// manager. Dedup only; never health detail.
private func userRef(_ userId: String) -> String {
    String(SHA256.hash(data: Data(userId.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16))
}

/// The current user's server-side context and the attributes the host app
/// has set. Port of Flutter's `UserContextManager`; one instance per
/// ``SDKServices``.
@MainActor
final class UserContextManager {
    private let storage: LocalStorage
    private let networkClient: any NetworkClient
    private let nowMs: () -> Int64

    /// Called when a refresh that holds gated campaigns starts its request; the
    /// closure it returns is called when that request ends, however it ends.
    var onFetchStarted: (() -> () -> Void)?

    /// Called whenever the eligible campaign keys were set or cleared: a first load, a refresh,
    /// an attribute change or a user change. The splash cache re-selects on it.
    var onContextSettled: (() -> Void)?

    /// A wait opened by ``holdForRefresh()``, taken over by the next
    /// ``refresh(force:holdsCampaigns:)`` that has a user, or released by the
    /// last ``releaseUnusedHold()``.
    private var pendingHold: (() -> Void)?

    /// How many callers of ``holdForRefresh()`` have not yet released. The wait
    /// ends only when all have, so one caller cannot end the wait another
    /// opened for a user change still on its way.
    private var holders = 0

    /// Opens the wait for gated campaigns now, ahead of the refresh that will
    /// end it, so a trigger sent before that refresh starts is still held.
    func holdForRefresh() {
        holders += 1
        if pendingHold == nil { pendingHold = onFetchStarted?() }
    }

    /// Ends a wait that no refresh took over, once every holder has released.
    func releaseUnusedHold() {
        if holders > 0 { holders -= 1 }
        if holders > 0 { return }
        let end = pendingHold
        pendingHold = nil
        end?()
    }

    /// The user requests are sent for: nil while signed out, and until ``onUserIdChanged(_:userHash:)`` has run.
    private var userId: String?
    /// The user the host app asked for last. What is held here is always theirs.
    private var announcedUserId: String?
    /// Host-issued proof of `userId`.
    private var userHash: String?
    /// What was reported about `userHash`, so that each cause is reported once per session and user.
    private var reportedHashWarnings: Set<String> = []

    private let attributes: UserAttributes
    let liveEligibility: LiveEligibility
    private var context: UserContext?

    /// The current user's request, which the next one waits for so that changes arrive in order.
    private var inFlight: Task<Void, Never>?
    var hasPendingUserContextForTest: Bool { inFlight != nil }
    private var requestsStarted = 0
    /// Goes up when the user or their hash changes. A reply is ignored if this went up while its request
    /// was out: it describes the previous user.
    private var userSwitchCount = 0

    init(
        storage: LocalStorage,
        networkClient: any NetworkClient,
        nowMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.storage = storage
        self.networkClient = networkClient
        self.nowMs = nowMs
        attributes = UserAttributes(storage: storage)
        liveEligibility = LiveEligibility(nowMs: nowMs)
        liveEligibility.manager = self
    }

    var attributesSnapshot: [String: Any] { attributes.setByApp }

    var resolvedValues: [String: Any] { attributes.currentValues(context) }

    /// ``resolvedValues`` as text, for a campaign to interpolate.
    var resolvedAttributes: [String: String] { resolvedValues.mapValues(attributeText) }

    /// `campaigns`, with the status in `campaignEligibility` deciding for each campaign it lists.
    var eligibleCampaigns: [String] {
        liveEligibility.eligibleCampaigns(context?.campaigns ?? [])
    }

    /// For the log: `missing`, `stale` or `fresh`.
    var contextState: String {
        guard let context else { return "missing" }
        return context.userHash != userHash || context.isExpired(nowMs: nowMs()) ? "stale" : "fresh"
    }

    /// Keeps an event of the current user that goes to `/track`.
    func recordEvent(_ event: [String: Any], occurredAt: Date, isAppEvent: Bool) {
        guard let userId = event["user_id"] as? String, userId == announcedUserId else { return }
        liveEligibility.record(event, occurredAt: occurredAt, isAppEvent: isAppEvent)
    }

    /// Returns once no `/userContext` request is out, so `/eval` never reads the user before their attributes are saved.
    func awaitProfile() async {
        while let active = inFlight {
            await ended(active)
            await Task.yield() // Let a queued write take over.
        }
    }

    /// Saves the context with the eligibility as it is now: a restart must not bring back an older decision.
    func saveContext() {
        guard var json = context?.json else { return }
        json["campaignEligibility"] = liveEligibility.eligibility?.json
        storage.set(json: json, forKey: contextKey)
    }

    /// The SDK loaded its identity: restores the last user, dropping the cache when it described
    /// someone else.
    func configure(restoredUserId: String?, restoredUserHash: String? = nil) {
        userSwitchCount += 1
        inFlight = nil
        announcedUserId = storage.string(forKey: ownerKey)
        attributes.loadFromDisk()
        let saved = storage.json(forKey: contextKey) as? [String: Any]
        context = UserContext(json: saved)
        if announcedUserId != restoredUserId { dropPreviousUser(restoredUserId) }
        userId = restoredUserId
        userHash = restoredUserId == nil ? nil : restoredUserHash
        let eligibility = context == nil ? nil : CampaignEligibility(saved)
        liveEligibility.reset(saved: eligibility, answered: context != nil && (eligibility == nil || contextState == "fresh"))
    }

    /// Sets or removes (nil) attributes of the current user on this phone. Campaign rules see the new values
    /// at once; the server gets them with the next ``refresh(force:holdsCampaigns:)``.
    func changeAttributes(_ newValues: [String: Any?]) {
        attributes.recordChanges(newValues, recentContext: contextState == "fresh" ? context : nil)
    }

    /// Hands everything held here from the previous user to `nextUserId` at once. Call it before the
    /// identity changes, so no rule reads the old data for the new user.
    func dropPreviousUser(_ nextUserId: String?) {
        if nextUserId != nil, nextUserId == announcedUserId { return }
        // Values set while signed out become those of the next user.
        if announcedUserId != nil || nextUserId == nil { attributes.clear() }
        liveEligibility.reset()
        context = nil
        storage.remove(forKey: contextKey)
        storage.set(nextUserId, forKey: ownerKey)
        announcedUserId = nextUserId
        userId = nil
        userHash = nil
        userSwitchCount += 1
        inFlight = nil
        reportedHashWarnings = []
    }

    /// Called when the host app identifies a user, after ``dropPreviousUser(_:)``; nil clears. A new
    /// `userHash` for the same user is a change too: the server may now return the imported attributes.
    func onUserIdChanged(_ nextUserId: String?, userHash: String? = nil) {
        guard nextUserId == announcedUserId else { return }  // Overtaken by a later call.
        if nextUserId != userId || userHash != self.userHash { userSwitchCount += 1 }
        userId = nextUserId
        self.userHash = userHash
        guard let nextUserId else {
            onContextSettled?()
            return
        }
        if (userHash ?? "").isEmpty, reportedHashWarnings.insert("missing_hash").inserted {
            log.d(
                "userId set without a userHash — imported attributes are withheld",
                stage: .session,
                reason: TimelineReason.userHashUnverified,
                extras: ["cause": "missing_hash", "user_ref": userRef(nextUserId)]
            )
        }
    }

    func refreshContext() async {
        await refresh(force: true, holdsCampaigns: false, marksCampaigns: false)
    }

    /// Fetches the context, skipping the call when there is nothing to learn:
    /// a user whose attributes have not changed and whose cached context is
    /// still valid makes no request.
    ///
    /// `holdsCampaigns` is false for a refresh that must not make an
    /// `audienceGated` campaign wait, such as the one on return to the app.
    /// `marksCampaigns` is false for one that `/eval` started.
    func refresh(force: Bool = false, holdsCampaigns: Bool = true, marksCampaigns: Bool = true) async {
        guard let account = userId else { return }
        let opened = pendingHold
        pendingHold = nil
        defer { opened?() }
        let before = requestsStarted
        while let active = inFlight {
            await ended(active)
            guard account == userId else { return }
        }
        // A request that started after this call's change was stored carried it. Offline, a burst
        // must not time out once per call.
        guard force || requestsStarted == before else { return }
        requestsStarted += 1
        let request = Task {
            await refreshNow(
                account, force: force, holdsCampaigns: holdsCampaigns && opened == nil, marksCampaigns: marksCampaigns)
        }
        inFlight = request
        await ended(request)
    }

    private func ended(_ request: Task<Void, Never>) async {
        await request.value
        if inFlight == request { inFlight = nil }
    }

    private func refreshNow(_ account: String, force: Bool, holdsCampaigns: Bool, marksCampaigns: Bool) async {
        guard account == userId, let syncRequest = attributes.buildSyncRequest(isRefreshDue: force || contextState != "fresh") else { return }
        let fetchEnded = holdsCampaigns ? onFetchStarted?() : nil
        defer { fetchEnded?() }
        do {
            guard let (response, reply) = try await post(DigiaEndpoints.userContext, syncRequest.fields) else { return }

            guard response.statusCode == 200 else {
                log.w(
                    "User context fetch failed — HTTP \(response.statusCode)",
                    stage: .session,
                    reason: TimelineReason.userContextFailed,
                    extras: ["http_status": "\(response.statusCode)"]
                )
                return
            }
            guard var payload = reply else {
                // Valid JSON that is not an object is ignored, as on Flutter; a body that does not
                // parse at all is a failed fetch, and the cached copy stays.
                if Self.isMalformedJSON(response.body) {
                    log.w(
                        "User context fetch failed — continuing with the cached copy",
                        stage: .session,
                        reason: TimelineReason.userContextFailed,
                        // Flutter reports a body Dio cannot decode as an unclassified DioException.
                        extras: ["cause": "unknown"]
                    )
                }
                return
            }
            attributes.applyServerReply(syncRequest, reply: payload)
            let dropped = stringList(payload["droppedAttributes"])
            if !dropped.isEmpty {
                log.w("User attributes rejected by the server: \(dropped.joined(separator: ", "))")
            }
            if userHash != nil, ruleIsBool(payload["verified"]), payload["verified"] as? Bool == false,
                reportedHashWarnings.insert("server_unverified").inserted
            {
                log.d(
                    "userHash not verified — imported attributes are withheld",
                    stage: .session,
                    reason: TimelineReason.userHashUnverified,
                    extras: ["cause": "server_unverified", "user_ref": userRef(account)]
                )
            }
            payload["expiresAtMs"] = nowMs() + Self.expirySeconds(payload["expiresInSeconds"]) * 1000
            payload["userHash"] = userHash
            context = UserContext(json: payload)
            liveEligibility.contextApplied(CampaignEligibility(payload), marks: marksCampaigns)
            saveContext()
            log.d("User context ready (campaigns=\(context?.campaigns.count ?? 0), attributes=\(context?.attributes.count ?? 0))")
            onContextSettled?()
        } catch {
            // The cached copy is kept: an expired context on a dead network is
            // better than none.
            log.w(
                "User context fetch failed — continuing with the cached copy",
                error: error.localizedDescription,
                stage: .session,
                reason: TimelineReason.userContextFailed,
                extras: ["cause": String(describing: type(of: error))]
            )
        }
    }

    /// Posts `fields` with the current user. Nil when there is none, or the user changed before the reply.
    func post(
        _ endpoint: String, timeout: TimeInterval = 10, _ fields: [String: Any]
    ) async throws -> (response: NetworkResponse, reply: [String: Any]?)? {
        guard let userId, let url = URL(string: endpoint) else { return nil }
        var body = fields
        body["userId"] = userId
        body["userHash"] = userHash
        let sentChanges = userSwitchCount
        let (response, reply) = try await Self.execute(networkClient, url, timeout, UncheckedSendable(body))
        return sentChanges == userSwitchCount ? (response, reply.value) : nil
    }

    /// Writes and reads JSON off the main thread: it can hold 100 events and every gated campaign.
    private nonisolated static func execute(
        _ client: any NetworkClient, _ url: URL, _ timeout: TimeInterval, _ body: UncheckedSendable<[String: Any]>
    ) async throws -> (NetworkResponse, UncheckedSendable<[String: Any]?>) {
        let response = try await client.execute(request: NetworkRequest(
            url: url,
            method: .post,
            headers: ["Content-Type": "application/json"],
            body: try JSONSerialization.data(withJSONObject: body.value),
            connectTimeout: timeout,
            readTimeout: timeout
        ))
        return (response, UncheckedSendable(replyPayload(response.body)))
    }

    /// The context's lifetime. A JSON number only (a boolean is not one), whole
    /// seconds; a value no real clock reaches falls back to the default, so the
    /// millisecond arithmetic cannot overflow.
    static func expirySeconds(_ raw: Any?) -> Int64 {
        let limit = 3_153_600_000.0  // 100 years
        guard let seconds = ruleJSONNumber(raw), seconds.isFinite, abs(seconds) <= limit else {
            return Int64(defaultExpirySeconds)
        }
        return Int64(seconds)
    }

    /// True when `body` is non-empty and not JSON. A scalar or an array is valid JSON.
    private static func isMalformedJSON(_ body: Data?) -> Bool {
        guard let body, !body.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) else { return false }
        return (try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed)) == nil
    }

    /// Unwraps the `{isSuccess, data: {response}}` envelope every Engage SDK
    /// endpoint replies with, tolerating a bare body so a shape change degrades
    /// to reading what is there. Mirrors the campaign fetcher.
    private nonisolated static func replyPayload(_ body: Data?) -> [String: Any]? {
        guard let body, let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        if ruleIsBool(json["isSuccess"]), json["isSuccess"] as? Bool == false { return nil }
        if let data = json["data"] as? [String: Any], let response = data["response"] { return response as? [String: Any] }
        if let response = json["response"] { return response as? [String: Any] }
        return json
    }
}
