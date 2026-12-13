import Foundation
import Testing

@testable import DigiaEngage

/// Cross-SDK parity machine checks P01–P10.
///
/// Each test feeds the shared vectors in
/// `testkit/contracts/parity/parity_vectors_p01_p10.json` (loaded from the
/// neutral checkout when present, embedded copy otherwise) into the real
/// production path on this stack and asserts the wire-identical output the
/// other three cores assert in their twin files.
@MainActor
@Suite("Parity P01–P10", .tags(.contract, .parity))
struct ParityP01P10Tests {
    private static let t0: Int64 = 1_700_000_000_000
    private static let day: Int64 = 86_400_000

    private func isolatedStorage() -> (LocalStorage, UserDefaults) {
        let defaults = UserDefaults(suiteName: "test_parity_\(UUID().uuidString)")!
        return (UserDefaultsLocalStorage(defaults: defaults), defaults)
    }

    // MARK: - Vector loading

    private static let vectors: [String: Any] = {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [
            "../../../../../../testkit/contracts/parity/parity_vectors_p01_p10.json",
            "../../../../../testkit/contracts/parity/parity_vectors_p01_p10.json",
            "../../../../testkit/contracts/parity/parity_vectors_p01_p10.json",
        ].map { here.appendingPathComponent($0).standardized }
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return doc
            }
        }
        let data = Data(embeddedP06.utf8)
        // The fallback embeds the p06_frequency object itself; wrap it to the file's shape.
        if let p06 = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return ["p06_frequency": p06]
        }
        return [:]
    }()

    private static func p06() -> [String: Any] {
        vectors["p06_frequency"] as! [String: Any]
    }

    // MARK: - P01 lifecycle states

    @Test("P01 states are pending/displaying/settled")
    func p01States() {
        #expect(PresentationState.pending.value == "pending")
        #expect(PresentationState.displaying.value == "displaying")
        #expect(PresentationState.settled.value == "settled")
        #expect(PresentationState.allCases.count == 3)
    }

    @Test("P01 every outcome arm carries its reason wire, exhaustive")
    func p01OutcomeArms() {
        for reason in DropReason.allCases {
            let outcome = PresentationOutcome.dropped(reason: reason, detail: nil)
            #expect(outcome.kind == "dropped")
            #expect(outcome.reasonValue == reason.value)
            #expect(outcome.reasonValue == reason.wire)
        }
        for reason in DismissReason.allCases {
            let outcome = PresentationOutcome.dismissed(reason: reason, completed: false)
            #expect(outcome.kind == "dismissed")
            #expect(outcome.reasonValue == reason.value)
            #expect(outcome.reasonValue == reason.wire)
        }
    }

    // MARK: - P02 identity rotation

    private func identityAndSession(now: @escaping () -> Int64) -> (IdentityManager, SessionManager, LocalStorage) {
        let (storage, _) = isolatedStorage()
        let identity = IdentityManager(storage: storage.scoped("identity"), idGenerator: { "device-test" })
        let session = SessionManager(storage: storage.scoped("session"), timeoutMs: 1_800_000, clock: now, observeLifecycle: false)
        return (identity, session, storage)
    }

    @Test("P02 anonymous set rotates, repeat set does not")
    func p02SetAndRepeat() {
        let (identity, session, _) = identityAndSession(now: { 1_000_000 })
        var rotations = 0
        identity.addUserChangedListener { session.reset() }
        session.addRotationListener { rotations += 1 }

        let before = session.sessionId
        identity.setUserId("u1")
        #expect(session.sessionId != before)
        #expect(rotations == 1)

        identity.setUserId("u1")
        #expect(rotations == 1)
    }

    @Test("P02 hash-only update rotates nothing, user switch rotates")
    func p02HashAndSwitch() {
        let (identity, session, _) = identityAndSession(now: { 1_000_000 })
        var rotations = 0
        identity.addUserChangedListener { session.reset() }
        session.addRotationListener { rotations += 1 }

        identity.setUserId("u1", userHash: "h1")
        let count = rotations
        identity.setUserId("u1", userHash: "h2")
        #expect(identity.userHash == "h2")
        #expect(rotations == count)

        identity.setUserId("u2")
        #expect(identity.userId == "u2")
        #expect(identity.userHash == nil)
        #expect(rotations == count + 1)
    }

    @Test("P02 blank ids are ignored, clearing anonymous is a no-op")
    func p02BlankAndAnonymousClear() {
        let (identity, session, _) = identityAndSession(now: { 1_000_000 })
        var rotations = 0
        identity.addUserChangedListener { session.reset() }
        session.addRotationListener { rotations += 1 }

        identity.setUserId("   ")
        #expect(identity.userId == nil)
        #expect(rotations == 0)

        identity.clearUserId()
        #expect(rotations == 0)
    }

    @Test("P02 clearing an identified user rotates")
    func p02ClearRotates() {
        let (identity, session, _) = identityAndSession(now: { 1_000_000 })
        var rotations = 0
        identity.addUserChangedListener { session.reset() }
        session.addRotationListener { rotations += 1 }

        identity.setUserId("u1")
        let count = rotations
        identity.clearUserId()
        #expect(identity.userId == nil)
        #expect(rotations == count + 1)
    }

    // MARK: - P03 session wiring

    private func reporter(session: SessionManager, net: MockNetworkClient, storage: LocalStorage) -> SessionReporter {
        SessionReporter(
            sessionId: { session.sessionId },
            anonymousId: { "anon" },
            userId: { nil },
            context: [:],
            networkClient: net,
            storage: storage
        )
    }

    @Test("P03 user change resets the session even with no reporter")
    func p03WiringNoReporter() {
        let (identity, session, _) = identityAndSession(now: { 1_000_000 })
        SessionIdentityWiring(identityManager: identity, sessionManager: session, sessionReporter: nil).attach()

        let before = session.sessionId
        identity.setUserId("u1")
        #expect(session.sessionId != before)
    }

    @Test("P03 rotation reports, startup reports fresh and flushes resumed")
    func p03WiringReports() async {
        let net = MockNetworkClient()
        net.enqueueResponse(statusCode: 200, body: "{}")
        var now: Int64 = 1_000_000
        let (storage, _) = isolatedStorage()
        let identity = IdentityManager(storage: storage.scoped("i1"), idGenerator: { "device-test" })

        let fresh = SessionManager(storage: storage.scoped("s1"), timeoutMs: 1_800_000, clock: { now }, observeLifecycle: false)
        #expect(!fresh.resumedAtStartup)
        let repFresh = reporter(session: fresh, net: net, storage: storage.scoped("reports"))
        let freshWiring = SessionIdentityWiring(identityManager: identity, sessionManager: fresh, sessionReporter: repFresh)
        freshWiring.attach()
        // Startup on a fresh session reports it (fire-and-forget in prod;
        // flushing the same reporter afterwards proves the report landed).
        freshWiring.reportStartup()
        await repFresh.flush().value
        #expect(net.requestCount == 1)
        #expect(sessionId(of: net) == fresh.sessionId)

        now += 600_000
        let resumed = SessionManager(storage: storage.scoped("s1"), timeoutMs: 1_800_000, clock: { now }, observeLifecycle: false)
        #expect(resumed.resumedAtStartup)
        #expect(resumed.sessionId == fresh.sessionId)
        net.reset()
        net.enqueueResponse(statusCode: 200, body: "{}")
        let repResumed = reporter(session: resumed, net: net, storage: storage.scoped("reports"))
        let resumedWiring = SessionIdentityWiring(identityManager: identity, sessionManager: resumed, sessionReporter: repResumed)
        resumedWiring.attach()
        resumedWiring.reportStartup()
        await repResumed.flush().value
        #expect(net.requestCount == 0)

        var fires = 0
        resumed.addRotationListener { fires += 1 }
        resumed.reset()
        await repResumed.flush().value
        #expect(fires == 1)
        #expect(net.requestCount == 1)
        #expect(sessionId(of: net) == resumed.sessionId)
    }

    private func sessionId(of net: MockNetworkClient) -> String? {
        guard let body = net.lastRequest?.body,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return nil }
        return obj["session_id"] as? String
    }

    // MARK: - P04 foreground/background

    @Test("P04 foreground rotates only past the timeout, stamps on background")
    func p04ForegroundBackground() {
        var now: Int64 = 1_000_000
        let (storage, _) = isolatedStorage()
        func create() -> SessionManager {
            SessionManager(storage: storage.scoped("session"), timeoutMs: 1_800_000, clock: { now }, observeLifecycle: false)
        }
        let manager = create()
        let first = manager.sessionId

        now += 600_000
        manager.touch() // foreground path
        #expect(manager.sessionId == first)

        now += 1_800_000
        manager.onBackground()
        #expect(manager.sessionId == first)
        #expect(manager.lastActivityMs == now)

        let resumed = create()
        #expect(resumed.sessionId == first)
        #expect(resumed.resumedAtStartup)

        now += 1_800_000
        resumed.touch()
        #expect(resumed.sessionId != first)
    }

    @Test("P04 touch rotates past the timeout, relaunch past it starts new")
    func p04TouchAndRelaunch() {
        var now: Int64 = 1_000_000
        let (storage, _) = isolatedStorage()
        func create() -> SessionManager {
            SessionManager(storage: storage.scoped("session"), timeoutMs: 1_800_000, clock: { now }, observeLifecycle: false)
        }
        let manager = create()
        let first = manager.sessionId

        now += 100_000
        manager.touch()
        #expect(manager.sessionId == first)

        now += 2_000_000
        manager.touch()
        #expect(manager.sessionId != first)

        now += 2_000_000
        let fresh = create()
        #expect(fresh.sessionId != manager.sessionId)
        #expect(!fresh.resumedAtStartup)
    }

    // MARK: - P05 session_id attribution

    @Test("P05 storage key, header and report field carry the live id")
    func p05Attribution() async {
        let (storage, _) = isolatedStorage()
        let session = SessionManager(storage: storage.scoped("session"), timeoutMs: 1_800_000, clock: { 1_000_000 }, observeLifecycle: false)
        let net = MockNetworkClient()
        net.enqueueResponse(statusCode: 200, body: "{}")
        let rep = reporter(session: session, net: net, storage: storage.scoped("reports"))
        await rep.report()?.value
        #expect(sessionId(of: net) == session.sessionId)

        session.reset()
        await rep.report()?.value
        #expect(net.requestCount == 2)
        #expect(sessionId(of: net) == session.sessionId)
    }

    // MARK: - P06 frequency core

    private func policyOf(_ json: [String: Any]) -> FrequencyPolicy? {
        json.isEmpty ? FrequencyPolicy() : FrequencyPolicy.fromJson(json)
    }

    private func stateOf(_ json: [String: Any]?) -> FrequencyState? {
        guard let json else { return nil }
        return FrequencyState(
            total: (json["total"] as? NSNumber)?.intValue ?? 0,
            windowCount: (json["windowCount"] as? NSNumber)?.intValue ?? 0,
            windowAnchorAt: (json["windowAnchorAt"] as? NSNumber)?.int64Value,
            sessionId: json["sessionId"] as? String,
            stoppedAt: (json["stoppedAt"] as? NSNumber)?.int64Value
        )
    }

    private func reasonName(_ reason: FrequencySkipReason?) -> String? {
        switch reason {
        case nil: return nil
        case .maxTotal: return "maxTotal"
        case .window: return "window"
        case .stopped: return "stopped"
        }
    }

    @Test("P06 golden evaluate matrix E01–E21")
    func p06Evaluate() {
        let table = Self.p06()["eval_vectors"] as! [[String: Any]]
        #expect(table.count == 21)
        for v in table {
            let id = v["id"] as! String
            let policy = policyOf(v["policy"] as! [String: Any]) ?? FrequencyPolicy()
            let state = stateOf(v["state"] as? [String: Any])
            let now = (v["now"] as! NSNumber).int64Value
            let sid = v["sessionId"] as? String
            let result = FrequencyEvaluator.evaluate(policy, state, now, sid)
            let expect = v["expect"] as! [String: Any]
            #expect(result.allow == (expect["allow"] as! Bool), "\(id) allow")
            #expect(reasonName(result.reason) == (expect["reason"] as? String), "\(id) reason")
            let again = FrequencyEvaluator.evaluate(policy, stateOf(v["state"] as? [String: Any]), now, sid)
            #expect(again == result, "\(id) deterministic")
        }
    }

    @Test("P06 golden record matrix R01–R06")
    func p06Record() {
        let table = Self.p06()["record_vectors"] as! [[String: Any]]
        #expect(table.count == 6)
        for v in table {
            let id = v["id"] as! String
            let policy = policyOf(v["policy"] as! [String: Any]) ?? FrequencyPolicy()
            let state = stateOf(v["state"] as? [String: Any])
            let now = (v["now"] as! NSNumber).int64Value
            let sid = v["sessionId"] as? String
            let next = id == "R05"
                ? FrequencyEvaluator.recordStop(state, now)
                : FrequencyEvaluator.recordShow(policy, state, now, sid)
            let expect = v["expect"] as! [String: Any]
            #expect(next.total == (expect["total"] as! NSNumber).intValue, "\(id) total")
            #expect(next.windowCount == (expect["windowCount"] as! NSNumber).intValue, "\(id) windowCount")
            #expect(next.windowAnchorAt == (expect["windowAnchorAt"] as? NSNumber)?.int64Value, "\(id) anchor")
            #expect(next.sessionId == (expect["sessionId"] as? String), "\(id) sessionId")
            #expect(next.stoppedAt == (expect["stoppedAt"] as? NSNumber)?.int64Value, "\(id) stoppedAt")
        }
    }

    @Test("P06 cap and policy parse vectors")
    func p06Parse() {
        let parse = Self.p06()["parse_vectors"] as! [String: Any]
        for row in parse["caps"] as! [[String: Any]] {
            let raw = row["raw"]
            let policy = FrequencyPolicy.fromJson(["maxTotal": raw as Any])
            let want = (row["expect"] as? NSNumber)?.intValue
            #expect(policy?.maxTotal == want, "cap(\(String(describing: raw)))")
        }
        for row in parse["policies"] as! [[String: Any]] {
            let id = row["id"] as! String
            if id == "F07" { continue } // blank stopOn: see the gap test below.
            let policy = FrequencyPolicy.fromJson(row["input"] as! [String: Any])
            if row["expect"] == nil || row["expect"] is NSNull {
                #expect(policy == nil, "\(id) uncapped")
            } else {
                let e = row["expect"] as! [String: Any]
                #expect(policy != nil, "\(id) capped")
                #expect(policy?.maxTotal == (e["maxTotal"] as? NSNumber)?.intValue, "\(id) maxTotal")
                if let w = e["maxPerWindow"] as? [String: Any] {
                    #expect(policy?.maxPerWindow?.count == (w["count"] as! NSNumber).intValue)
                    #expect(policy?.maxPerWindow?.window == (w["window"] as! String))
                } else {
                    #expect(policy?.maxPerWindow == nil)
                }
                #expect(policy?.stopOn == (e["stopOn"] as? String), "\(id) stopOn")
            }
        }
        // A padded window name is preserved verbatim and unknown to the window
        // table, so it never caps — same on all three native cores.
        let padded = FrequencyPolicy.fromJson(["maxPerWindow": ["count": 2, "window": " day "]])!
        #expect(padded.maxPerWindow?.window == " day ")
        #expect(FrequencyEvaluator.evaluate(
            padded,
            FrequencyState(total: 9, windowCount: 99, windowAnchorAt: Self.t0),
            Self.t0 + Self.day, "s1").allow)
    }

    @Test("P06 COUNTEREXAMPLE: blank stopOn parses to a constraint on this stack")
    func p06BlankStopOnGap() {
        // Android (`isNotBlank`) and Flutter (`trim().isNotEmpty`) parse
        // `stopOn: '  '` to null (uncapped); this stack's `nonBlankString`
        // does not trim, so it keeps '  ' as a constraint
        // (`.../campaign/json_like_parse.swift:11`). Reported in
        // testkit/contracts/parity/README.md, prod untouched. This assertion
        // locks the actual behaviour: it fails the day prod trims, which is
        // when the vector table must be re-pinned.
        let policy = FrequencyPolicy.fromJson(["stopOn": "  "])
        #expect(policy != nil)
        #expect(policy?.stopOn == "  ")
        // Behavioural consequence at manager level: a stopped state still
        // blocks under this policy, where the twins short-circuit to allow.
    }

    @Test("P06 10k seeded fuzz vs the inline oracle")
    func p06Fuzz() {
        var rng = LCG(seed: 20261201)
        let windows = ["session", "day", "week", "month", "year"]
        for i in 0..<10_000 {
            let maxTotal: Int? = rng.nextBool() ? nil : {
                let v = rng.next(6); return v == 0 ? nil : v
            }()
            var window: FrequencyWindow?
            if rng.nextBool() {
                let count = rng.next(4)
                if count != 0 { window = FrequencyWindow(count: count, window: windows[rng.next(windows.count)]) }
            }
            let stopOn: String? = [nil, "experienceCompleted", "other", nil][rng.next(4)]
            let policy = FrequencyPolicy(maxTotal: maxTotal, maxPerWindow: window, stopOn: stopOn)
            let state: FrequencyState? = rng.nextBool() ? FrequencyState(
                total: rng.next(7),
                windowCount: rng.next(7),
                windowAnchorAt: rng.nextBool() ? nil : (Self.t0 - Int64(rng.next(40)) * Self.day - Int64(rng.next(100_000))),
                sessionId: rng.nextBool() ? nil : "s\(rng.next(3))",
                stoppedAt: rng.next(10) == 0 ? Self.t0 : nil
            ) : nil
            let now = Self.t0 + Int64(rng.next(40)) * Self.day
            let sid: String? = rng.nextBool() ? nil : "s\(rng.next(3))"

            let prod = FrequencyEvaluator.evaluate(policy, state, now, sid)
            #expect(prod == oracleEvaluate(policy, state, now, sid), "fuzz[\(i)] evaluate")

            let prodNext = FrequencyEvaluator.recordShow(policy, state, now, sid)
            #expect(prodNext == oracleRecordShow(policy, state, now, sid), "fuzz[\(i)] recordShow")

            let prodStop = FrequencyEvaluator.recordStop(state, now)
            let prev = state ?? FrequencyState()
            #expect(prodStop == (prev.stoppedAt != nil ? prev : {
                var s = prev; s.stoppedAt = now; return s
            }()), "fuzz[\(i)] recordStop")
        }
    }

    private func oracleEvaluate(_ policy: FrequencyPolicy, _ state: FrequencyState?, _ now: Int64, _ sid: String?) -> FrequencyEvalResult {
        guard let current = state else { return FrequencyEvalResult(true) }
        if current.stoppedAt != nil { return FrequencyEvalResult(false, .stopped) }
        if let max = policy.maxTotal, current.total >= max { return FrequencyEvalResult(false, .maxTotal) }
        if let w = policy.maxPerWindow {
            let expired: Bool
            if w.window == "session" { expired = current.sessionId != sid }
            else if !["day", "week", "month"].contains(w.window) { expired = true }
            else if current.windowAnchorAt == nil { expired = true }
            else { expired = now - current.windowAnchorAt! >= windowMs(w.window) }
            if (expired ? 0 : current.windowCount) >= w.count { return FrequencyEvalResult(false, .window) }
        }
        return FrequencyEvalResult(true)
    }

    private func windowMs(_ window: String) -> Int64 {
        switch window {
        case "day": return Self.day
        case "week": return 7 * Self.day
        case "month": return 30 * Self.day
        default: return 0
        }
    }

    private func oracleRecordShow(_ policy: FrequencyPolicy, _ state: FrequencyState?, _ now: Int64, _ sid: String?) -> FrequencyState {
        let prev = state ?? FrequencyState()
        let w = policy.maxPerWindow
        let fresh: Bool
        if w == nil { fresh = true }
        else if w!.window == "session" { fresh = prev.sessionId != sid }
        else if !["day", "week", "month"].contains(w!.window) { fresh = true }
        else if prev.windowAnchorAt == nil { fresh = true }
        else { fresh = now - prev.windowAnchorAt! >= windowMs(w!.window) }
        let isTimeWindow = w != nil && w!.window != "session"
        let isSessionWindow = w != nil && w!.window == "session"
        var next = prev
        next.total = prev.total + 1
        next.windowCount = fresh ? 1 : prev.windowCount + 1
        if isTimeWindow { next.windowAnchorAt = fresh ? now : prev.windowAnchorAt }
        if isSessionWindow { next.sessionId = sid }
        return next
    }

    @Test("P06 manager gate honours hasConstraint and session windows follow rotation")
    func p06Manager() {
        let (storage, _) = isolatedStorage()
        let manager = FrequencyManager(storage: storage.scoped("freq"), sessionIdProvider: { "s1" }, clock: { Self.t0 })
        #expect(manager.isAllowed(campaignKey: "empty", policy: nil))
        // The manager short-circuits uncapped policies even with stopped state (E21).
        #expect(manager.blockReason(campaignKey: "empty", policy: nil) == nil)

        var session: String? = "s1"
        let manager2 = FrequencyManager(storage: storage.scoped("freq2"), sessionIdProvider: { session }, clock: { Self.t0 })
        let policy = FrequencyPolicy(maxPerWindow: FrequencyWindow(count: 1, window: "session"))
        #expect(manager2.isAllowed(campaignKey: "sess", policy: policy))
        manager2.recordShow("sess", policy)
        #expect(!manager2.isAllowed(campaignKey: "sess", policy: policy))
        session = "s2"
        #expect(manager2.isAllowed(campaignKey: "sess", policy: policy))
    }

    // MARK: - P07 inline exempt

    private final class FakeSurfaces {
        var current: [SurfaceOccupant] = []
        var started: [CampaignRequest] = []
        func start(_ request: CampaignRequest) -> RoutingVerdict {
            started.append(request)
            return .accepted(payload: request.payload, kind: .modal)
        }
    }

    private func router(_ surfaces: FakeSurfaces, suppressed: Bool) -> CampaignRouter {
        CampaignRouter(
            occupants: { surfaces.current },
            supersede: { _, _, _ in },
            start: surfaces.start,
            currentScreen: { "Home" },
            capReason: { _ in nil },
            campaignsSuppressed: { suppressed })
    }

    private func parityRequest(_ json: [String: Any], metadata: [String: String] = [:]) throws -> CampaignRequest {
        let campaign = try #require(try CampaignModel.fromJson(json))
        return CampaignRequest(
            driver: CepDriver(pluginId: "p"), campaign: campaign,
            payload: CEPTriggerPayload(cepCampaignId: "cep-\(campaign.campaignKey)", campaignKey: campaign.campaignKey, cepMetadata: metadata))
    }

    private func dropReason(_ verdict: RoutingVerdict) -> DropReason? {
        if case .dropped(let reason, _, _, _, _) = verdict { return reason }
        return nil
    }

    @Test("P07 suppressed overlays drop, inline passes, through the real router")
    func p07InlineExempt() throws {
        for key in ["nudge", "guide", "survey"] {
            let json: [String: Any] = key == "nudge" ? nudgeJson("k-\(key)") : key == "guide" ? guideJson("k-\(key)") : surveyJson("k-\(key)")
            let surfaces = FakeSurfaces()
            let verdict = router(surfaces, suppressed: true).route(try parityRequest(json))
            #expect(dropReason(verdict) == .hostSuppressed, "suppressed \(key) drops")
            #expect(surfaces.started.isEmpty)
        }
        for key in ["nudge", "guide", "survey"] {
            let json: [String: Any] = key == "nudge" ? nudgeJson("k-\(key)") : key == "guide" ? guideJson("k-\(key)") : surveyJson("k-\(key)")
            let surfaces = FakeSurfaces()
            let verdict = router(surfaces, suppressed: false).route(try parityRequest(json))
            if let reason = dropReason(verdict) {
                #expect(reason != .hostSuppressed, "unsuppressed \(key) must not drop suppressed")
            }
        }
        for suppressed in [true, false] {
            let surfaces = FakeSurfaces()
            let verdict = router(surfaces, suppressed: suppressed).route(try parityRequest(inlineJson("home_banner")))
            #expect(verdict.isAccepted, "inline suppressed=\(suppressed) passes")
        }
        // Channel mismatch keeps invalid_config even while suppressed: the
        // template gate precedes suppression (same on all stacks).
        let surfaces = FakeSurfaces()
        let bad = router(surfaces, suppressed: true).route(
            try parityRequest(inlineJson("home_banner"), metadata: ["templateName": "DigiaTemplate"]))
        #expect(dropReason(bad) == .invalidConfig)
        #expect(surfaces.started.isEmpty)
    }

    // MARK: - P08/P09 wire contracts

    @Test("P08 DropReason pins all 25 values including host_modal_open")
    func p08DropReasons() {
        #expect(DropReason.notInitialized.value == "not_initialized")
        #expect(DropReason.notReady.value == "not_ready")
        #expect(DropReason.initializationFailed.value == "initialization_failed")
        #expect(DropReason.unknownCampaignKey.value == "unknown_campaign_key")
        #expect(DropReason.invalidConfig.value == "invalid_config")
        #expect(DropReason.anchorNotRegistered.value == "anchor_not_registered")
        #expect(DropReason.frequencyCapped.value == "frequency_capped")
        #expect(DropReason.screenNotTargeted.value == "screen_not_targeted")
        #expect(DropReason.surfaceBusy.value == "surface_busy")
        #expect(DropReason.superseded.value == "superseded")
        #expect(DropReason.hostSuppressed.value == "host_suppressed")
        #expect(DropReason.hostNotMounted.value == "host_not_mounted")
        #expect(DropReason.hostModalOpen.value == "host_modal_open")
        #expect(DropReason.timeout.value == "timeout")
        #expect(DropReason.cancelled.value == "cancelled")
        #expect(DropReason.pluginDetached.value == "plugin_detached")
        #expect(DropReason.pendingExpired.value == "pending_expired")
        #expect(DropReason.digiaManaged.value == "digia_managed")
        #expect(DropReason.userNotVerified.value == "user_not_verified")
        #expect(DropReason.campaignNotLive.value == "campaign_not_live")
        #expect(DropReason.notInAudience.value == "not_in_audience")
        #expect(DropReason.budgetExhausted.value == "budget_exhausted")
        #expect(DropReason.chanceExpired.value == "chance_expired")
        #expect(DropReason.notEligible.value == "user_held_out")
        #expect(DropReason.error.value == "error")
        #expect(DropReason.allCases.count == 25)
    }

    @Test("P09 DismissReason pins all 11 values, byte-identical")
    func p09DismissReasons() {
        #expect(DismissReason.userClose.value == "user_close")
        #expect(DismissReason.scrimTap.value == "scrim_tap")
        #expect(DismissReason.backGesture.value == "back_gesture")
        #expect(DismissReason.ctaAction.value == "cta_action")
        #expect(DismissReason.autoTimeout.value == "auto_timeout")
        #expect(DismissReason.screenExit.value == "screen_exit")
        #expect(DismissReason.targetLost.value == "target_lost")
        #expect(DismissReason.superseded.value == "superseded")
        #expect(DismissReason.completed.value == "completed")
        #expect(DismissReason.cancelled.value == "cancelled")
        #expect(DismissReason.pluginDetached.value == "plugin_detached")
        #expect(DismissReason.allCases.count == 11)
    }

    // MARK: - P10 target_lost

    @Test("P10 both cells of the decision table settle with the vector reason")
    func p10TargetLost() {
        // The anchor-loss *decision* (screen unchanged → target_lost, screen
        // changed → screen_exit) executes in SDKInstance
        // (`dismissGuideForRemovedAnchor`) and is covered end-to-end by
        // GuideCampaignBehaviourTests and DigiaAnchorTests. This adapter pins
        // the terminal wire each cell must settle with — the cross-stack
        // contract.
        #expect(PresentationOutcome.dismissed(reason: .targetLost, completed: false).reasonValue == "target_lost")
        #expect(PresentationOutcome.dismissed(reason: .screenExit, completed: false).reasonValue == "screen_exit")
    }
}

/// Deterministic PRNG (LCG) so the fuzz run is identical on every machine.
private struct LCG {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next(_ n: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(max(n, 1)))
    }
    mutating func nextBool() -> Bool { next(2) == 0 }
}

// Hermetic fallback for the shared vectors (testkit/contracts/parity/
// parity_vectors_p01_p10.json is the source of truth; kept in sync).
private let embeddedP06 = """
{"boundary_ms":{"day":86400000,"month":2592000000,"week":604800000},"eval_vectors":[{"expect":{"allow":true},"id":"E01","now":1700000000000,"policy":{"maxTotal":3},"sessionId":"s1","state":null},{"expect":{"allow":false,"reason":"stopped"},"id":"E02","now":1700000000000,"policy":{"maxTotal":5},"sessionId":"s1","state":{"stoppedAt":1700000000000,"total":0,"windowCount":0}},{"expect":{"allow":false,"reason":"stopped"},"id":"E03","now":1700000000000,"policy":{"maxTotal":2},"sessionId":"s1","state":{"stoppedAt":1700000000000,"total":9,"windowCount":9}},{"expect":{"allow":true},"id":"E04","now":1700000000000,"policy":{"maxTotal":3},"sessionId":"s1","state":{"total":2,"windowCount":2}},{"expect":{"allow":false,"reason":"maxTotal"},"id":"E05","now":1700000000000,"policy":{"maxTotal":3},"sessionId":"s1","state":{"total":3,"windowCount":1}},{"expect":{"allow":false,"reason":"maxTotal"},"id":"E06","now":1700000000000,"policy":{"maxTotal":3},"sessionId":"s1","state":{"total":10,"windowCount":0}},{"expect":{"allow":true},"id":"E07","now":1700000000000,"policy":{"maxPerWindow":{"count":2,"window":"session"}},"sessionId":"s1","state":{"sessionId":"s1","total":1,"windowCount":1}},{"expect":{"allow":false,"reason":"window"},"id":"E08","now":1700000000000,"policy":{"maxPerWindow":{"count":2,"window":"session"}},"sessionId":"s1","state":{"sessionId":"s1","total":2,"windowCount":2}},{"expect":{"allow":true},"id":"E09","now":1700000000000,"policy":{"maxPerWindow":{"count":2,"window":"session"}},"sessionId":"s2","state":{"sessionId":"s1","total":5,"windowCount":9}},{"expect":{"allow":false,"reason":"window"},"id":"E10","note":"null == null: not expired, cap applies (analytics-off path)","now":1700000000000,"policy":{"maxPerWindow":{"count":1,"window":"session"}},"sessionId":null,"state":{"sessionId":null,"total":1,"windowCount":1}},{"expect":{"allow":true},"id":"E11","now":1700003600000,"policy":{"maxPerWindow":{"count":2,"window":"day"}},"sessionId":"s1","state":{"total":1,"windowAnchorAt":1700000000000,"windowCount":1}},{"expect":{"allow":false,"reason":"window"},"id":"E12","now":1700003600000,"policy":{"maxPerWindow":{"count":2,"window":"day"}},"sessionId":"s1","state":{"total":2,"windowAnchorAt":1700000000000,"windowCount":2}},{"expect":{"allow":true},"id":"E13","note":"now - anchor >= ms is expired","now":1700086400000,"policy":{"maxPerWindow":{"count":2,"window":"day"}},"sessionId":"s1","state":{"total":2,"windowAnchorAt":1700000000000,"windowCount":2}},{"expect":{"allow":false,"reason":"window"},"id":"E14","now":1700086399999,"policy":{"maxPerWindow":{"count":2,"window":"day"}},"sessionId":"s1","state":{"total":2,"windowAnchorAt":1700000000000,"windowCount":2}},{"expect":{"allow":true},"id":"E15","now":1700604800000,"policy":{"maxPerWindow":{"count":1,"window":"week"}},"sessionId":"s1","state":{"total":1,"windowAnchorAt":1700000000000,"windowCount":1}},{"expect":{"allow":true},"id":"E16","now":1702592000000,"policy":{"maxPerWindow":{"count":1,"window":"month"}},"sessionId":"s1","state":{"total":1,"windowAnchorAt":1700000000000,"windowCount":1}},{"expect":{"allow":true},"id":"E17","note":"unknown window names can never be enforced: always expired","now":1700000000000,"policy":{"maxPerWindow":{"count":2,"window":"year"}},"sessionId":"s1","state":{"total":9,"windowAnchorAt":1700000000000,"windowCount":99}},{"expect":{"allow":true},"id":"E18","note":"missing anchor: always expired","now":1700003600000,"policy":{"maxPerWindow":{"count":2,"window":"day"}},"sessionId":"s1","state":{"total":5,"windowAnchorAt":null,"windowCount":5}},{"expect":{"allow":false,"reason":"maxTotal"},"id":"E19","note":"precedence: stopped > maxTotal > window","now":1700000000000,"policy":{"maxPerWindow":{"count":2,"window":"session"},"maxTotal":3},"sessionId":"s1","state":{"sessionId":"s1","total":3,"windowCount":2}},{"expect":{"allow":true},"id":"E20","note":"evaluator level; managers additionally short-circuit on hasConstraint","now":1700000000000,"policy":{},"sessionId":"s1","state":{"total":5,"windowCount":5}},{"expect":{"allow":false,"reason":"stopped"},"id":"E21","note":"evaluator level: a stopped state blocks even an empty policy; managers short-circuit first","now":1700000000000,"policy":{},"sessionId":"s1","state":{"stoppedAt":1700000000000,"total":1,"windowCount":1}}],"parse_vectors":{"cap_rule":"A cap is a whole number >= 1 and <= 2147483647, as a number or numeric string (' 2 ', '3.0'); zero, negatives, fractions, booleans, junk and overflow all mean no cap. Same rule on every stack.","caps":[{"expect":3,"raw":3},{"expect":2,"raw":" 2 "},{"expect":3,"raw":"3.0"},{"expect":3,"raw":"3.00"},{"expect":7,"raw":"007"},{"expect":2147483647,"raw":2147483647},{"expect":null,"raw":0},{"expect":null,"raw":"0"},{"expect":null,"raw":-1},{"expect":null,"raw":1.5},{"expect":null,"raw":"2.5"},{"expect":null,"raw":true},{"expect":null,"raw":"abc"},{"expect":null,"raw":""},{"expect":null,"raw":"  "},{"expect":null,"raw":2147483648},{"expect":null,"raw":null}],"policies":[{"expect":null,"id":"F01","input":{}},{"expect":null,"id":"F02","input":{"max_total":3}},{"expect":{"maxTotal":3},"id":"F03","input":{"maxTotal":3}},{"expect":{"maxPerWindow":{"count":2,"window":"day"}},"id":"F04","input":{"maxPerWindow":{"count":2,"window":"day"}}},{"expect":null,"id":"F05","input":{"maxPerWindow":{"count":0,"window":"day"}}},{"expect":{"stopOn":"experienceCompleted"},"id":"F06","input":{"stopOn":"experienceCompleted"}},{"expect":null,"id":"F07","input":{"stopOn":"  "},"known_gap":"ios keeps '  ' as a constraint (nonBlankString does not trim); android/flutter parse null"},{"expect":{"maxPerWindow":{"count":2,"window":" day "}},"id":"F08","input":{"maxPerWindow":{"count":2,"window":" day "}},"note":"raw name preserved on all stacks; unknown to the window table so never caps (eval allows)"}]},"record_vectors":[{"expect":{"sessionId":null,"total":5,"windowAnchorAt":1700172800000,"windowCount":1},"id":"R01","now":1700172800000,"policy":{"maxPerWindow":{"count":2,"window":"day"}},"sessionId":"s1","state":{"total":4,"windowAnchorAt":1700000000000,"windowCount":4}},{"expect":{"sessionId":null,"total":5,"windowAnchorAt":1700000000000,"windowCount":5},"id":"R02","now":1700003600000,"policy":{"maxPerWindow":{"count":2,"window":"day"}},"sessionId":"s1","state":{"total":4,"windowAnchorAt":1700000000000,"windowCount":4}},{"expect":{"sessionId":"s2","total":3,"windowAnchorAt":null,"windowCount":1},"id":"R03","now":1700000000000,"policy":{"maxPerWindow":{"count":1,"window":"session"}},"sessionId":"s2","state":{"sessionId":"s1","total":2,"windowCount":2}},{"expect":{"sessionId":"s1","total":3,"windowAnchorAt":null,"windowCount":3},"id":"R04","now":1700000000000,"policy":{"maxPerWindow":{"count":1,"window":"session"}},"sessionId":"s1","state":{"sessionId":"s1","total":2,"windowCount":2}},{"expect":{"sessionId":null,"stoppedAt":1699999999999,"total":1,"windowAnchorAt":null,"windowCount":1},"expect_first_wins":true,"id":"R05","note":"recordStop is idempotent: the first stop timestamp wins","now":1700000000000,"policy":{"stopOn":"experienceCompleted"},"state":{"stoppedAt":1699999999999,"total":1,"windowCount":1}},{"expect":{"sessionId":null,"total":1,"windowAnchorAt":1700000000000,"windowCount":1},"id":"R06","now":1700000000000,"policy":{"maxPerWindow":{"count":5,"window":"day"}},"sessionId":"s1","state":null}],"stop_rule":"recordCompleted applies the permanent stop only for stopOn == 'experienceCompleted'; idempotent."}
"""
