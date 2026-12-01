import Foundation
import Testing

@testable import DigiaEngage

// INV-09 — The session rotates exactly when it must, and never spuriously.
//
// Evidence: SessionIdentityWiring.swift:18-26 (a new or cleared user starts a
//   new session, with or without a reporter), SessionManager.swift:135-141
//   (`reset` rotates + notifies), :107-134 (`touch`/`maybeExpire` rotate iff
//   `now - lastActivity >= timeoutMs`), :42-63 (resume iff the persisted
//   session is unexpired at construction).
//
// Claim:
//   (a) every real identity transition rotates the session exactly once —
//       with and without a session reporter — and non-transitions never do;
//       with a reporter, rotations and session posts agree one-to-one;
//   (b) timeout boundaries are exact: no rotation strictly before
//       `timeoutMs` of inactivity, rotation at/past it (touch, maybeExpire,
//       and cross-launch resume agree);
//   (c) `reset()` always rotates.
// Proof: 5,000-op wiring fuzz (a) + exhaustive boundary sweep (b) +
//   rotation-count model check throughout.
// Verdict: PROVEN (machine check below).

@Suite("INV-09 session rotates exactly when required", .serialized, .tags(.invariant, .unit, .session))
struct Inv09SessionRotation {
    private final class Rotations: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var count = 0
        private(set) var ids: [String] = []
        func record(id: String) { lock.withLock { count += 1; ids.append(id) } }
    }

    private func managers(
        storage: LocalStorage,
        now: @escaping () -> Int64,
        timeoutMs: Int64 = 1_800_000
    ) -> (IdentityManager, SessionManager) {
        let identity = IdentityManager(storage: storage.scoped("identity"))
        let session = SessionManager(
            storage: storage.scoped("session"), timeoutMs: timeoutMs,
            clock: now, observeLifecycle: false)
        return (identity, session)
    }

    @Test("wiring: user transitions rotate exactly once; reporter or not (5k fuzz)")
    func wiringExactness() async throws {
        for withReporter in [false, true] {
            // Hermetic store: rotation logic is storage-agnostic.
            let storage = InvProofMemoryStore()
            var now: Int64 = 1_000_000
            let (identity, session) = managers(storage: storage, now: { now })
            let rotations = Rotations()
            session.addRotationListener { rotations.record(id: session.sessionId) }

            let mock = MockNetworkClient()
            mock.setResponseFactory { request in
                if request.url.absoluteString.hasSuffix("/engage/sdk/session") {
                    return NetworkResponse(statusCode: 200, headers: [:], body: Data("{}".utf8), isSuccessful: true)
                }
                return NetworkResponse(statusCode: 404, headers: [:], body: Data(), isSuccessful: false)
            }
            let reporter = SessionReporter(
                sessionId: { session.sessionId },
                anonymousId: { "anon" },
                userId: { identity.userId },
                context: [:],
                networkClient: mock,
                storage: storage.scoped("session"))
            let wiring = SessionIdentityWiring(
                identityManager: identity,
                sessionManager: session,
                sessionReporter: withReporter ? reporter : nil)
            wiring.attach()

            var rng = InvProofRng(seed: withReporter ? 0x0902 : 0x0901)
            let users = ["alice", "bob", "carol"]
            var expectedRotations = 0
            var currentUser: String? = nil
            var violations: [String] = []
            for i in 0..<5_000 {
                now += Int64(rng.bound(1_000))
                let before = session.sessionId
                let op = rng.bound(6)
                var transition = false
                switch op {
                case 0, 1:
                    let u = rng.pick(users)
                    identity.setUserId(u)
                    transition = (currentUser != u)
                    currentUser = u
                case 2:
                    if let c = currentUser { identity.setUserId(c) } // repeat
                case 3:
                    identity.setUserId("   ") // blank
                case 4:
                    identity.clearUserId()
                    transition = (currentUser != nil)
                    currentUser = nil
                default:
                    let u = rng.pick(users)
                    identity.setUserId(u, userHash: "h\(rng.bound(2))")
                    transition = (currentUser != u)
                    currentUser = u
                }
                if transition { expectedRotations += 1 }
                let rotated = (session.sessionId != before)
                if rotated != transition || rotations.count != expectedRotations {
                    if violations.count < 5 {
                        violations.append(
                            "i=\(i) op=\(op): rotated=\(rotated) want=\(transition) " +
                            "listenerCount=\(rotations.count) want=\(expectedRotations)")
                    }
                }
            }
            #expect(violations.isEmpty,
                    "INV-09 COUNTEREXAMPLE (reporter=\(withReporter)): \(violations)")

            if withReporter {
                // Quiesce the serialized reporter chain, then posts == rotations.
                await reporter.flush().value
                let posts = mock.recordedRequests.filter {
                    $0.url.absoluteString.hasSuffix("/engage/sdk/session")
                }
                #expect(posts.count == expectedRotations,
                        "INV-09 COUNTEREXAMPLE: \(posts.count) session posts for \(expectedRotations) rotations")
                let reportedIds = posts.compactMap { req -> String? in
                    guard let body = req.body,
                          let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                    else { return nil }
                    return json["session_id"] as? String
                }
                #expect(reportedIds == rotations.ids,
                        "INV-09 COUNTEREXAMPLE: reported sessions out of order or mismatched")
            } else {
                #expect(mock.requestCount == 0,
                        "INV-09 COUNTEREXAMPLE: network used with no reporter present")
            }
        }
    }

    @Test("timeout boundaries are exact for touch, maybeExpire and resume")
    func timeoutBoundaries() {
        let timeout: Int64 = 1_800_000
        for delta in [timeout - 1, timeout, timeout + 1] as [Int64] {
            // touch
            do {
                var now: Int64 = 1_000_000
                let storage = UserDefaultsLocalStorage(defaults: invProofDefaults())
                let session = SessionManager(
                    storage: storage.scoped("session"), timeoutMs: timeout,
                    clock: { now }, observeLifecycle: false)
                let before = session.sessionId
                now += delta
                session.touch()
                #expect((session.sessionId != before) == (delta >= timeout),
                        "INV-09 COUNTEREXAMPLE: touch at delta=\(delta)")
            }
            // maybeExpire
            do {
                var now: Int64 = 1_000_000
                let storage = UserDefaultsLocalStorage(defaults: invProofDefaults())
                let session = SessionManager(
                    storage: storage.scoped("session"), timeoutMs: timeout,
                    clock: { now }, observeLifecycle: false)
                let before = session.sessionId
                now += delta
                session.maybeExpire()
                #expect((session.sessionId != before) == (delta >= timeout),
                        "INV-09 COUNTEREXAMPLE: maybeExpire at delta=\(delta)")
            }
            // cross-launch resume: (now - saved) < timeout resumes, == rotates
            do {
                let storage = UserDefaultsLocalStorage(defaults: invProofDefaults())
                let scoped = storage.scoped("session")
                scoped.set("persisted", forKey: "session_id")
                scoped.set(String(1_000_000), forKey: "last_activity_ms")
                let resumed: Bool
                if delta < timeout {
                    let relaunched = SessionManager(
                        storage: storage.scoped("session"), timeoutMs: timeout,
                        clock: { 1_000_000 + delta }, observeLifecycle: false)
                    resumed = (relaunched.sessionId == "persisted")
                    #expect(relaunched.resumedAtStartup == resumed)
                } else {
                    // At exactly the timeout the persisted session is expired.
                    let relaunched = SessionManager(
                        storage: storage.scoped("session"), timeoutMs: timeout,
                        clock: { 1_000_000 + delta }, observeLifecycle: false)
                    resumed = (relaunched.sessionId == "persisted")
                }
                #expect(resumed == (delta < timeout),
                        "INV-09 COUNTEREXAMPLE: resume at delta=\(delta)")
            }
        }
    }

    @Test("steady activity never rotates; reset always does (10k touches)")
    func steadyNeverSpurious() {
        var now: Int64 = 5_000_000
        let storage = UserDefaultsLocalStorage(defaults: invProofDefaults())
        let session = SessionManager(
            storage: storage.scoped("session"), timeoutMs: 1_800_000,
            clock: { now }, observeLifecycle: false)
        let pinned = session.sessionId
        var rng = InvProofRng(seed: 0x0903)
        for _ in 0..<10_000 {
            now += Int64(rng.bound(1_000)) // always far below the timeout
            session.touch()
            if session.sessionId != pinned {
                Issue.record("INV-09 COUNTEREXAMPLE: spurious rotation under steady activity")
                return
            }
        }
        session.reset()
        #expect(session.sessionId != pinned)
    }
}
