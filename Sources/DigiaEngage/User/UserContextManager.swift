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

    private(set) var userId: String?
    /// Host-issued proof of `userId`.
    private(set) var userHash: String?
    private var configured = false
    /// Whether this session already reported an unverified `userHash`.
    private var unverifiedReported = false
    /// Whether this session already reported `userId` as identified without a hash.
    private var missingHashReported = false

    let attributes: UserAttributes
    let liveEligibility: LiveEligibility
    private var context: UserContext?

    /// Requests are numbered as they start.
    private var requestCount = 0
    /// The newest request whose reply is applied. A user change skips all before it: comparing user
    /// ids is not enough, a user who left can be back.
    private var appliedRequest = 0
    /// The same for `/userContext` alone: `/eval` knows nothing about attributes, so it never outranks one.
    private var appliedContextRequest = 0

    func takeTicket() -> Int {
        requestCount += 1
        return requestCount
    }

    /// Whether an `/eval` reply is for the current user and newer than everything applied.
    func isCurrent(_ ticket: Int) -> Bool { ticket > appliedRequest }

    init(
        storage: LocalStorage,
        networkClient: any NetworkClient,
        nowMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.storage = storage
        self.networkClient = networkClient
        self.nowMs = nowMs
        attributes = UserAttributes(storage: storage, nowMs: nowMs)
        // Before the campaign download: an attribute set during it must not replace the saved ones.
        attributes.load(storage.string(forKey: ownerKey))
        liveEligibility = LiveEligibility(networkClient: networkClient, nowMs: nowMs)
        liveEligibility.manager = self
    }

    /// Whatever the backend merged, with any local change the backend has not
    /// seen yet layered on top. Rules compare these typed values.
    var resolvedValues: [String: Any] { attributes.values(over: context) }

    /// ``resolvedValues`` as text, for a campaign to interpolate.
    var resolvedAttributes: [String: String] { resolvedValues.mapValues(attributeText) }

    /// A status in `campaignEligibility` replaces the campaign's place in `campaigns`.
    var eligibleCampaigns: [String] {
        guard let context else { return [] }
        guard let current = liveEligibility.current else { return context.campaigns }
        let ordinary = context.campaigns.filter { current.campaigns[$0] == nil }
        return ordinary + current.campaigns.keys.filter { liveEligibility.isEligible($0) }
    }

    /// For the log: `missing`, `stale` or `fresh`.
    var contextState: String {
        guard context != nil else { return "missing" }
        return needsRefresh ? "stale" : "fresh"
    }

    /// Whether the cached context is gone or past its expiry.
    var needsRefresh: Bool {
        guard let context else { return true }
        return context.userHash != userHash || context.isExpired(nowMs: nowMs())
    }

    /// `restoredUserId` is whoever the SDK already knows about from a previous
    /// run: the host app does not call `setUserId` again on a relaunch.
    func configure(restoredUserId: String?, restoredUserHash: String? = nil) {
        configured = true
        if attributes.owner != restoredUserId { dropPreviousUser(restoredUserId) }
        announced = false
        userId = restoredUserId
        userHash = restoredUserId == nil ? nil : restoredUserHash
        let reply = savedReply
        context = UserContext(json: reply)
        liveEligibility.restore(reply?["campaignEligibility"])
    }

    private var savedReply: [String: Any]? { storage.json(forKey: contextKey) as? [String: Any] }

    /// Merges `new` into what we already hold and syncs if anything moved.
    ///
    /// Values are `String`, number, `Bool` or `[String]`. Others are dropped.
    func setUserAttributes(_ new: [String: Any]) async {
        guard mergeAttributes(new) else { return }
        holdForRefresh()
        defer { releaseUnusedHold() }
        await refresh()
    }

    /// The synchronous half of ``setUserAttributes(_:)``: rules read the merged
    /// attributes as soon as this returns. False when nothing was storable.
    func mergeAttributes(_ new: [String: Any]) -> Bool {
        attributes.set(new)
    }

    /// Drops `names`, imported values included. False when there are none.
    func removeAttributes(_ names: [String]) -> Bool {
        attributes.remove(names)
    }

    /// Sends the changes without making the caller wait.
    func syncAttributes() {
        // Open now, so an event sent in the same tick is held.
        holdForRefresh()
        Task {
            defer { releaseUnusedHold() }
            await refresh()
        }
    }

    /// Drops the cached data of the previous user at once. Call it before the
    /// identity changes, so no rule reads that data for `userId`.
    func dropPreviousUser(_ userId: String?) {
        announced = true
        let previous = attributes.owner
        attributes.switchUser(to: userId)
        storage.set(userId, forKey: ownerKey)
        if let userId, userId == previous || previous == nil { return }
        // A nil user also discards a fetch still in flight for the previous one.
        self.userId = nil
        userHash = nil
        context = nil
        storage.remove(forKey: contextKey)
        appliedRequest = requestCount
        appliedContextRequest = requestCount
        // Decides the triggers that wait, so only now that nothing of the previous user is left.
        liveEligibility.reset()
    }

    /// Whether ``dropPreviousUser(_:)`` named the user the host app asked for last. A user change
    /// still on its way for anyone else is out of date, and applying it would hand that user the
    /// attributes the host app has just set for the current one.
    private var announced = false

    /// Called when the host app identifies a user, or clears it.
    func onUserIdChanged(_ userId: String?, userHash: String? = nil) async {
        if announced && attributes.owner != userId { return }
        if !announced {
            dropPreviousUser(userId)
            announced = false
        }
        let userChanged = userId != self.userId
        if userChanged {
            unverifiedReported = false
            missingHashReported = false
        }
        let changed = userChanged || userHash != self.userHash
        if changed {
            appliedRequest = requestCount
            appliedContextRequest = requestCount
        }
        self.userId = userId
        self.userHash = userId == nil ? nil : userHash
        if userId == nil || userChanged { onContextSettled?() }
        guard let userId else { return }
        if (userHash ?? "").isEmpty, !missingHashReported {
            missingHashReported = true
            log.d(
                "userId set without a userHash — imported attributes are withheld",
                stage: .session,
                reason: TimelineReason.userHashUnverified,
                extras: ["cause": "missing_hash", "user_ref": userRef(userId)]
            )
        }
        await refresh(force: changed)
    }

    /// Fetches the context, skipping the call when there is nothing to learn:
    /// a user whose attributes have not changed and whose cached context is
    /// still valid makes no request.
    ///
    /// `holdsCampaigns` is false for a refresh that must not make an
    /// `audienceGated` campaign wait, such as the one on return to the app.
    func refresh(force: Bool = false, holdsCampaigns: Bool = true) async {
        // A wait opened ahead of this call is ended by it, fetch or not.
        // Only a refresh that has a user can end it: without one it fetches
        // nothing, and the wait belongs to the refresh of the user about to be set.
        let opened = userId == nil ? nil : pendingHold
        if opened != nil { pendingHold = nil }
        defer { opened?() }
        await refreshNow(force: force, holdsCampaigns: holdsCampaigns && opened == nil)
    }

    // Prepare the next write only after the preceding acknowledgement. A slow
    // request for one account must not delay another account's context.
    private var writes: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Returns once no attribute write is out, so `/eval` never reads the user before their attributes are saved.
    func awaitProfile() async {
        while let userId, writes[userId] != nil {
            await withCheckedContinuation { writes[userId]?.append($0) }
        }
    }

    func refreshNow(force: Bool, holdsCampaigns: Bool, marksRecent: Bool = true) async {
        guard configured, let userId, let url = URL(string: DigiaEndpoints.userContext) else { return }
        var waited = 0
        while writes[userId] != nil {
            await withCheckedContinuation { writes[userId]?.append($0) }
            waited += 1
            // The second write waited for was prepared after this call, so it carried its changes.
            // Offline, a burst must not time out once per call.
            guard self.userId == userId, waited < 2 else { return }
        }
        guard let batch = attributes.prepare(force: force, isDue: needsRefresh) else { return }
        if batch.hasChanges { writes[userId] = [] }
        defer {
            if batch.hasChanges { writes.removeValue(forKey: userId)?.forEach { $0.resume() } }
        }
        var body = batch.fields
        body["userId"] = userId
        body["userHash"] = userHash

        let fetchEnded = holdsCampaigns ? onFetchStarted?() : nil
        defer { fetchEnded?() }
        let ticket = takeTicket()
        do {
            let request = NetworkRequest(
                url: url,
                method: .post,
                headers: ["Content-Type": "application/json"],
                body: try JSONSerialization.data(withJSONObject: body),
                connectTimeout: 10,
                readTimeout: 10
            )
            let response = try await networkClient.execute(request: request)
            let payload = response.statusCode == 200 ? Self.payload(of: response.body) : nil
            let isCurrent = ticket > appliedContextRequest
            if let payload { attributes.settle(batch, reply: payload, isCurrent: isCurrent) }
            guard isCurrent else { return }

            guard response.statusCode == 200 else {
                log.w(
                    "User context fetch failed — HTTP \(response.statusCode)",
                    stage: .session,
                    reason: TimelineReason.userContextFailed,
                    extras: ["http_status": "\(response.statusCode)"]
                )
                return
            }
            guard var payload else {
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

            if userHash != nil, ruleIsBool(payload["verified"]), payload["verified"] as? Bool == false, !unverifiedReported {
                unverifiedReported = true
                log.d(
                    "userHash not verified — imported attributes are withheld",
                    stage: .session,
                    reason: TimelineReason.userHashUnverified,
                    extras: ["cause": "server_unverified", "user_ref": userRef(userId)]
                )
            }
            payload["expiresAtMs"] = nowMs() + Self.expirySeconds(payload["expiresInSeconds"]) * 1000
            payload["userHash"] = body["userHash"]
            context = UserContext(json: payload)
            appliedContextRequest = ticket
            if ticket > appliedRequest {
                appliedRequest = ticket
                liveEligibility.contextApplied(payload["campaignEligibility"], marksRecent: marksRecent)
            }
            log.d("User context ready (campaigns=\(context?.campaigns.count ?? 0), attributes=\(context?.attributes.count ?? 0))")
            storeEligibility(in: payload)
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

    /// Saves `reply`, or the saved one, with the eligibility as it is now: a restart must not bring
    /// back an older decision.
    func storeEligibility(in reply: [String: Any]? = nil) {
        guard var json = reply ?? savedReply else { return }
        json["campaignEligibility"] = liveEligibility.cached
        storage.set(json: json, forKey: contextKey)
    }

    /// The reply to the `/eval` call of `ticket` changed the eligibility.
    func eligibilityChanged(_ ticket: Int) {
        appliedRequest = ticket
        storeEligibility()
        onContextSettled?()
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
    nonisolated static func payload(of body: Data?) -> [String: Any]? {
        guard let body, let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        if let data = json["data"] as? [String: Any], let response = data["response"] { return response as? [String: Any] }
        if let response = json["response"] { return response as? [String: Any] }
        return json
    }
}
