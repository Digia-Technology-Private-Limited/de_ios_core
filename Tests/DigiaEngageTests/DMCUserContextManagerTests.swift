import Foundation
import Testing
@testable import DigiaEngage

/// Answers the userContext call and keeps each body it was sent.
private final class ContextServer: NetworkClient, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [[String: Any]] = []
    private var reply: () throws -> [String: Any] = { [:] }
    private var raw: Data?

    var sent: [[String: Any]] { lock.withLock { bodies } }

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
        if let raw = lock.withLock({ raw }) {
            return NetworkResponse(statusCode: 200, headers: [:], body: raw, isSuccessful: true)
        }
        let body = try lock.withLock { reply }()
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
        #expect(manager.attributes.saved["plan"] as? String == "gold")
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
        #expect(manager.attributes.saved["a_attr"] == nil)
    }

    // dmc-case: dmc.user_context.attributes_merge_fast
    @Test("attributes merge across calls rather than replacing")
    func attributesMerge() async {
        let manager = manager()
        await manager.onUserIdChanged("u1")

        await manager.setUserAttributes(["plan": "pro"])
        await manager.setUserAttributes(["cart": "3"])

        // A screen sending 'cart' must not clear the 'plan' another screen set.
        #expect(same(manager.attributes.saved, ["plan": "pro", "cart": "3"]))
        #expect(same(server.sent.last?["attributes"], ["plan": "pro", "cart": "3"]))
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
        await manager.onUserIdChanged("asha")
        let occurredAt = Date()
        manager.liveEligibility.record(
            ["user_id": "asha", "event_id": "1", "event_name": "order_placed"], occurredAt: occurredAt, isAppEvent: true)
        for _ in 0..<300 where server.sent.last?["recentEvents"] == nil { try await Task.sleep(nanoseconds: 10_000_000) }

        let events = try #require(server.sent.last?["recentEvents"] as? [[String: Any]])
        let sent = try #require(events.first?["occurredAt"] as? Int64)
        let expected = Int64(occurredAt.timeIntervalSince1970 * 1000) + offsetMs
        #expect(abs(sent - expected) < 1_000)
    }

    @Test("a malformed saved change does not discard the other unsent changes")
    func malformedSavedChangeKeepsTheRest() async {
        storage.set("asha", forKey: "context_owner")
        storage.set(json: [
            "asha": [
                "plan": ["value": "gold", "id": "1", "at": 1],
                "city": ["id": "2", "at": 1],
                "text": "not a change",
                "nested": ["value": ["a": 1], "id": "3", "at": 1],
                "empty": [String: Any](),
            ] as [String: Any],
            "ravi": "not a user's changes",
        ] as [String: Any], forKey: "attribute_changes")

        await manager(restoredUserId: "asha").refresh()

        let sent = server.sent.last?["attributeChanges"] as? [[String: Any]] ?? []
        #expect(sent.map { "\($0["op"] ?? "") \($0["name"] ?? "")" } == ["remove city", "set plan"])
    }

    @Test("sends the whole map, not a delta, so a failed send self-heals")
    func sendsWholeMap() async {
        let manager = manager()
        await manager.onUserIdChanged("u1")

        await manager.setUserAttributes(["a": "1"])
        await manager.setUserAttributes(["b": "2"])

        #expect(same(server.sent.last?["attributes"], ["a": "1", "b": "2"]))
    }

    @Test("repeating an explicit set writes again, but a refresh without changes skips")
    func repeatedSet() async {
        let manager = manager()
        await manager.onUserIdChanged("u1")
        await manager.setUserAttributes(["plan": "pro"])
        let afterFirst = server.sent.count
        await manager.setUserAttributes(["plan": "pro"])
        await manager.refresh()
        #expect(server.sent.count == afterFirst + 1)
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

        await manager.onUserIdChanged(nil)

        // The anonymous id survives logout, so anything left here would be
        // inherited by whoever logs in next.
        #expect(manager.attributes.saved.isEmpty)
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
            #expect(same(manager.attributes.saved, typed))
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

            #expect(same(manager.attributes.saved, ["ok": "yes"]))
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
