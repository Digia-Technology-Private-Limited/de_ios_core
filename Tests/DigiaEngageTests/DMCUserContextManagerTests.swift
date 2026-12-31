import Foundation
import Testing
@testable import DigiaEngage

/// Answers the userContext call and keeps each body it was sent.
private final class ContextServer: NetworkClient, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [[String: Any]] = []
    private var reply: () throws -> [String: Any] = { [:] }
    private var raw: Data?
    private var isHolding = false
    private var held: [CheckedContinuation<Void, Never>] = []

    /// Requests from now on wait, each for one ``releaseNext()``.
    func hold() { lock.withLock { isHolding = true } }

    func releaseNext() { lock.withLock { held.isEmpty ? nil : held.removeFirst() }?.resume() }

    func stopHolding() {
        let remaining = lock.withLock {
            isHolding = false
            defer { held.removeAll() }
            return held
        }
        for request in remaining { request.resume() }
    }

    var heldCount: Int { lock.withLock { held.count } }

    var sent: [[String: Any]] { lock.withLock { bodies } }

    /// The changes of the last request, by name; NSNull for a removal.
    var sentChanges: [String: Any] {
        let changes = sent.last?["attributeChanges"] as? [[String: Any]] ?? []
        return Dictionary(uniqueKeysWithValues: changes.map { ($0["name"] as! String, $0["value"] ?? NSNull()) })
    }

    func respond(with body: [String: Any]) {
        lock.withLock { reply = { body } }
    }

    /// Answers the next calls with this body as is, not wrapped in the envelope.
    func respondRaw(_ text: String) {
        lock.withLock { raw = Data(text.utf8) }
    }

    func fail() {
        lock.withLock { reply = { throw URLError(.notConnectedToInternet) } }
    }

    func execute(request: NetworkRequest) async throws -> NetworkResponse {
        if let data = request.body, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            lock.withLock { bodies.append(json) }
        }
        await withCheckedContinuation { waiting in
            lock.withLock {
                if isHolding { held.append(waiting) } else { waiting.resume() }
            }
        }
        if let raw = lock.withLock({ raw }) {
            return NetworkResponse(statusCode: 200, headers: [:], body: raw, isSuccessful: true)
        }
        var body = try lock.withLock { reply }()
        if body["attributesSaved"] == nil { body["attributesSaved"] = true }
        // The envelope the backend really replies with.
        let data = try JSONSerialization.data(withJSONObject: ["isSuccess": true, "data": ["response": body]])
        return NetworkResponse(statusCode: 200, headers: [:], body: data, isSuccessful: true)
    }

    func executeCapped(request: NetworkRequest, maxBytes: Int) async throws -> NetworkResponse {
        let response = try await execute(request: request)
        guard let body = response.body, body.count > maxBytes else { return response }
        return NetworkResponse(
            statusCode: response.statusCode,
            headers: response.headers,
            body: Data(body.prefix(maxBytes + 1)),
            isSuccessful: response.isSuccessful)
    }

    func executeMultipart(request: MultipartUploadRequest) async throws -> NetworkResponse {
        NetworkResponse(statusCode: 200, headers: [:], body: nil, isSuccessful: true)
    }

    func openSseStream(request: NetworkRequest, handler: SseStreamHandler) -> CancellableSubscription {
        final class EmptySub: CancellableSubscription { func cancel() {} }
        return EmptySub()
    }
}

private final class RecordSink: DiagnosticSink, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [TimelineRecord] = []
    var records: [TimelineRecord] { lock.withLock { stored } }
    func accepts(_ record: TimelineRecord) -> Bool { true }
    func emit(_ record: TimelineRecord) { lock.withLock { stored.append(record) } }
}

private func same(_ a: Any?, _ b: [String: Any]) -> Bool {
    guard let a = a as? [String: Any] else { return false }
    return NSDictionary(dictionary: a).isEqual(to: b)
}

extension UserContextManager {
    /// As `SDKInstance.applyUserId` does it.
    fileprivate func switchTo(_ userId: String?, userHash: String? = nil) async {
        dropPreviousUser(userId)
        onUserIdChanged(userId, userHash: userHash)
        await refresh()
    }

    /// As `SDKInstance.changeUserAttributes` does it.
    fileprivate func setUserAttributes(_ values: [String: Any]) async {
        changeAttributes(typedAttributes(values))
        await refresh()
    }
}

/// Flutter: `test/user_context_manager_test.dart`.
@MainActor
@Suite("UserContextManager", .serialized)
struct DMCUserContextManagerTests {
    private let server = ContextServer()
    private let storage = UserDefaultsLocalStorage(defaults: UserDefaults(suiteName: "digia.test.\(UUID().uuidString)")!)

    private func manager(
        reply: [String: Any] = ["campaigns": [String](), "attributes": [String: Any](), "expiresInSeconds": 900],
        restoredUserId: String? = nil
    ) -> UserContextManager {
        server.respond(with: reply)
        let manager = UserContextManager(storage: storage, networkClient: server)
        manager.configure(restoredUserId: restoredUserId)
        return manager
    }

    @Test("a user change overtaken by another is not applied")
    func overtakenChangeIsNotApplied() async {
        let manager = manager(restoredUserId: "u1")

        manager.dropPreviousUser("u2") // setUserId("u2")
        manager.dropPreviousUser("u3") // setUserId("u3")
        manager.changeAttributes(["plan": "gold"]) // setUserAttributes: u3's
        manager.onUserIdChanged("u2") // the older change lands late
        manager.onUserIdChanged("u3")
        await manager.refresh()

        #expect(!server.sent.contains { $0["userId"] as? String == "u2" })
        #expect(server.sent.last?["userId"] as? String == "u3")
        #expect(same(server.sentChanges, ["plan": "gold"]))
        #expect(manager.attributesSnapshot["plan"] as? String == "gold")
    }

    @Test("a user change that lands after the one that overtook it is not applied")
    func lateOvertakenChangeIsNotApplied() async {
        let manager = manager(restoredUserId: "u1")
        manager.dropPreviousUser("u2")
        manager.dropPreviousUser("u3")
        manager.onUserIdChanged("u3")
        await manager.refresh()
        let before = server.sent.count

        manager.onUserIdChanged("u2")

        #expect(server.sent.count == before)
    }

    @Test("a logout of the same user overtaken by their login still clears the disk")
    func overtakenLogoutClearsDisk() async {
        let manager = manager(restoredUserId: "u1")
        manager.changeAttributes(["a_attr": 1])

        manager.dropPreviousUser(nil) // clearUserId()
        manager.dropPreviousUser("u1") // setUserId("u1"), same tick
        manager.onUserIdChanged(nil)
        manager.onUserIdChanged("u1")
        await manager.refresh()

        manager.configure(restoredUserId: "u1") // relaunch
        #expect(manager.attributesSnapshot["a_attr"] == nil)
    }

    // dmc-case: dmc.user_context.attributes_merge_fast
    @Test("attributes merge across calls rather than replacing")
    func attributesMerge() async {
        let manager = manager()
        await manager.switchTo("u1")

        await manager.setUserAttributes(["plan": "pro"])
        await manager.setUserAttributes(["cart": "3"])

        // A screen sending 'cart' must not clear the 'plan' another screen set.
        #expect(same(manager.attributesSnapshot, ["plan": "pro", "cart": "3"]))
        #expect(same(server.sentChanges, ["cart": "3"]))
    }

    // MARK: Live eligibility

    private func eligibility(_ entry: [String: Any], serverTime: Any = 0) -> CampaignEligibility? {
        CampaignEligibility(["serverTime": serverTime, "campaignEligibility": [
            "version": 1, "targetingVersion": "v", "campaigns": ["cart": entry],
        ] as [String: Any]])
    }

    @Test("unknown fails closed and unsupported versions use the legacy list")
    func unknownFailsClosed() {
        let live = LiveEligibility(nowMs: { 1000 })
        for time in [Int64.min, Int64.max] {
            live.reset()
            live.contextApplied(eligibility(["status": "eligible", "validUntil": time], serverTime: time), marks: true)
            #expect(live.eligibleCampaigns(["cart", "other"]) == ["other"])
            #expect(live.awaits("cart"))
        }
        live.reset(saved: eligibility(["status": "invalid"]))
        #expect(live.awaits("cart"))
        live.reset(saved: CampaignEligibility(["campaignEligibility": ["version": 2, "campaigns": [:], "targetingVersion": "v"] as [String: Any]]))
        #expect(live.eligibleCampaigns(["cart"]) == ["cart"])
    }

    private func cart(_ status: String = "eligible", validUntil: Int64? = nil) -> [String: Any] {
        var entry: [String: Any] = ["status": status, "reevaluateOn": [["source": "app", "name": "order"]]]
        entry["validUntil"] = validUntil
        return ["campaignEligibility": eligibility(entry)!.json]
    }

    private func order(_ manager: UserContextManager) {
        manager.recordEvent(["user_id": "asha", "event_name": "order"], occurredAt: Date(), isAppEvent: true)
    }

    private func waitFor(_ done: () -> Bool) async throws {
        for _ in 0..<300 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
        try #require(done())
    }

    @Test("a campaign that just became eligible is listed when settled is announced")
    func listedWhenSettled() async throws {
        let manager = manager(reply: cart("notEligible"))
        await manager.switchTo("asha")
        var listed: [[String]] = []
        manager.onContextSettled = { [weak manager] in listed.append(manager?.eligibleCampaigns ?? []) }
        server.respond(with: cart())
        order(manager)
        try await waitFor { !listed.isEmpty }
        #expect(listed == [["cart"]])
    }

    @Test("a failed call invalidates the last answer and ends the wait")
    func failureEndsWait() async throws {
        let manager = manager(reply: cart())
        await manager.switchTo("asha")
        server.fail()
        order(manager)
        var ready: Set<String> = []
        manager.liveEligibility.eligibilitySettled(["cart"]) { ready = $0 }
        try await waitFor { ready == ["cart"] }
        #expect(manager.eligibleCampaigns.isEmpty)
        #expect(manager.liveEligibility.awaits("cart"))
        manager.liveEligibility.reset()
    }

    @Test("an app killed during a call does not trust the old decision again")
    func relaunchDuringCheck() async throws {
        let manager = manager(reply: cart())
        await manager.switchTo("asha")
        server.hold()
        defer { server.stopHolding() }
        order(manager)
        try await waitFor { server.heldCount == 1 }
        manager.configure(restoredUserId: "asha")
        #expect(manager.eligibleCampaigns.isEmpty)
        #expect(manager.liveEligibility.awaits("cart"))
        server.stopHolding()
        try await waitFor { manager.eligibleCampaigns == ["cart"] }
        manager.configure(restoredUserId: "asha")
        #expect(manager.eligibleCampaigns == ["cart"])
    }

    @Test("a newer context settles an expired campaign while a call still runs")
    func newerContextSettlesExpiry() async throws {
        let manager = manager(reply: cart(validUntil: 1))
        await manager.switchTo("asha")
        server.hold()
        defer { server.stopHolding() }
        let live = manager.liveEligibility
        try #require(live.awaits("cart"))
        var released = false
        live.eligibilitySettled(["cart"]) { _ in released = true }
        try await waitFor { server.heldCount == 1 }
        live.contextApplied(eligibility(["status": "eligible"]), marks: true)
        #expect(released)
        #expect(manager.eligibleCampaigns == ["cart"])
        server.respond(with: cart("notEligible"))
        server.stopHolding()
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(manager.eligibleCampaigns == ["cart"])
        #expect(server.sent.count == 2)
    }

    @Test("a check waits for any /userContext request that is out")
    func waitsForContext() async throws {
        let manager = manager(reply: cart(validUntil: 1))
        await manager.switchTo("asha")
        server.hold()
        defer { server.stopHolding() }
        let write = Task { await manager.refresh(force: true) }
        try await waitFor { server.heldCount == 1 }
        #expect(manager.liveEligibility.awaits("cart"))
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(server.sent.count == 2)
        server.respond(with: cart("unknown"))
        server.releaseNext()
        await write.value
        try await waitFor { server.heldCount == 1 }
        #expect(server.sent.last?["recentEvents"] != nil)
        server.respond(with: cart())
        server.stopHolding()
        try await waitFor { manager.eligibleCampaigns == ["cart"] }
    }

    @Test("expiry uses the evaluation server clock without changing event time")
    func expiryUsesServerClock() {
        var now: Int64 = 1000
        let live = LiveEligibility(nowMs: { now })
        live.contextApplied(eligibility(["status": "eligible", "validUntil": 62_000], serverTime: 61_000), marks: true)
        #expect(live.eligibleCampaigns([]) == ["cart"])
        now += 1000
        #expect(live.eligibleCampaigns([]).isEmpty)
    }

    @Test("the server offset is added once when the campaigns load after a reply")
    func offsetAppliedOnce() {
        let live = LiveEligibility(nowMs: { 1000 })
        live.contextApplied(eligibility(["status": "eligible", "validUntil": 62_000], serverTime: 61_000), marks: true)
        live.serverNowMs = { 61_000 }
        #expect(live.eligibleCampaigns([]) == ["cart"])
    }

    // dmc-case: dmc.user_context.attributes_merge_fast
    @Test("events sent for a check carry server time when the device clock is an hour slow")
    func eventsCarryServerTime() async throws {
        let manager = manager(reply: [
            "expiresInSeconds": 900,
            "campaignEligibility": [
                "version": 1, "targetingVersion": "t1",
                "campaigns": ["cart": [
                    "status": "notEligible", "reevaluateOn": [["source": "app", "name": "order_placed"]],
                ] as [String: Any]],
            ] as [String: Any],
        ])
        let offsetMs: Int64 = 65 * 60_000
        manager.liveEligibility.serverNowMs = { Int64(Date().timeIntervalSince1970 * 1000) + offsetMs }
        await manager.switchTo("asha")
        let occurredAt = Date()
        manager.recordEvent(
            ["user_id": "asha", "event_id": "1", "event_name": "order_placed"], occurredAt: occurredAt, isAppEvent: true)
        for _ in 0..<300 where server.sent.last?["recentEvents"] == nil { try await Task.sleep(nanoseconds: 10_000_000) }

        let events = try #require(server.sent.last?["recentEvents"] as? [[String: Any]])
        let sent = try #require(events.first?["occurredAt"] as? Int64)
        let expected = Int64(occurredAt.timeIntervalSince1970 * 1000) + offsetMs
        #expect(abs(sent - expected) < 1_000)
    }

    @Test("a check waits for a write that itself waited for another")
    func waitsForQueuedWrite() async throws {
        let manager = manager(reply: cart())
        await manager.switchTo("asha")
        server.hold()
        defer { server.stopHolding() }
        let first = Task { await manager.setUserAttributes(["plan": "gold"]) }
        try await waitFor { server.heldCount == 1 }
        order(manager)
        try await Task.sleep(nanoseconds: 150_000_000)
        let next = Task { await manager.setUserAttributes(["plan": "free"]) }
        try await waitFor { manager.attributesSnapshot["plan"] as? String == "free" }
        server.releaseNext()
        await first.value
        try await waitFor { server.heldCount == 1 }
        #expect(server.sent.last?["recentEvents"] == nil)
        #expect(same(server.sentChanges, ["plan": "free"]))
        server.stopHolding()
        await next.value
        try await waitFor { server.sent.last?["recentEvents"] != nil }
    }

    @Test("an answer older than the one in use is dropped")
    func dropOlderAnswer() async throws {
        let manager = manager(reply: cart())
        await manager.switchTo("asha")
        server.hold()
        defer { server.stopHolding() }
        order(manager)
        try await waitFor { server.heldCount == 1 }
        manager.liveEligibility.contextApplied(eligibility(["status": "notEligible"]), marks: true)
        server.stopHolding()
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(manager.eligibleCampaigns.isEmpty)
    }

    @Test("a reply without the map ends every evaluation")
    func noMapEndsChecks() async throws {
        let manager = manager(reply: cart())
        await manager.switchTo("asha")
        order(manager)
        server.respond(with: ["campaigns": ["cart"]])
        await manager.refresh(force: true)
        #expect(!manager.liveEligibility.awaits("cart"))
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(server.sent.count == 2)
        #expect(manager.eligibleCampaigns == ["cart"])
    }

    @Test("only the newest 100 recent events are sent")
    func newestHundred() {
        let live = LiveEligibility(nowMs: { 1000 })
        defer { live.reset() }
        live.contextApplied(eligibility(["reevaluateOn": [["source": "app", "name": "cart"]]]), marks: true)
        for id in 0...100 {
            live.record(["event_id": id, "event_name": "cart"], occurredAt: Date(timeIntervalSince1970: 1), isAppEvent: true)
        }
        live.record(["event_name": "cart"], occurredAt: Date(timeIntervalSince1970: .greatestFiniteMagnitude), isAppEvent: true)
        #expect(live.recentEventsForRequest()?.compactMap { $0["id"] as? Int } == Array(1...100))
        live.limits = EligibilityLimits(waitMs: 5000, groupingDelayMs: 100, maxRecentEvents: 2, maxEventAgeMs: 60_000)
        live.record(["event_id": 101, "event_name": "cart"], occurredAt: Date(timeIntervalSince1970: 1), isAppEvent: true)
        #expect(live.recentEventsForRequest()?.compactMap { $0["id"] as? Int } == [100, 101])
    }

    @Test("no event is kept when no campaign has an audience")
    func noAudience() {
        let live = LiveEligibility(nowMs: { 1000 })
        live.contextApplied(nil, marks: true)
        live.reset()
        live.record(["event_name": "cart"], occurredAt: Date(timeIntervalSince1970: 1), isAppEvent: true)
        #expect(live.recentEventsForRequest() == nil)
        live.contextApplied(eligibility(["reevaluateOn": [["source": "app", "name": "cart"]]]), marks: true)
        #expect(live.recentEventsForRequest()?.isEmpty == true)
    }

    @Test("events past the age limit and events nothing asked for stay out")
    func eventAge() {
        let live = LiveEligibility(nowMs: { 100_000 })
        defer { live.reset() }
        live.limits = EligibilityLimits(waitMs: 10, groupingDelayMs: 2, maxRecentEvents: 2, maxEventAgeMs: 1000)
        live.contextApplied(eligibility(["reevaluateOn": [["source": "app", "name": "cart"]]]), marks: true)
        for second in [98, 99, 100, 161] {
            live.record(["event_name": "cart", "event_id": second], occurredAt: Date(timeIntervalSince1970: Double(second)), isAppEvent: true)
        }
        live.record(["event_name": "other"], occurredAt: Date(timeIntervalSince1970: 100), isAppEvent: true)
        #expect(live.recentEventsForRequest()?.compactMap { $0["id"] as? Int } == [100])
        live.record(["event_name": "cart"], occurredAt: Date(timeIntervalSince1970: 98), isAppEvent: true)
        #expect(live.recentEventsForRequest()?.count == 1)
    }

    @Test("a quick second switch leaves no event of the user in between")
    func switchDropsEvents() async {
        let manager = manager(reply: cart())
        manager.dropPreviousUser("asha")
        order(manager)
        await manager.switchTo("meera")
        #expect(!manager.liveEligibility.awaits("cart"))
        #expect(manager.liveEligibility.recentEventsForRequest()?.isEmpty == true)
    }

    @Test("a version refresh stops checking campaigns it no longer lists")
    func outdatedTargeting() async throws {
        let manager = manager(reply: cart(validUntil: 1))
        await manager.switchTo("asha")
        for flag: Any in [1, true] {
            server.respond(with: ["targetingOutdated": flag])
            var released = false
            try #require(manager.liveEligibility.awaits("cart"))
            manager.liveEligibility.eligibilitySettled(["cart"]) { _ in released = true }
            try await waitFor { released }
            #expect((manager.liveEligibility.eligibility == nil) == ruleIsBool(flag))
        }
        #expect(server.sent.count == 4)
        #expect(!manager.liveEligibility.awaits("cart"))
    }

    @Test("an outdated answer from before a switch there and back starts no refresh")
    func outdatedAfterSwitch() async throws {
        let manager = manager(reply: cart())
        await manager.switchTo("asha")
        server.hold()
        defer { server.stopHolding() }
        order(manager)
        try await waitFor { server.heldCount == 1 }
        manager.dropPreviousUser("ravi")
        manager.onUserIdChanged("ravi")
        manager.dropPreviousUser("asha")
        manager.onUserIdChanged("asha")
        server.respond(with: ["targetingOutdated": true])
        server.stopHolding()
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(server.sent.count == 2)
    }

    @Test("timeout and logout release a trigger even when its check never answers")
    func releaseTriggers() async throws {
        final class Token {}
        let manager = manager(restoredUserId: "asha")
        let live = manager.liveEligibility
        for logout in [false, true] {
            live.limits = SdkConfig.resolve(fetched: ["segmentation": ["eligibilityWaitMs": logout ? 500 : 10]]).eligibilityLimits
            live.reset(saved: eligibility([:]))
            try #require(live.awaits("cart"))
            weak var retained: Token?
            do {
                let token = Token()
                retained = token
                live.eligibilitySettled(["cart"]) { _ in
                    _ = withExtendedLifetime(token) { Issue.record("unexpected answer") }
                }
            }
            #expect(retained != nil)
            if logout { manager.dropPreviousUser(nil) }
            else { try await Task.sleep(nanoseconds: 50_000_000) }
            #expect(retained == nil)
        }
    }

    // MARK: Attribute changes

    @Test("changes a server did not store go again with the next refresh")
    func unconfirmedChanges() async {
        let manager = manager(reply: ["attributesSaved": 1, "verified": 1, "attributes": ["plan": "silver"]])
        manager.changeAttributes(typedAttributes(["plan": "gold", "tooBig": UInt64.max]))
        await manager.switchTo("asha")
        server.respondRaw(#"{"isSuccess":false,"response":{"attributesSaved":true,"verified":true}}"#)
        await manager.refresh()
        await manager.refresh()
        #expect(same(server.sentChanges, ["plan": "gold"]))
        #expect(manager.resolvedValues["plan"] as? String == "gold")
        #expect(server.sent.count == 3)
    }

    @Test("a change made while the last one is on its way waits for it")
    func changeDuringWrite() async throws {
        let manager = manager(restoredUserId: "asha")
        server.hold()
        defer { server.stopHolding() }
        let first = Task { await manager.setUserAttributes(["plan": "gold"]) }
        try await waitFor { server.heldCount == 1 }
        let second = Task { await manager.setUserAttributes(["plan": "free"]) }
        try await waitFor { manager.attributesSnapshot["plan"] as? String == "free" }
        #expect(server.sent.count == 1)
        server.stopHolding()
        await first.value
        await second.value
        #expect(same(server.sentChanges, ["plan": "free"]))
    }

    @Test("a failed write goes along with the one that waited for it")
    func failedWriteGoesAgain() async throws {
        let manager = manager(restoredUserId: "asha")
        server.hold()
        defer { server.stopHolding() }
        server.fail()
        let first = Task { await manager.setUserAttributes(["plan": "gold"]) }
        try await waitFor { server.heldCount == 1 }
        manager.changeAttributes(["tier": nil])
        let second = Task { await manager.refresh() }
        server.stopHolding()
        await first.value
        await second.value
        #expect(same(server.sentChanges, ["plan": "gold", "tier": NSNull()]))
    }

    @Test("a burst of changes offline sends at most two requests, and the changes stay for the next refresh")
    func offlineBurst() async {
        let manager = manager()
        await manager.switchTo("u1")
        let before = server.sent.count
        var holds = 0
        manager.onFetchStarted = {
            holds += 1
            return { holds -= 1 }
        }
        server.fail()
        let burst = (1...5).map { number in
            Task {
                manager.holdForRefresh()
                await manager.setUserAttributes(["a\(number)": number])
                manager.releaseUnusedHold()
            }
        }
        for call in burst { await call.value }
        #expect(server.sent.count - before == 2)
        #expect(holds == 0, "a call that sends nothing still ends the wait it opened")

        server.respond(with: [:])
        await manager.refresh()
        #expect(same(server.sentChanges, ["a1": 1, "a2": 2, "a3": 3, "a4": 4, "a5": 5]))
    }

    @Test("a new hash set before the campaigns load is sent despite a valid cache")
    func hashChangedBeforeLoad() async {
        let manager = manager()
        await manager.switchTo("asha", userHash: "old")
        manager.onUserIdChanged("asha", userHash: "new")
        #expect(manager.contextState == "stale")
        server.fail()
        await manager.refresh()
        manager.configure(restoredUserId: "asha", restoredUserHash: "new")
        server.respond(with: [:])
        await manager.refresh()
        #expect(server.sent.count == 3)
        #expect(server.sent.last?["userHash"] as? String == "new")
    }

    @Test("a login does not wait for the previous user's request, whose reply is ignored")
    func loginIgnoresPreviousRequest() async throws {
        let manager = manager(restoredUserId: "asha")
        server.hold()
        defer { server.stopHolding() }
        let first = Task { await manager.setUserAttributes(["plan": "gold"]) }
        try await waitFor { server.heldCount == 1 }
        let second = Task { await manager.switchTo("ravi") }
        try await waitFor { server.heldCount == 2 }
        #expect(server.sentChanges.isEmpty)
        server.respond(with: ["attributes": ["plan": "gold"]])
        server.releaseNext()
        await first.value
        #expect(manager.resolvedValues.isEmpty)
        server.respond(with: [:])
        server.stopHolding()
        await second.value
    }

    @Test("a quick switch there and back leaves nothing of the user in between")
    func switchBack() async {
        let manager = manager(restoredUserId: "asha")
        manager.dropPreviousUser("ravi")
        manager.changeAttributes(["city": "Goa"])
        await manager.switchTo("asha")
        #expect(server.sentChanges.isEmpty)
    }

    @Test("values set while signed out go to the next user, also after a restart")
    func signedOutValues() async {
        let manager = manager()
        await manager.setUserAttributes(["lang": "hi", "plan": "silver"])
        manager.configure(restoredUserId: nil)
        manager.dropPreviousUser("ravi")
        manager.changeAttributes(["plan": "gold"])
        await manager.switchTo("ravi")
        #expect(same(server.sentChanges, ["lang": "hi", "plan": "gold"]))
    }

    @Test("a refused name leaves the saved map and is not sent again")
    func refusedName() async {
        let manager = manager(reply: ["droppedAttributes": ["plan"]], restoredUserId: "asha")
        await manager.setUserAttributes(["plan": "gold"])
        #expect(manager.resolvedValues.isEmpty)
        await manager.refresh(force: true)
        #expect(server.sentChanges.isEmpty)
    }

    @Test("a reply that is not all the server holds keeps the saved values")
    func partialReply() async {
        let manager = manager(reply: ["verified": 1, "attributes": ["tier": "vip"]], restoredUserId: "asha")
        await manager.setUserAttributes(["city": "Goa"])
        manager.configure(restoredUserId: "asha")
        #expect(same(manager.resolvedValues, ["tier": "vip", "city": "Goa"]))
    }

    @Test("a reply with all the server holds replaces the saved values, also after a restart")
    func completeReply() async {
        let manager = manager(reply: ["verified": true, "attributes": ["plan": "silver"]], restoredUserId: "asha")
        await manager.setUserAttributes(["plan": "gold"])
        manager.configure(restoredUserId: "asha")
        #expect(same(manager.resolvedValues, ["plan": "silver"]))
    }

    @Test("a value the server's recent answer already has is not sent again")
    func unchangedValue() async {
        let manager = manager(reply: ["attributes": ["orders": 30, "tags": ["a"]] as [String: Any]])
        await manager.switchTo("asha")
        await manager.setUserAttributes(["orders": 30.0, "tags": ["a"]])
        #expect(server.sent.count == 1)
        await manager.setUserAttributes(["orders": 31, "tags": ["a"]])
        #expect(same(server.sentChanges, ["orders": 31]))
    }

    @Test("setting the server's value again is sent while a different one is unconfirmed")
    func revertPendingChange() async {
        let manager = manager(reply: ["attributes": ["plan": "gold"]])
        await manager.switchTo("asha")
        manager.changeAttributes(["plan": "free"])
        await manager.setUserAttributes(["plan": "gold"])
        #expect(same(server.sentChanges, ["plan": "gold"]))
    }

    @Test("a removal goes out though the saved answer has no such attribute")
    func removalWithoutValue() async {
        let manager = manager()
        await manager.switchTo("asha")
        manager.changeAttributes(["tier": nil])
        await manager.refresh()
        #expect(server.sentChanges["tier"] is NSNull)
    }

    @Test("a malformed saved change does not discard the other unsent changes")
    func malformedSavedChangeKeepsTheRest() async {
        storage.set("asha", forKey: "context_owner")
        storage.set(json: ["plan": "gold", "city": NSNull(), "nested": ["a": 1]] as [String: Any], forKey: "attribute_changes")

        await manager(restoredUserId: "asha").refresh()

        #expect(same(server.sentChanges, ["plan": "gold", "city": NSNull()]))
    }

    @Test("an update from an older SDK sends what the server may have missed, once")
    func updateFromOlderSDK() async {
        storage.set("asha", forKey: "context_owner")
        for plan in ["silver", "gold"] {
            storage.remove(forKey: "attribute_changes")
            storage.set(json: ["plan": "gold", "age": 30], forKey: "attributes")
            storage.set("age=30|plan=\"\(plan)\"", forKey: "attributes_sent_hash")
            let manager = manager(restoredUserId: "asha")
            await manager.refresh(force: true)
            #expect(same(server.sentChanges, plan == "silver" ? ["age": 30, "plan": "gold"] : [:]))
            #expect(storage.string(forKey: "attributes_sent_hash") == nil)
            let count = server.sent.count
            manager.configure(restoredUserId: "asha")
            await manager.refresh()
            #expect(server.sent.count == count)
        }
    }

    @Test("the hold of a skipped call stays open until the request that carried its change ends")
    func skippedCallKeepsItsHold() async throws {
        let manager = manager()
        await manager.switchTo("u1")
        var opened = 0
        var open: Set<Int> = []
        manager.onFetchStarted = {
            opened += 1
            let id = opened
            open.insert(id)
            return { open.remove(id) }
        }
        func settle(_ isDone: () -> Bool) async throws {
            try await waitFor(isDone)
            // Whatever that made ready runs too.
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        server.hold()
        defer { server.stopHolding() }
        var calls: [Task<Void, Never>] = []
        for number in 1...3 {
            manager.holdForRefresh()
            calls.append(Task {
                await manager.setUserAttributes(["a\(number)": number])
                manager.releaseUnusedHold()
            })
            try await settle { server.heldCount == 1 }
        }
        #expect(open == [1, 2, 3])

        let before = server.sent.count
        server.releaseNext()
        try await settle { server.sent.count == before + 1 && server.heldCount == 1 }
        #expect(open == [2, 3], "the second request carries both changes and is still out")

        server.stopHolding()
        for call in calls { await call.value }
        #expect(open.isEmpty)
        #expect(server.sent.count == before + 1)
    }

    @Test("a forced refresh is sent however many requests it waited for")
    func forcedRefreshIsNeverSkipped() async {
        let manager = manager()
        await manager.switchTo("u1")
        let before = server.sent.count
        let burst = (1...4).map { _ in Task { await manager.refresh(force: true) } }
        for call in burst { await call.value }
        #expect(server.sent.count - before == 4)
    }

    @Test("a boolean is not the number the server has")
    func booleanIsNotANumber() async {
        let manager = manager(reply: ["attributes": ["vip": 1, "orders": 30], "verified": true])
        await manager.switchTo("u1")

        manager.changeAttributes(["vip": true, "orders": 30.0])
        await manager.refresh()

        #expect(Array(server.sentChanges.keys) == ["vip"])
    }

    // dmc-case: dmc.user_context.attributes_merge_fast
    // MARK: User context

    @Test("app-supplied attributes win over imported ones")
    func appAttributesWin() async {
        let manager = manager(reply: [
            "campaigns": [String](),
            "attributes": ["city": "Gurugram", "country": "India"],
            "expiresInSeconds": 900,
        ])
        await manager.switchTo("u1")
        await manager.setUserAttributes(["city": "Delhi"])

        #expect(manager.resolvedAttributes["city"] == "Delhi")
        #expect(manager.resolvedAttributes["country"] == "India")
    }

    // dmc-case: dmc.user_context.clearing_user_drops_context
    @Test("clearing the user drops the context and the attributes")
    func clearingDropsContext() async {
        let manager = manager(reply: [
            "campaigns": ["c1"], "attributes": ["city": "Gurugram"], "expiresInSeconds": 900,
        ])
        await manager.switchTo("u1")
        await manager.setUserAttributes(["plan": "pro"])
        #expect(manager.eligibleCampaigns == ["c1"])

        await manager.switchTo(nil)

        // The anonymous id survives logout, so anything left here would be
        // inherited by whoever logs in next.
        #expect(manager.attributesSnapshot.isEmpty)
        #expect(manager.resolvedAttributes.isEmpty)
        #expect(manager.eligibleCampaigns.isEmpty)
    }

    @Test("a cached context survives a failed refresh")
    func cachedContextSurvivesFailure() async {
        let manager = manager(reply: [
            "campaigns": ["c1"], "attributes": ["city": "Gurugram"], "expiresInSeconds": 900,
        ])
        await manager.switchTo("u1")

        server.fail()
        await manager.refresh(force: true)

        #expect(manager.eligibleCampaigns == ["c1"])
        #expect(manager.resolvedAttributes["city"] == "Gurugram")
    }

    @Test("a 200 whose body is not JSON logs user_context_failed, keeps the cache and releases the hold")
    func nonJSONBodyIsAFailedFetch() async {
        let sink = RecordSink()
        DigiaLogger.registerSink(sink)
        defer { DigiaLogger.unregisterSink(sink) }
        let manager = manager(reply: ["campaigns": ["c1"], "attributes": [String: Any](), "expiresInSeconds": 900])
        await manager.switchTo("u1")
        var ended = 0
        manager.onFetchStarted = { { ended += 1 } }

        server.respondRaw("this is not json")
        await manager.refresh(force: true)

        let failed = sink.records.filter { $0.reason?.wire == "user_context_failed" }
        #expect(failed.count == 1)
        #expect(failed.first?.extras["cause"] == "unknown")
        #expect(manager.eligibleCampaigns == ["c1"])
        #expect(ended == 1)
    }

    @Test("makes no request at all until a user is identified")
    func noRequestWithoutUser() async {
        let manager = manager()

        await manager.setUserAttributes(["plan": "pro"])

        #expect(server.sent.isEmpty)
    }

    @Test("an expired cache is refreshed even when nothing else changed")
    func expiredCacheRefreshes() async {
        var now: Int64 = 1_000_000
        server.respond(with: ["campaigns": ["c1"], "attributes": [String: Any](), "expiresInSeconds": 900])
        let manager = UserContextManager(storage: storage, networkClient: server, nowMs: { now })
        manager.configure(restoredUserId: nil)
        await manager.switchTo("u1")
        #expect(manager.contextState == "fresh")
        let first = server.sent.count

        await manager.refresh()
        #expect(server.sent.count == first)

        now += 901_000
        #expect(manager.contextState == "stale")
        await manager.refresh()
        #expect(server.sent.count == first + 1)
    }

    // dmc-case: dmc.user_context.clearing_user_drops_context
    @Test("a change of user is not answered with the previous user's context")
    func previousUserDroppedAtOnce() async {
        let manager = manager(reply: ["campaigns": ["c1"], "attributes": ["plan": "pro"], "expiresInSeconds": 900])
        await manager.switchTo("u1")
        #expect(manager.eligibleCampaigns == ["c1"])

        manager.dropPreviousUser("u2")

        #expect(manager.eligibleCampaigns.isEmpty)
        #expect(manager.resolvedValues.isEmpty)
    }

    @Suite("typed attributes")
    @MainActor
    struct Typed {
        private let server = ContextServer()
        private let storage = UserDefaultsLocalStorage(defaults: UserDefaults(suiteName: "digia.test.\(UUID().uuidString)")!)

        // dmc-case: dmc.user_context.typed_attributes_kept_for_rules
        @Test("keep their type on the wire, in storage and for rules")
        func keepType() async {
            server.respond(with: ["campaigns": [String](), "attributes": ["score": 7, "vip": true], "expiresInSeconds": 900])
            let manager = UserContextManager(storage: storage, networkClient: server)
            manager.configure(restoredUserId: nil)
            await manager.switchTo("u1")

            await manager.setUserAttributes([
                "plan": "gold", "cart_total": 520.5, "orders": 3, "beta": false, "tags": ["a", "b"] as [Any],
            ])

            let typed: [String: Any] = [
                "plan": "gold", "cart_total": 520.5, "orders": 3, "beta": false, "tags": ["a", "b"],
            ]
            #expect(same(server.sentChanges, typed))
            #expect(same(manager.resolvedValues, typed.merging(["score": 7, "vip": true]) { a, _ in a }))
            #expect(manager.resolvedAttributes["orders"] == "3")

            manager.configure(restoredUserId: "u1")
            #expect(same(manager.attributesSnapshot, typed))
        }
    }

    @Suite("userHash")
    @MainActor
    struct Hash {
        private let server = ContextServer()
        private let storage = UserDefaultsLocalStorage(defaults: UserDefaults(suiteName: "digia.test.\(UUID().uuidString)")!)

        private func make(verified: Bool? = nil) -> UserContextManager {
            var reply: [String: Any] = ["campaigns": [String](), "attributes": [String: Any](), "expiresInSeconds": 900]
            if let verified { reply["verified"] = verified }
            server.respond(with: reply)
            let manager = UserContextManager(storage: storage, networkClient: server)
            manager.configure(restoredUserId: nil)
            return manager
        }

        @Test("is sent with the user and restored by configure")
        func sentAndRestored() async {
            let manager = make()
            await manager.switchTo("u1", userHash: "abc")
            #expect(server.sent.last?["userHash"] as? String == "abc")

            manager.configure(restoredUserId: "u1", restoredUserHash: "abc")
            await manager.refresh(force: true)
            #expect(server.sent.last?["userHash"] as? String == "abc")
        }

        @Test("is not sent after a switch to a user without one")
        func notSentAfterSwitch() async {
            let manager = make()
            await manager.switchTo("u1", userHash: "abc")
            await manager.switchTo("u2")

            #expect(server.sent.last?["userId"] as? String == "u2")
            #expect(server.sent.last?["userHash"] == nil)
        }

        @Test("verified false reports one health event and one line per session")
        func unverifiedReportedOnce() async {
            let sink = RecordSink()
            DigiaLogger.registerSink(sink)
            defer { DigiaLogger.unregisterSink(sink) }
            let manager = make(verified: false)

            await manager.switchTo("u1", userHash: "bad")
            await manager.refresh(force: true)

            let unverified = sink.records.filter { $0.reason?.wire == "user_hash_unverified" }
            #expect(unverified.count == 1)
            let leaked = sink.records.filter { $0.message.contains("verified=") }
            #expect(leaked.isEmpty)
        }

        @Test("no hash reports user_hash_unverified once per user")
        func missingHashReportedOncePerUser() async {
            let sink = RecordSink()
            DigiaLogger.registerSink(sink)
            defer { DigiaLogger.unregisterSink(sink) }
            let manager = make()
            let unverified = { sink.records.filter { $0.reason?.wire == "user_hash_unverified" } }

            await manager.switchTo("asha")
            #expect(unverified().count == 1)
            #expect(unverified().first?.extras["cause"] == "missing_hash")

            await manager.switchTo("asha")
            await manager.refresh(force: true)
            #expect(unverified().count == 1)

            await manager.switchTo("ravi")
            #expect(unverified().count == 2)

            await manager.switchTo(nil)
            #expect(unverified().count == 2)
        }

        /// Runs `body` with a fresh `HealthSink` on the logger and returns the
        /// `cause` of every health event it sent.
        private func healthCauses(_ body: () async -> Void) async -> [String?] {
            final class Collector: @unchecked Sendable {
                private let lock = NSLock()
                private var stored: [HealthEventPayload] = []
                var payloads: [HealthEventPayload] { lock.withLock { stored } }
                func add(_ payload: HealthEventPayload) { lock.withLock { stored.append(payload) } }
            }
            let collector = Collector()
            let health = HealthSink()
            health.activate(collector.add)
            defer { health.deactivate() }
            await body()
            // The sink is process-wide and suites run in parallel, so another suite's health
            // events (a video's decoder busy, a media failure) can land here too: count only
            // this manager's reason.
            return collector.payloads
                .filter { $0.reason == "user_hash_unverified" }
                .map { $0.detail?["cause"] }
        }

        @Test("two users without a hash each reach the health sink")
        func twoUsersWithoutHashEachReported() async {
            let manager = make()
            let causes = await healthCauses {
                await manager.switchTo("asha")
                await manager.switchTo("ravi")
            }
            #expect(causes == ["missing_hash", "missing_hash"])
        }

        @Test("server_unverified after missing_hash for one user reaches the health sink")
        func serverUnverifiedAfterMissingHashReported() async {
            let manager = make(verified: false)
            let causes = await healthCauses {
                await manager.switchTo("asha")
                await manager.switchTo("asha", userHash: "bad")
                await manager.refresh(force: true)
            }
            #expect(causes == ["missing_hash", "server_unverified"])
        }

        @Test("a hash the server accepts reports nothing")
        func acceptedHashReportsNothing() async {
            let sink = RecordSink()
            DigiaLogger.registerSink(sink)
            defer { DigiaLogger.unregisterSink(sink) }
            let manager = make()

            await manager.switchTo("asha", userHash: "h")

            let unverified = sink.records.filter { $0.reason?.wire == "user_hash_unverified" }
            #expect(unverified.isEmpty)
        }
    }
}
