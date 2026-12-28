import Foundation

/// One health event, already projected to exactly what may leave the device.
///
/// Fully `Sendable` by construction — every field is a `String`, an optional
/// `String`, or a `[String: String]` — so it can cross from whatever thread
/// ``DigiaLogger`` dispatched on into the `@MainActor`-isolated analytics
/// pipeline without a raw `[String: Any]` ever crossing that boundary.
struct HealthEventPayload: Sendable {
    /// The dashboard-authored key, when the record named a campaign. Never an
    /// id — see ``TimelineRecord/campaignKey``.
    let campaignKey: String?

    /// The allowlisted reason's pinned wire string.
    let reason: String

    /// The stage's pinned wire string, when the record carried one.
    let stage: String?

    /// The per-reason projection from ``HealthReasons/detailKeys``, or `nil`
    /// when the reason carries none.
    let detail: [String: String]?

    /// `variable_type_mismatch` only: `{name, expected, sample}` per variable
    /// whose CEP value did not fit its declared type, sent as
    /// `detail.mismatches`.
    var mismatches: [[String: String]]? = nil

    /// `"debug"` or `"release"`, stamped once at ``HealthSink/activate(_:)``.
    let buildMode: String
}

/// What a health event is handed to. Injected so this file never imports
/// `AnalyticsService` — the same cycle ``ConsoleSink`` avoids by taking its
/// severity predicate rather than reaching for the logger.
typealias HealthReporter = @Sendable (HealthEventPayload) -> Void

/// Sink #4: fleet health telemetry, for Digia.
///
/// The third audience. The host developer has the console, the campaign
/// creator has the on-device timeline and the live-test dashboard, and until
/// now nobody could answer *"which campaigns are silently failing in the
/// fleet, and why?"* — the failures it exists for are contract violations
/// between dashboard-published content and a shipped SDK, happening
/// unattended where the only party who can act is on our side of the wire.
///
/// **Not a log uplink.** No free text ever leaves the device, and that is
/// structural rather than a rule to remember: ``emit(_:)`` serialises an
/// explicit field list, never reads `TimelineRecord/message`, and copies only
/// the `extras` keys ``HealthReasons/detailKeys`` names for that reason. There
/// is no code path that carries a free-text value to the wire, so none can be
/// taken by accident.
///
/// **No new transport.** A health event is an ordinary first-party analytics
/// event with `event_name: 'sdk_health'`, riding the existing envelope,
/// batching, retry and identity. Transport code is exactly the code the
/// release chain says not to ship twice.
///
/// Four brakes, because fleet scale multiplies everything — one malformed
/// campaign × every session × every user of every app carrying it:
///
/// | Brake | Where |
/// |---|---|
/// | The allowlist | ``HealthReasons/reasons`` — a closed, central list |
/// | Dedup | first occurrence per key per app session |
/// | Session cap | server-configurable, ``defaultSessionCap`` absent |
/// | The kill switch | ``applyConfig(enabled:sessionCap:)`` deregisters the sink outright |
///
/// It is **not** in ``DigiaLogger``'s static registry. The other sinks are
/// always present; this one registers when `initialize()` starts, in a pending
/// mode that queues events (``beginPending()``), sends them once the analytics
/// pipeline it sends through is up (``activate(_:)``), and unregisters entirely
/// when the server says stop — zero work, not zero sends.
///
/// Every mutable field is behind one lock: records reach ``accepts(_:)`` and
/// ``emit(_:)`` from wherever ``DigiaLogger`` dispatched — the main actor, a
/// `URLSession` callback, a watchdog task — the same "called from anywhere"
/// contract ``ScreenSink`` documents.
final class HealthSink: DiagnosticSink, @unchecked Sendable {
    /// The one instance the SDK wires up. A singleton for the same reason
    /// `ScreenSink.shared` is: records come from everywhere and the counters
    /// are per app session.
    static let shared = HealthSink()

    /// A fresh instance exists so a test can exercise the allowlist, dedup and
    /// cap without racing every other suite's records through the singleton.
    init() {}

    /// The event name on the existing analytics envelope.
    static let eventName = "sdk_health"

    /// Events per app session when the server names no cap.
    ///
    /// The server's value rides the SDK config; a session with neither a cached
    /// nor a fetched one runs on this.
    static let defaultSessionCap = 20

    private let lock = NSLock()
    private var seen: Set<String> = []
    private var cap = HealthSink.defaultSessionCap
    private var sent = 0
    private var report: HealthReporter?
    private var registered = false
    private var buildMode = "release"
    /// Events accepted in pending mode, before ``activate(_:)`` supplied a
    /// reporter (SP10). Bounded by the session cap: every queued event counts
    /// toward `sent`.
    private var queued: [HealthEventPayload] = []
    /// Set by the kill switch. Holds until a later config turns the sink back on.
    private var killed = false

    /// True while a live test parses or routes: a PM's test is not fleet health.
    @TaskLocal static var muted = false

    /// Whether the sink is currently in ``DigiaLogger``'s registry.
    var isRegistered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return registered
    }

    /// Whether an event emitted now goes to the pipeline, rather than waiting in memory or nowhere.
    var isSending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return registered && report != nil && !killed
    }

    /// How many events this app session has sent. Diagnostic; the cap is
    /// enforced in ``accepts(_:)``.
    var sentCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sent
    }

    /// Registers the sink in pending mode, with no reporter yet (SP10).
    ///
    /// Called at the start of `initialize()`. Records that pass the same
    /// allowlist, dedup and cap checks are queued until ``activate(_:)`` sends
    /// them; if it never runs, they are discarded with the process.
    func beginPending() {
        var shouldRegister = false
        lock.lock()
        if !registered, !killed {
            markRegistered()
            shouldRegister = true
        }
        lock.unlock()
        if shouldRegister {
            DigiaLogger.registerSink(self)
        }
    }

    /// Registers the sink and sends anything queued, once, in order.
    /// Call after ``applyConfig(enabled:sessionCap:)``, so the kill switch is read first.
    /// Under the kill switch the reporter is kept but nothing registers or sends.
    func activate(_ report: @escaping HealthReporter) {
        var shouldRegister = false
        lock.lock()
        self.report = report
        guard !killed else {
            lock.unlock()
            return
        }
        if !registered {
            markRegistered()
            shouldRegister = true
        }
        let pending = queued
        queued.removeAll()
        lock.unlock()
        if shouldRegister {
            DigiaLogger.registerSink(self)
        }
        for payload in pending {
            report(payload)
        }
    }

    /// Applies the SDK config's switch and cap, in either direction. `nil` leaves a field alone.
    /// Off deregisters the sink and drops its queue; on after off registers it again.
    func applyConfig(enabled: Bool?, sessionCap: Int?) {
        var shouldDeactivate = false
        var shouldRegister = false
        lock.lock()
        if let sessionCap, sessionCap >= 0 { cap = sessionCap }
        if enabled == false {
            killed = true
            shouldDeactivate = true
        } else if enabled == true, killed {
            killed = false
            if report != nil, !registered {
                markRegistered()
                shouldRegister = true
            }
        }
        lock.unlock()
        if shouldDeactivate { deactivate() }
        if shouldRegister { DigiaLogger.registerSink(self) }
    }

    /// Call with the lock held.
    private func markRegistered() {
        registered = true
        buildMode = DigiaDebugDetection.isDebugBuild() ? "debug" : "release"
    }

    /// Unregisters the sink and discards anything queued.
    func deactivate() {
        lock.lock()
        queued.removeAll()
        guard registered else {
            lock.unlock()
            return
        }
        registered = false
        lock.unlock()
        DigiaLogger.unregisterSink(self)
    }

    /// Clears every counter and unregisters. Tests only — nothing in the SDK's
    /// own paths resets a session's dedup state.
    func resetForTest() {
        deactivate()
        lock.lock()
        seen.removeAll()
        sent = 0
        cap = Self.defaultSessionCap
        report = nil
        queued.removeAll()
        killed = false
        buildMode = "release"
        lock.unlock()
    }

    /// Pure, per spec: it decides, it does not remember. The seen-set is
    /// written in ``emit(_:)``, so an ``accepts(_:)`` that nobody acts on
    /// cannot silently consume a reason's one allowed report.
    func accepts(_ record: TimelineRecord) -> Bool {
        guard let reason = record.reason else { return false }
        let wire = reason.wire
        guard HealthReasons.reasons.contains(wire) else { return false }
        guard record.extras[HealthReasons.liveTestBlockerKey] != "true", !Self.muted else { return false }
        // A surface_busy with no blocker can't say who blocked it (§2.5), and a
        // same-campaign redelivery carries none on purpose (D4). As Flutter and
        // Android.
        if wire == "surface_busy",
           (record.extras["blocking_campaign_key"] ?? "").isEmpty { return false }
        // Only the organic acceptance watchdog stamps `surface_kind`, and only
        // when the app stayed in the foreground (R3-06, R4-D3). As Flutter.
        if wire == "timeout", (record.extras["surface_kind"] ?? "").isEmpty { return false }
        // Only a plugin buffer stamps `cep`; a routing supersede or a replaced display is normal.
        if wire == "superseded", (record.extras["cep"] ?? "").isEmpty { return false }
        // Only a classified config fault stamps `cause`. As Flutter.
        if wire == "invalid_config", (record.extras["cause"] ?? "").isEmpty { return false }
        lock.lock()
        defer { lock.unlock() }
        guard sent < cap else { return false }
        return !seen.contains(dedupKey(record, wire))
    }

    func emit(_ record: TimelineRecord) {
        // Unreachable through `DigiaLogger`, which calls `accepts` first.
        // Kept because a sink that relies on its caller's ordering is one
        // refactor away from a null dereference on a render path.
        guard let reason = record.reason else { return }
        let wire = reason.wire
        let detail = projectedDetail(record, wire)

        lock.lock()
        // Checked again under the lock: two threads can both pass `accepts`.
        guard sent < cap, seen.insert(dedupKey(record, wire)).inserted else {
            lock.unlock()
            return
        }
        sent += 1
        let payload = HealthEventPayload(
            campaignKey: record.campaignKey,
            reason: wire,
            stage: record.stage?.wire,
            detail: detail.isEmpty ? nil : detail,
            buildMode: buildMode
        )
        let reporter = report
        // Pending mode (SP10): no reporter yet, so hold it for `activate`.
        if reporter == nil { queued.append(payload) }
        lock.unlock()

        reporter?(payload)
    }

    /// Reports `variable_type_mismatch`: a CEP value that did not fit its
    /// declared variable type, `mismatches` being `{name, expected, sample}`
    /// entries already capped by the caller.
    ///
    /// Not routed through ``emit(_:)``: its detail is structured, and `sample`
    /// is a raw CEP value, which ``HealthReasons/detailKeys`` otherwise never
    /// lets out. Same brakes as every health event; dedup is per campaign and
    /// variable set, so a different variable failing later sends a new event.
    func reportVariableTypeMismatch(campaignKey: String, mismatches: [[String: String]]) {
        guard !Self.muted else { return }
        let key = "variable_type_mismatch|\(campaignKey)|"
            + mismatches.map { $0["name"] ?? "" }.sorted().joined(separator: ",")
        lock.lock()
        guard registered, !killed, sent < cap, seen.insert(key).inserted else {
            lock.unlock()
            return
        }
        sent += 1
        let payload = HealthEventPayload(
            campaignKey: campaignKey,
            reason: "variable_type_mismatch",
            stage: "render",
            detail: nil,
            mismatches: mismatches,
            buildMode: buildMode
        )
        let reporter = report
        if reporter == nil { queued.append(payload) }
        lock.unlock()

        reporter?(payload)
    }

    /// The per-reason projection: only the keys ``HealthReasons/detailKeys``
    /// names, and a key absent from the record is absent here rather than
    /// null.
    private func projectedDetail(_ record: TimelineRecord, _ wire: String) -> [String: String] {
        guard let allowed = HealthReasons.detailKeys[wire], !allowed.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for key in allowed {
            if let value = record.extras[key] { result[key] = value }
        }
        return result
    }

    /// First occurrence per key per app session. `|` is a safe separator:
    /// every part is a symbol, an id or a dashboard-authored key.
    private func dedupKey(_ record: TimelineRecord, _ wire: String) -> String {
        let campaignless = HealthReasons.campaignlessReasons.contains(wire)
        let extraKeys = HealthReasons.dedupExtraKeys[wire] ?? []
        if campaignless, extraKeys.isEmpty { return wire }
        var key = "\(wire)|\(campaignless ? "" : (record.campaignKey ?? ""))"
        for extraKey in extraKeys {
            key += "|\(record.extras[extraKey] ?? "")"
        }
        return key
    }
}
