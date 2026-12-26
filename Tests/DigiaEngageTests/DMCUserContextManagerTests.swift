import Foundation
import Testing
@testable import DigiaEngage

/// Answers the userContext call and keeps each body it was sent.
private final class ContextServer: NetworkClient, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [[String: Any]] = []
    private var reply: () throws -> [String: Any] = { [:] }
    private var raw: Data?
    private var hold: (@Sendable () async -> Void)?

    private var evalBodies: [[String: Any]] = []
    private var evalReply: (status: Int, body: [String: Any]) = (200, [:])

    var sent: [[String: Any]] { lock.withLock { bodies } }
    var evals: [[String: Any]] { lock.withLock { evalBodies } }

    /// Answers the next `/eval` calls.
    func respondToEval(_ eligibility: [String: Any], status: Int = 200) {
        lock.withLock { evalReply = (status, ["campaignEligibility": eligibility]) }
    }

    func respond(with body: [String: Any]) {
        lock.withLock { reply = { body } }
    }

    /// Answers the next calls with this body as is, not wrapped in the envelope.
    func respondRaw(_ text: String) {
        lock.withLock { raw = Data(text.utf8) }
    }

    /// Runs `wait` before the next reply leaves.
    func holdNextReply(_ wait: @escaping @Sendable () async -> Void) {
        lock.withLock { hold = wait }
    }

    /// Whether replies repeat `attributeChangesId`: true once the changes are stored, false is null for
    /// "not stored", and nil leaves the field out, as a backend that does not know it does.
    var confirms: Bool? {
        get { lock.withLock { confirming } }
        set { lock.withLock { confirming = newValue } }
    }
    private var confirming: Bool?

    func fail() {
        lock.withLock { reply = { throw URLError(.notConnectedToInternet) } }
    }

    func execute(request: NetworkRequest) async throws -> NetworkResponse {
        let json = request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        if request.url.lastPathComponent == "eval" {
            let (status, body) = lock.withLock { evalBodies.append(json); return evalReply }
            let data = try JSONSerialization.data(withJSONObject: ["data": ["response": body]])
            if let wait = lock.withLock({ defer { hold = nil }; return hold }) { await wait() }
            return NetworkResponse(statusCode: status, headers: [:], body: data, isSuccessful: status == 200)
        }
        lock.withLock { bodies.append(json) }
        if let raw = lock.withLock({ raw }) {
            return NetworkResponse(statusCode: 200, headers: [:], body: raw, isSuccessful: true)
        }
        var body = try lock.withLock { reply }()
        if let confirms { body["attributeChangesId"] = confirms ? json["attributeChangesId"] : NSNull() }
        if let wait = lock.withLock({ defer { hold = nil }; return hold }) { await wait() }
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
        _ = manager.mergeAttributes(["plan": "gold"]) // setUserAttributes: u3's
        await manager.onUserIdChanged("u2") // the older change lands late
        await manager.onUserIdChanged("u3")

        #expect(!server.sent.contains { $0["userId"] as? String == "u2" })
        #expect(server.sent.last?["userId"] as? String == "u3")
        #expect(same(server.sent.last?["attributes"], ["plan": "gold"]))
        #expect(manager.attributes.map["plan"] as? String == "gold")
    }

    @Test("a user change that lands after the one that overtook it is not applied")
    func lateOvertakenChangeIsNotApplied() async {
        let manager = manager(restoredUserId: "u1")
        manager.dropPreviousUser("u2")
        manager.dropPreviousUser("u3")
        await manager.onUserIdChanged("u3")
        let before = server.sent.count

        await manager.onUserIdChanged("u2")

        #expect(server.sent.count == before)
    }

    @Test("a logout of the same user overtaken by their login still clears the disk")
    func overtakenLogoutClearsDisk() async {
        let manager = manager(restoredUserId: "u1")
        _ = manager.mergeAttributes(["a_attr": 1])

        manager.dropPreviousUser(nil) // clearUserId()
        manager.dropPreviousUser("u1") // setUserId("u1"), same tick
        await manager.onUserIdChanged(nil)
        await manager.onUserIdChanged("u1")

        manager.configure(restoredUserId: "u1") // relaunch
        #expect(manager.attributes.map["a_attr"] == nil)
    }

    // dmc-case: dmc.user_context.attributes_merge_fast
    @Test("attributes merge across calls rather than replacing")
    func attributesMerge() async {
        let manager = manager()
        await manager.onUserIdChanged("u1")

        await manager.setUserAttributes(["plan": "pro"])
        await manager.setUserAttributes(["cart": "3"])

        // A screen sending 'cart' must not clear the 'plan' another screen set.
        #expect(same(manager.attributes.map, ["plan": "pro", "cart": "3"]))
        #expect(same(server.sent.last?["attributes"], ["plan": "pro", "cart": "3"]))
    }

    @Test("an attribute set before configure is added to the stored ones")
    func mergeBeforeConfigureKeepsStored() async {
        _ = manager(restoredUserId: "u1").mergeAttributes(["city": "Pune"])

        let relaunched = UserContextManager(storage: storage, networkClient: server)
        _ = relaunched.mergeAttributes(["plan": "gold"])
        relaunched.configure(restoredUserId: "u1")

        #expect(same(relaunched.attributes.map, ["city": "Pune", "plan": "gold"]))
    }

    // MARK: Attribute changes

    /// The changes in a request, as `name op`, sorted. Nil without the field.
    private func changes(_ request: [String: Any]?) -> [String]? {
        (request?["attributeChanges"] as? [[String: Any]])?.map { "\($0["name"]!) \($0["op"]!)" }.sorted()
    }

    /// The server in production replaces its whole map with `attributes`, so that field must hold what
    /// 4.8.0 sent: the whole saved map when it changed, else nothing.
    @Test("attributes is sent as 4.8.0 sent it, whether or not the server confirms changes", arguments: [true, false, nil])
    func attributesAsReleased(confirms: Bool?) async {
        server.confirms = confirms
        var now: Int64 = 1_000_000
        func launch() -> UserContextManager {
            let manager = UserContextManager(storage: storage, networkClient: server, nowMs: { now })
            manager.configure(restoredUserId: "u1")
            return manager
        }
        var manager = launch()
        await manager.setUserAttributes(["plan": "gold", "city": "Pune"])
        #expect(same(server.sent.last?["attributes"], ["plan": "gold", "city": "Pune"]))
        await manager.setUserAttributes(["city": "Delhi"])
        #expect(same(server.sent.last?["attributes"], ["plan": "gold", "city": "Delhi"]))
        #expect(server.sent.count == 2)

        manager = launch()
        await manager.refresh()
        await manager.setUserAttributes(["plan": "gold"])
        #expect(server.sent.count == 2, "nothing new")

        now += 3_600_000
        await manager.refresh()
        #expect(server.sent.count == 3)
        #expect(server.sent.last?["attributes"] == nil, "expired, map unchanged")

        manager.dropPreviousUser(nil)
        await manager.onUserIdChanged(nil)
        manager.dropPreviousUser("u1")
        await manager.onUserIdChanged("u1")
        #expect(server.sent.last?["attributes"] == nil, "nothing set since the login")
        await manager.setUserAttributes(["plan": "silver"])
        #expect(same(server.sent.last?["attributes"], ["plan": "silver"]))
        #expect(server.sent.allSatisfy { changes($0) != nil })
    }

    @Test("a value changed and changed back before the first reply is sent again", arguments: [nil, true])
    func changedBackBeforeReply(confirms: Bool?) async {
        server.confirms = confirms
        let manager = manager()
        await manager.onUserIdChanged("u1")
        await manager.setUserAttributes(["plan": "gold"])
        let (sent, markSent) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        server.holdNextReply {
            markSent.finish()
            for await _ in released {}
        }
        let silver = Task { await manager.setUserAttributes(["plan": "silver"]) }
        for await _ in sent {}
        let (silverDone, markSilverDone) = AsyncStream.makeStream(of: Void.self)
        server.holdNextReply { for await _ in silverDone {} }
        let gold = Task { await manager.setUserAttributes(["plan": "gold"]) }
        for _ in 0..<200 where server.sent.count < 4 { try? await Task.sleep(nanoseconds: 1_000_000) }
        #expect(server.sent.last?["attributes"] == nil, "the phone knows gold as sent")
        release.finish()
        await silver.value
        markSilverDone.finish()
        await gold.value

        await manager.refresh()
        #expect(same(server.sent.last?["attributes"], ["plan": "gold"]))
    }

    @Test("a user without attributes makes no request while the context is valid")
    func noAttributesNoRepeat() async {
        let manager = manager()
        await manager.onUserIdChanged("u1")
        await manager.refresh()
        #expect(server.sent.count == 1)
    }

    @Test("a set equal to the imported value is sent once, not on every screen")
    func importedEqualIsSentOnce() async {
        server.confirms = true
        let manager = manager(reply: ["attributes": ["city": "Pune"], "attributeInfo": ["city": ["source": "imported"]]])
        await manager.onUserIdChanged("u1", userHash: "h")
        await manager.setUserAttributes(["city": "Pune"])
        #expect(changes(server.sent.last) == ["city set"])
        let count = server.sent.count
        await manager.setUserAttributes(["city": "Pune"])
        #expect(server.sent.count == count)

        manager.removeAttribute("city")
        await manager.refresh()
        #expect(changes(server.sent.last) == ["city remove"])
        await manager.setUserAttributes(["city": "Pune"])
        #expect(changes(server.sent.last) == ["city set"])
    }

    @Test("a late reply does not repeat a removal the app did not ask for")
    func lateReplyAfterRemovalElsewhere() async {
        server.confirms = true
        let manager = manager()
        await manager.onUserIdChanged("u1", userHash: "h")
        let (sent, markSent) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        server.holdNextReply {
            markSent.finish()
            for await _ in released {}
        }
        let older = Task { await manager.setUserAttributes(["tier": "gold"]) }
        for await _ in sent {}
        server.respond(with: ["attributeInfo": [String: Any](), "removedAttributes": ["tier"]])
        await manager.refresh(force: true)
        release.finish()
        await older.value
        await manager.refresh(force: true)
        #expect(server.sent.allSatisfy { changes($0)?.contains("tier remove") == false })
    }

    @Test("a waiting change that the app repeats after a restart keeps its time")
    func repeatedPendingKeepsTime() async {
        server.confirms = false
        var now: Int64 = 1_000_000
        func launch() -> UserContextManager {
            let manager = UserContextManager(storage: storage, networkClient: server, nowMs: { now })
            manager.configure(restoredUserId: "u1")
            return manager
        }
        await launch().setUserAttributes(["plan": "gold"])
        now += 5_000
        let relaunched = launch()
        await relaunched.setUserAttributes(["plan": "gold"])
        await relaunched.refresh(force: true)
        let sent = server.sent.last?["attributeChanges"] as? [[String: Any]]
        #expect(sent?.first?["ageMs"] as? Int == 5_000)
    }

    @Test("a value set right after a logout is in the map that is sent for the next user")
    func setAfterLogoutIsSent() async {
        let manager = manager()
        await manager.onUserIdChanged("u1")
        manager.dropPreviousUser(nil)
        _ = manager.mergeAttributes(["plan": "gold"])
        await manager.onUserIdChanged(nil) // lands only now
        manager.dropPreviousUser("u2")
        await manager.onUserIdChanged("u2")
        #expect(same(server.sent.last?["attributes"], ["plan": "gold"]))
    }

    @Test("a name removed on another phone leaves this one too, unless it was set again, and causes no request")
    func removedElsewhere() async {
        server.confirms = true
        let manager = manager()
        await manager.onUserIdChanged("u1", userHash: "h")
        await manager.setUserAttributes(["plan": "gold", "tier": "a", "city": "Pune"])
        server.respond(with: ["attributes": ["city": "Pune"], "removedAttributes": ["plan", "tier"]])
        server.holdNextReply { await MainActor.run { _ = manager.mergeAttributes(["tier": "b"]) } }
        await manager.refresh(force: true)
        #expect(same(manager.attributes.map, ["tier": "b", "city": "Pune"]))

        server.respond(with: ["removedAttributes": ["plan"]])
        await manager.refresh()
        let count = server.sent.count
        server.respond(with: ["removedAttributes": ["tier"]])
        await manager.refresh(force: true)
        #expect(same(manager.attributes.map, ["city": "Pune"]))
        await manager.refresh()
        #expect(server.sent.count == count + 1)
    }

    @Test("before configure, a value is compared with the saved context and the restored user's changes", arguments: [true, false])
    func setBeforeConfigure(confirms: Bool) async {
        server.confirms = true
        let reply: [String: Any] = ["attributes": ["plan": "gold"], "attributeInfo": ["plan": ["source": "app"]]]
        let first = manager(reply: reply)
        await first.onUserIdChanged("u1", userHash: "h")
        server.confirms = confirms
        await first.setUserAttributes(["plan": "silver"])

        // Confirmed: another phone made it gold since. Not confirmed: silver still waits here.
        let relaunched = UserContextManager(storage: storage, networkClient: server)
        _ = relaunched.mergeAttributes(["plan": confirms ? "silver" : "gold"])
        relaunched.configure(restoredUserId: "u1")
        #expect(relaunched.resolvedValues["plan"] as? String == (confirms ? "silver" : "gold"))
    }

    @Test("a late reply does not turn an imported value into the app's")
    func lateReplyKeepsImported() async {
        server.confirms = true
        let manager = manager()
        await manager.onUserIdChanged("u1", userHash: "h")
        let (sent, markSent) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        server.holdNextReply {
            markSent.finish()
            for await _ in released {}
        }
        let older = Task { await manager.setUserAttributes(["city": "Pune"]) }
        for await _ in sent {}
        server.respond(with: ["attributes": ["city": "Delhi"], "attributeInfo": ["city": ["source": "imported"]]])
        manager.removeAttribute("city")
        await manager.refresh()
        let count = server.sent.count
        release.finish()
        await older.value
        for _ in 0..<100 where server.sent.count == count { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(changes(server.sent.last) == ["city remove"])
    }

    @Test("a change made again while the request was out stays unconfirmed")
    func changeDuringRequestStays() async {
        server.confirms = true
        let manager = manager()
        await manager.onUserIdChanged("u1")
        server.holdNextReply { await MainActor.run { _ = manager.mergeAttributes(["plan": "silver"]) } }

        await manager.setUserAttributes(["plan": "gold"])
        await manager.refresh()

        let change = (server.sent.last?["attributeChanges"] as? [[String: Any]])?.first
        #expect(change?["value"] as? String == "silver")
    }

    @Test("the app is killed after the identity changed but before the switch was finished")
    func killedDuringSwitch() async {
        server.confirms = false
        let first = manager()
        await first.onUserIdChanged("u1")
        await first.setUserAttributes(["plan": "gold"])
        first.dropPreviousUser("u2")
        _ = first.mergeAttributes(["plan": "silver"])

        let relaunched = manager(restoredUserId: "u2")
        #expect(same(relaunched.resolvedValues, ["plan": "silver"]))
        relaunched.dropPreviousUser("u1")
        #expect(same(relaunched.resolvedValues, ["plan": "gold"]))
    }

    @Test("an older backend's reply does not settle a change its map did not hold")
    func olderBackendKeepsOthers() async {
        let manager = manager()
        await manager.onUserIdChanged("u1")
        server.fail()
        await manager.setUserAttributes(["plan": "gold"])
        manager.removeAttribute("tier")
        manager.dropPreviousUser(nil)
        await manager.onUserIdChanged(nil)

        server.respond(with: [:])
        manager.dropPreviousUser("u1")
        await manager.onUserIdChanged("u1")
        await manager.setUserAttributes(["city": "Pune"])
        await manager.refresh(force: true)
        #expect(changes(server.sent.last) == ["plan set"], "the map had no tier, so its removal is settled")
    }

    @Test("a value set for the restored user before configure does not move to the next user")
    func restoredUserKeepsEarlyValue() {
        storage.set("u1", forKey: "context_owner")
        let manager = UserContextManager(storage: storage, networkClient: server)
        _ = manager.mergeAttributes(["plan": "gold"])

        manager.dropPreviousUser("u2")
        #expect(manager.resolvedValues.isEmpty)
        manager.dropPreviousUser("u1")
        #expect(same(manager.resolvedValues, ["plan": "gold"]))
    }

    @Test("a quick switch to another user and back does not send that user's attributes as the first one's")
    func quickSwitchAndBack() async {
        let manager = manager()
        await manager.onUserIdChanged("u1")
        await manager.setUserAttributes(["plan": "gold"])

        manager.dropPreviousUser("u2")
        _ = manager.mergeAttributes(["plan": "silver"])
        manager.dropPreviousUser("u1")
        #expect(self.manager(restoredUserId: "u1").attributes.map.isEmpty, "the app was killed here")
        await manager.onUserIdChanged("u2")
        await manager.onUserIdChanged("u1")

        #expect(server.sent.last?["userId"] as? String == "u1")
        #expect(server.sent.last?["attributes"] == nil)
        #expect(changes(server.sent.last) == [])
    }

    @Test("unconfirmed changes are kept for the twenty latest users")
    func changesOfTwentyUsers() async throws {
        let manager = manager()
        for number in 0..<22 {
            manager.dropPreviousUser("u\(number)")
            _ = manager.mergeAttributes(["plan": "gold"])
        }
        let kept = try JSONSerialization.jsonObject(with: #require(storage.data(forKey: "attribute_changes")))
        #expect((kept as? [String: Any])?.count == 20)
        #expect((kept as? [String: Any])?["u21"] != nil)
        #expect((kept as? [String: Any])?["u0"] == nil)
    }

    @Test("an attribute the server refused is sent once per launch, not on every screen", arguments: [true, false, nil])
    func refusedIsSentOnce(confirms: Bool?) async {
        server.confirms = confirms
        let manager = manager(reply: ["droppedAttributes": ["plan"]])
        await manager.onUserIdChanged("u1")
        await manager.setUserAttributes(["plan": "gold"])
        let count = server.sent.count
        await manager.setUserAttributes(["plan": "gold"])
        #expect(server.sent.count == count)
        await manager.refresh(force: true)
        #expect(changes(server.sent.last) == [])

        let relaunched = self.manager(reply: [:], restoredUserId: "u1")
        await relaunched.setUserAttributes(["plan": "gold"])
        #expect(changes(server.sent.last) == ["plan set"])
    }

    @Test("a verified reply without attributeInfo leaves the phone's attributes on top, as in 4.8.0")
    func verifiedWithoutInfo() async {
        let manager = manager(reply: ["verified": true, "attributes": ["plan": "gold", "city": "Pune"]])
        server.confirms = true
        await manager.onUserIdChanged("u1", userHash: "h")
        await manager.setUserAttributes(["plan": "silver"])

        #expect(same(manager.resolvedValues, ["plan": "silver", "city": "Pune"]))
    }

    // MARK: Mid-session eligibility

    /// `campaignEligibility` for one campaign that `order_placed` can change.
    private func eligibility(_ status: String, version: String = "t1") -> [String: Any] {
        ["version": 1, "targetingVersion": version, "campaigns": ["nudge": [
            "status": status, "validUntil": NSNull(), "reevaluateOn": [["source": "app", "name": "order_placed"]],
        ]]]
    }

    private func signedIn(_ status: String) async -> UserContextManager {
        let manager = manager(reply: [
            "campaigns": status == "eligible" ? ["nudge"] : [String](), "campaignEligibility": eligibility(status),
        ])
        await manager.onUserIdChanged("u1")
        return manager
    }

    private func order(_ manager: UserContextManager, _ id: String = "E1", at: Date = Date()) {
        manager.eligibility.record(
            ["event_id": id, "event_name": "order_placed", "user_id": "u1", "properties": ["amount": 900]],
            occurredAt: at, isAppEvent: true)
    }

    /// Runs `body` and waits for the evaluation it causes.
    private func evaluated(_ manager: UserContextManager, _ body: () -> Void) async {
        var ended = false
        manager.eligibility.onEvaluationEnded = { ended = true }
        body()
        for _ in 0..<500 where !ended { try? await Task.sleep(nanoseconds: 10_000_000) }
        manager.eligibility.onEvaluationEnded = nil
        #expect(ended)
    }

    @Test("an answer for another targetingVersion keeps the last known eligibility")
    func keepsLastKnown() async {
        let manager = await signedIn("eligible")
        server.respondToEval(eligibility("notEligible", version: "t2"))

        await evaluated(manager) { order(manager) }

        #expect(manager.eligibleCampaigns == ["nudge"])
    }

    @Test("an evaluation overtaken by a newer user context is not applied")
    func overtakenEvaluationIsDropped() async {
        let manager = await signedIn("notEligible")
        server.respondToEval(eligibility("eligible"))
        let (sent, markSent) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        server.holdNextReply {
            markSent.finish()
            for await _ in released {}
        }
        var applied = false
        manager.onContextSettled = { applied = applied || !manager.eligibleCampaigns.isEmpty }

        await evaluated(manager) {
            order(manager)
            Task {
                for await _ in sent {}
                await manager.refresh(force: true)
                // The newer user context asks again about the order.
                server.respondToEval(eligibility("notEligible"))
                release.finish()
            }
        }

        #expect(!applied)
    }

    @Test("a later user context asks again about what just happened, but not one an evaluation asked for")
    func laterReplyMarksRecentEvents() async {
        let manager = await signedIn("notEligible")
        server.respondToEval(eligibility("notEligible"))
        await evaluated(manager) { order(manager) }
        #expect(!manager.eligibility.awaits("nudge"))

        await evaluated(manager) { Task { await manager.refresh(force: true) } }
        #expect(server.evals.count == 2)

        server.respondToEval([:], status: 409)
        await evaluated(manager) { order(manager, "E2") }
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(server.evals.count == 3)
    }

    @Test("an outdated-targeting reply for a user who left refreshes nothing, also when that user is back", arguments: [["u2"], ["u2", "u1"]])
    func lateConflictAfterSwitch(switches: [String]) async {
        let manager = await signedIn("notEligible")
        server.respondToEval([:], status: 409)
        let (sent, markSent) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        server.holdNextReply {
            markSent.finish()
            for await _ in released {}
        }
        order(manager)
        for await _ in sent {}
        let before = server.sent.count
        for user in switches {
            manager.dropPreviousUser(user)
            await manager.onUserIdChanged(user)
        }
        release.finish()
        try? await Task.sleep(nanoseconds: 200_000_000)

        #expect(server.sent.count == before + switches.count, "one user context for each switch")
    }

    @Test("more than 100 matching events refresh the user context instead, once a minute")
    func tooManyEventsRefresh() async {
        let manager = await signedIn("notEligible")
        let before = server.sent.count

        await evaluated(manager) { for number in 0...100 { order(manager, "E\(number)") } }
        await evaluated(manager) { order(manager, "E101") }

        #expect(server.evals.isEmpty)
        #expect(server.sent.count == before + 1)
        #expect(manager.eligibility.awaits("nudge"), "still to be evaluated")
    }

    @Test("an event from before the clock was set back is not sent: the server refuses one in the future")
    func clockSetBack() async {
        let manager = await signedIn("notEligible")
        await evaluated(manager) {
            order(manager, "E1", at: Date(timeIntervalSinceNow: 3600))
            order(manager, "E2")
        }
        let sent = server.evals.last?["recentEvents"] as? [[String: Any]]
        #expect(sent?.map { $0["id"] as? String } == ["E2"])
    }

    @Test("a user context that arrives after a newer evaluation still counts, and asks again")
    func lateUserContextIsApplied() async {
        let manager = await signedIn("notEligible")
        server.confirms = true
        server.respondToEval(eligibility("eligible"))
        let (sent, markSent) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        server.holdNextReply {
            markSent.finish()
            for await _ in released {}
        }
        let update = Task { await manager.setUserAttributes(["plan": "gold"]) }
        for await _ in sent {}
        await evaluated(manager) { order(manager) }
        #expect(manager.eligibleCampaigns == ["nudge"])

        await evaluated(manager) { release.finish() }
        await update.value
        #expect(server.evals.count == 2)
        #expect(manager.eligibleCampaigns == ["nudge"])
        await manager.refresh(force: true)
        #expect(changes(server.sent.last) == [], "its changes are settled")
    }

    @Test("a user who signs in and is replaced before the first request leaves no events behind")
    func fastSwitchDropsEvents() async throws {
        let manager = manager(reply: ["campaignEligibility": eligibility("notEligible")])
        manager.dropPreviousUser("u1")
        order(manager)
        manager.dropPreviousUser("u2")
        await manager.onUserIdChanged("u2")
        try await Task.sleep(nanoseconds: 200_000_000)

        #expect(server.evals.isEmpty)
    }

    @Test("recording events stays fast with many campaigns")
    func recordingIsFast() async {
        let on = (0..<10).map { ["source": "app", "name": $0 == 0 ? "order_placed" : "event_\($0)"] }
        let campaigns = Dictionary(uniqueKeysWithValues: (0..<50).map {
            ("c\($0)", ["status": "eligible", "reevaluateOn": on] as [String: Any])
        })
        let manager = manager(reply: [
            "campaignEligibility": ["version": 1, "targetingVersion": "t1", "campaigns": campaigns],
        ])
        await manager.onUserIdChanged("u1")

        // One of 100 events takes well under a millisecond; parsing the map for each kept event took over 100.
        let took = ContinuousClock().measure { for number in 0..<100 { order(manager, "E\(number)") } }
        #expect(took < .seconds(1))
    }

    @Test("a reply without campaignEligibility turns it off: campaigns decides again")
    func offWithoutTheKey() async {
        let manager = await signedIn("notEligible")
        order(manager)
        server.respond(with: ["campaigns": ["nudge"]])
        await manager.refresh(force: true)

        #expect(!manager.eligibility.awaits("nudge"))
        #expect(manager.eligibleCampaigns == ["nudge"])
    }

    @Test("a reply to an older request does not replace a newer one, and what changed since is sent again as it is now", arguments: ["a", "b"])
    func olderReplyIsDropped(carried: String) async {
        server.confirms = true
        let manager = manager(reply: ["campaigns": ["old"]])
        await manager.onUserIdChanged("u1")
        let (sent, markSent) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        server.holdNextReply {
            markSent.finish()
            for await _ in released {}
        }
        let older = Task { await manager.setUserAttributes(["plan": carried]) }
        for await _ in sent {}
        server.respond(with: ["campaigns": ["new"]])
        await manager.setUserAttributes(["plan": "b"])
        #expect(server.sent.count == 3)
        release.finish()
        await older.value
        #expect(manager.eligibleCampaigns == ["new"])

        // The server may have received a after b, and then a is what it has now.
        for _ in 0..<100 where server.sent.count < 4 { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(server.sent.count == (carried == "a" ? 4 : 3))
        #expect(same(server.sent.last?["attributes"], ["plan": "b"]))
        let again = server.sent.last?["attributeChanges"] as? [[String: Any]]
        #expect(again?.first?["value"] as? String == "b")
    }

    @Test("a late reply from before a logout is ignored, also when the same user is back")
    func replyFromBeforeLogout() async {
        let manager = manager()
        server.confirms = true
        await manager.onUserIdChanged("u1")
        let (sent, markSent) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        server.holdNextReply {
            markSent.finish()
            for await _ in released {}
        }
        let older = Task { await manager.setUserAttributes(["plan": "a"]) }
        for await _ in sent {}
        await manager.setUserAttributes(["plan": "b"])
        manager.dropPreviousUser(nil)
        await manager.onUserIdChanged(nil)
        manager.dropPreviousUser("u1")
        await manager.onUserIdChanged("u1")

        release.finish()
        await older.value
        await manager.refresh(force: true)
        #expect(changes(server.sent.last) == [], "the emptied phone must not remove it")
    }

    @Test("a logout and another login in one tick keep what is set for the new user")
    func logoutLoginSetInOneTick() async {
        let manager = manager()
        await manager.onUserIdChanged("u1")
        manager.dropPreviousUser(nil)
        manager.dropPreviousUser("u2")
        _ = manager.mergeAttributes(["plan": "gold"])
        await manager.onUserIdChanged(nil)
        await manager.onUserIdChanged("u2")

        #expect(same(self.manager(restoredUserId: "u2").attributes.map, ["plan": "gold"]))
    }

    // dmc-case: dmc.user_context.attributes_merge_fast
    @Test("sends the whole map, not a delta, so a failed send self-heals")
    func sendsWholeMap() async {
        let manager = manager()
        await manager.onUserIdChanged("u1")

        await manager.setUserAttributes(["a": "1"])
        await manager.setUserAttributes(["b": "2"])

        #expect(same(server.sent.last?["attributes"], ["a": "1", "b": "2"]))
    }

    @Test("skips the request when nothing changed and the cache is valid")
    func skipsWhenNothingChanged() async {
        let manager = manager()
        await manager.onUserIdChanged("u1")
        let afterIdentify = server.sent.count

        // Same values again: a returning user must not put a write on the app-start path.
        await manager.setUserAttributes(["plan": "pro"])
        let afterFirst = server.sent.count
        await manager.setUserAttributes(["plan": "pro"])

        #expect(afterFirst > afterIdentify)
        #expect(server.sent.count == afterFirst)
    }

    // dmc-case: dmc.user_context.attributes_merge_fast
    @Test("app-supplied attributes win over imported ones")
    func appAttributesWin() async {
        let manager = manager(reply: [
            "campaigns": [String](),
            "attributes": ["city": "Gurugram", "country": "India"],
            "expiresInSeconds": 900,
        ])
        await manager.onUserIdChanged("u1")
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
        await manager.onUserIdChanged("u1")
        await manager.setUserAttributes(["plan": "pro"])
        #expect(manager.eligibleCampaigns == ["c1"])

        manager.dropPreviousUser(nil)
        await manager.onUserIdChanged(nil)

        // The anonymous id survives logout, so anything left here would be
        // inherited by whoever logs in next.
        #expect(manager.attributes.map.isEmpty)
        #expect(manager.resolvedAttributes.isEmpty)
        #expect(manager.eligibleCampaigns.isEmpty)
    }

    @Test("a cached context survives a failed refresh")
    func cachedContextSurvivesFailure() async {
        let manager = manager(reply: [
            "campaigns": ["c1"], "attributes": ["city": "Gurugram"], "expiresInSeconds": 900,
        ])
        await manager.onUserIdChanged("u1")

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
        await manager.onUserIdChanged("u1")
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
        await manager.onUserIdChanged("u1")
        #expect(manager.contextState == "fresh")
        let first = server.sent.count

        await manager.refresh()
        #expect(server.sent.count == first)

        now += 901_000
        #expect(manager.contextState == "stale")
        #expect(manager.needsRefresh)
        await manager.refresh()
        #expect(server.sent.count == first + 1)
    }

    // dmc-case: dmc.user_context.clearing_user_drops_context
    @Test("a change of user is not answered with the previous user's context")
    func previousUserDroppedAtOnce() async {
        let manager = manager(reply: ["campaigns": ["c1"], "attributes": ["plan": "pro"], "expiresInSeconds": 900])
        await manager.onUserIdChanged("u1")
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
            await manager.onUserIdChanged("u1")

            await manager.setUserAttributes([
                "plan": "gold", "cart_total": 520.5, "orders": 3, "beta": false, "tags": ["a", "b"] as [Any],
            ])

            let typed: [String: Any] = [
                "plan": "gold", "cart_total": 520.5, "orders": 3, "beta": false, "tags": ["a", "b"],
            ]
            #expect(same(server.sent.last?["attributes"], typed))
            #expect(same(manager.resolvedValues, typed.merging(["score": 7, "vip": true]) { a, _ in a }))
            #expect(manager.resolvedAttributes["orders"] == "3")

            manager.configure(restoredUserId: "u1")
            #expect(same(manager.attributes.map, typed))
        }

        // dmc-case: dmc.user_context.typed_attributes_kept_for_rules
        @Test("drop other values with a log line each")
        func dropOthers() async {
            server.respond(with: ["campaigns": [String](), "attributes": [String: Any](), "expiresInSeconds": 900])
            let sink = RecordSink()
            DigiaLogger.registerSink(sink)
            defer { DigiaLogger.unregisterSink(sink) }
            let manager = UserContextManager(storage: storage, networkClient: server)
            manager.configure(restoredUserId: nil)
            await manager.onUserIdChanged("u1")

            await manager.setUserAttributes([
                "ok": "yes",
                "map": ["a": 1],
                "mixed": ["a", 1] as [Any],
                "nan": Double.nan,
                "when": Date(timeIntervalSince1970: 0),
            ])

            #expect(same(manager.attributes.map, ["ok": "yes"]))
            #expect(same(server.sent.last?["attributes"], ["ok": "yes"]))
            let dropped = sink.records.filter { $0.message.contains("dropped") }
            #expect(dropped.count == 4)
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
            await manager.onUserIdChanged("u1", userHash: "abc")
            #expect(server.sent.last?["userHash"] as? String == "abc")

            manager.configure(restoredUserId: "u1", restoredUserHash: "abc")
            await manager.refresh(force: true)
            #expect(server.sent.last?["userHash"] as? String == "abc")
        }

        @Test("is not sent after a switch to a user without one")
        func notSentAfterSwitch() async {
            let manager = make()
            await manager.onUserIdChanged("u1", userHash: "abc")
            await manager.onUserIdChanged("u2")

            #expect(server.sent.last?["userId"] as? String == "u2")
            #expect(server.sent.last?["userHash"] == nil)
        }

        @Test("verified false reports one health event and one line per session")
        func unverifiedReportedOnce() async {
            let sink = RecordSink()
            DigiaLogger.registerSink(sink)
            defer { DigiaLogger.unregisterSink(sink) }
            let manager = make(verified: false)

            await manager.onUserIdChanged("u1", userHash: "bad")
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

            await manager.onUserIdChanged("asha")
            #expect(unverified().count == 1)
            #expect(unverified().first?.extras["cause"] == "missing_hash")

            await manager.onUserIdChanged("asha")
            await manager.refresh(force: true)
            #expect(unverified().count == 1)

            await manager.onUserIdChanged("ravi")
            #expect(unverified().count == 2)

            await manager.onUserIdChanged(nil)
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
                await manager.onUserIdChanged("asha")
                await manager.onUserIdChanged("ravi")
            }
            #expect(causes == ["missing_hash", "missing_hash"])
        }

        @Test("server_unverified after missing_hash for one user reaches the health sink")
        func serverUnverifiedAfterMissingHashReported() async {
            let manager = make(verified: false)
            let causes = await healthCauses {
                await manager.onUserIdChanged("asha")
                await manager.onUserIdChanged("asha", userHash: "bad")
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

            await manager.onUserIdChanged("asha", userHash: "h")

            let unverified = sink.records.filter { $0.reason?.wire == "user_hash_unverified" }
            #expect(unverified.isEmpty)
        }
    }
}
