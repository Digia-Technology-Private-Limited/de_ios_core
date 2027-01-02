import Foundation

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

/// One typed skin→native message the presentation handles. `log` and
/// `haptics` never get a reply, even with an id; `ready` never reaches
/// here — the bridge answers nothing for it; the first one fires the init
/// flow. `action.*` carries an optional id: answered with `result {ok:true}`
/// when present, silent otherwise.
enum GameBridgeRequest {
    case http(id: String, method: String, path: String, body: [String: Any]?)
    case log(id: String?, level: String, message: String)
    case haptics(id: String?, style: GameHapticStyle)
    case storageGet(id: String, key: String)
    case storageSet(id: String, key: String, value: String)
    case storageRemove(id: String?, key: String)
    case actionSteps(id: String?, actions: [EngageAction])
    case actionClose(id: String?, reason: String?)
    case motionSubscribe(id: String, sensors: [String], hz: Double)
    case motionUnsubscribe(id: String, sensors: [String])
}

/// Owns the bridge intake: the `{id?, type, payload}` envelope, the ready
/// handshake, the ready timeout, and close. Typed requests go to `onRequest`;
/// replies and pushes go out through `onSend` as `window.DigiaBridge.__receive`
/// scripts. Anything else is dropped and logged, never thrown — malformed
/// input on a render path must degrade, per the workspace guidelines.
///
/// Unknown `type` with an `id` answers `error unsupported`; unknown without an
/// id is ignored + logged. A request-shaped message the bridge cannot answer
/// (no usable id) is dropped.
@MainActor
final class GameBridge: GameBridgeProtocol {
    /// The SDK's bridge version, sent in `init`. A skin declaring a higher
    /// version is refused by the presentation.
    nonisolated static let bridgeVersion = 2
    /// Seconds from the page commit to `ready` before the container closes quietly.
    nonisolated static let readyTimeoutSeconds = 5.0
    /// Seconds from load start to the page commit before the container closes
    /// quietly. Its own budget, so a slow engine start on a cheap phone does
    /// not eat the skin's 5 s.
    nonisolated static let loadTimeoutSeconds = 15.0
    /// Bound for one skin `http` call the game waits on (`state`, `play`,
    /// `getRewards`): `http` already answers `error timeout` at 20 s
    /// (`timeoutSeconds`), so a call still pending here means the native stack
    /// hung and will never answer. 30 s = the 20 s http timeout plus headroom
    /// for timer slop on low-end devices and a full skin busy-retry cycle, so
    /// a healthy-but-slow call is always answered first. Same value on Android
    /// (`GAME_HTTP_WATCHDOG_MS`); the stuck game closes instead of freezing.
    nonisolated static let httpWatchdogSeconds: TimeInterval = 30.0
    /// Skin messages above this many UTF-8 bytes are dropped, never parsed. Fits a
    /// full 16 KB `storage` value or `http` body plus its envelope. The static is
    /// the default; the SDK passes its configured `bridgeMessageMaxBytes` per session.
    nonisolated static let maxMessageBytes = 64 * 1024

    /// The configured intake cap for this session (see `init`).
    private(set) var messageMaxBytes: Int

    /// How often an open game re-collects device facts so thermal, power-save
    /// and reduced-motion changes push without a viewport change (B21). Pushes
    /// fire only when the pushed subset changed, so the tick is one cheap
    /// collect. Mirrors Android's `DEVICE_FACTS_POLL_MS`.
    nonisolated static let deviceFactsPollSeconds: TimeInterval = 5.0

    /// Canvas step types the bridge accepts. Anything else answers `unsupported`.
    nonisolated static let KNOWN_STEP_TYPES: Set<String> = [
        "Action.openUrl", "open_url", "deep_link",
        "Action.copyToClipBoard", "copy",
        "Action.share", "share",
        "Action.customKV",
        "Action.requestReview", "requestReview", "request_review",
        "Action.dismiss", "dismiss", "hide",
        "Action.hideBottomSheet", "Action.hideInline", "Action.dismissDialog",
        "Action.next", "next",
        "Action.previous", "previous", "back", "prev",
        "Action.showStory", "Action.openGame",
    ]

    enum State: Equatable {
        case loading
        case idle
        case closed
    }

    private(set) var state: State = .loading
    /// Set once per session by the first dropped message.
    private(set) var dropNoted = false

    /// Fires once, when `ready` moves `loading` → `idle`, with the skin's
    /// declared bridge version. A version above ``GameBridge/bridgeVersion``
    /// is refused by the presentation.
    var onReady: (@MainActor (Int) -> Void)?
    /// Fires on every `ready` past the first, with the declared version: the
    /// same init is re-sent.
    var onRepeatedReady: (@MainActor (Int) -> Void)?
    /// Fires once, when the first message is dropped, with the reason
    /// (`oversize`, `malformed` or `unknown`) and the request type when one
    /// was read. The presentation reports it as `game_bridge_dropped`.
    var onDropped: (@MainActor (String, String?) -> Void)?
    /// Fires once, when the session reaches `closed` via close or teardown.
    /// Timeout close fires `onFailed` instead — never both.
    var onClosed: (@MainActor () -> Void)?
    /// Fires once, when the session closes as a failure.
    var onFailed: (@MainActor (GameFailureReason) -> Void)?
    /// One parsed request per skin message the bridge accepts.
    var onRequest: (@MainActor (GameBridgeRequest) -> Void)?
    /// One full `window.DigiaBridge.__receive(...)` script per reply or push.
    /// The presentation evaluates it on the main actor.
    var onSend: (@MainActor (String) -> Void)?

    /// Message types the intake accepts by `type`. Anything else is unknown.
    private static let knownTypes: Set<String> = [
        "ready", "http", "log", "haptics",
        "motion", "storage", "action",
    ]

    /// Creates a bridge capped at `messageMaxBytes` UTF-8 bytes per intake
    /// message; the SDK passes its configured `bridgeMessageMaxBytes`.
    init(messageMaxBytes: Int = GameBridge.maxMessageBytes) {
        self.messageMaxBytes = messageMaxBytes
    }

    /// (Re)enters `loading`. Returns a generation token so the one-shot ready
    /// timer fires only for the load that armed it.
    private var generation = 0
    /// Ids of requests still owed an answer. On close each gets error
    /// `closed`, so a skin awaiting a reply never hangs (MSG-2).
    private var pendingIds = Set<String>()

    func beginLoading() -> Int {
        state = .loading
        generation += 1
        return generation
    }

    /// Invalidates the armed ready timer (the app left the foreground).
    func cancelReadyTimer() {
        generation += 1
    }

    /// The entry point for `digia.postMessage`. Never throws: a bad message is
    /// a drop and a log, never a crash on a render path.
    func receive(_ body: Any?) {
        guard state != .closed else { return }
        guard let text = body as? String,
              text.utf8.count <= messageMaxBytes,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            let reason: String = {
                guard let text = body as? String else { return "malformed" }
                return text.utf8.count > messageMaxBytes ? "oversize" : "malformed"
            }()
            recordDrop(reason: reason)
            return
        }
        let id = Self.scalarString(object["id"])
        guard let type = Self.scalarString(object["type"]) else {
            // No route exists, but a request still gets its exactly-once answer.
            // Without an id there is no type to report: an unroutable drop.
            if let id { fail(id: id, code: .badRequest, message: "message has no type") }
            else { recordDrop(reason: "unknown") }
            return
        }
        guard Self.knownTypes.contains(type) else {
            if let id { fail(id: id, code: .unsupported, message: "unknown type \(type)") }
            else {
                log.d("Game bridge message ignored (unknown type \(type))")
                recordDrop(reason: "unknown", type: type)
            }
            return
        }
        // Notifications and `ready` are never answered, so never owed one.
        if let id, !["ready", "log", "haptics"].contains(type) { pendingIds.insert(id) }
        let payload = object["payload"] as? [String: Any] ?? [:]
        if type == "action" {
            handleAction(id: id, payload: payload)
            return
        }
        if type == "motion" {
            handleMotion(id: id, payload: payload)
            return
        }
        if type == "storage" {
            handleStorage(id: id, payload: payload)
            return
        }
        if type == "ready" {
            let version = (payload["bridgeVersion"] as? NSNumber)?.intValue ?? Self.bridgeVersion
            if state == .loading {
                state = .idle
                onReady?(version)
            } else {
                onRepeatedReady?(version)
            }
            // No reply is ever sent for `ready`, even when it carries an id.
            return
        }
        if type == "log" || type == "haptics" {
            handleNotification(type: type, id: id, payload: payload)
            return
        }
        guard let request = Self.parse(type: type, id: id, payload: payload) else {
            if let id { fail(id: id, code: .badRequest, message: "malformed \(type) payload") }
            // An http call with no id is never run and is not a drop (B17), as on Android.
            else if type != "http" { recordDrop(reason: "unknown", type: type) }
            return
        }
        onRequest?(request)
    }

    /// Fires from the one-shot ready timer. Only a session still `loading`
    /// closes here; anything past `ready` is unaffected.
    func readyTimeoutFired(generation: Int) {
        timeoutFired(generation: generation, failure: .readyTimeout)
    }

    /// Fires from the one-shot load timer: the page never committed.
    func loadTimeoutFired(generation: Int) {
        timeoutFired(generation: generation, failure: .loadTimeout)
    }

    private func timeoutFired(generation: Int, failure: GameFailureReason) {
        guard generation == self.generation, state == .loading else { return }
        failPendingAsClosed()
        state = .closed
        log.w("Game closed — \(failure.wireValue)")
        onFailed?(failure)
    }

    /// Native close button, back, skin `close`, or teardown. First call wins;
    /// teardown after a failure is a no-op, never a second callback.
    func close() {
        guard state != .closed else { return }
        failPendingAsClosed()
        state = .closed
        onClosed?()
    }

    /// Answers a request with `{id, type:"result", payload}`. After close the
    /// request already got error `closed`, so a late answer is dropped.
    func answer(id: String, payload: [String: Any] = [:]) {
        pendingIds.remove(id)
        guard state != .closed else { return }
        send(["id": id, "type": "result", "payload": payload])
    }

    /// Answers a request with `{id, type:"error", payload:{code, message}}`.
    func fail(id: String, code: GameBridgeError, message: String) {
        pendingIds.remove(id)
        guard state != .closed else { return }
        send(["id": id, "type": "error", "payload": ["code": code.rawValue, "message": message]])
    }

    /// Answers every request still in flight with error `closed`.
    private func failPendingAsClosed() {
        let ids = pendingIds.sorted()
        pendingIds.removeAll()
        for id in ids {
            send(["id": id, "type": "error",
                  "payload": ["code": GameBridgeError.closed.rawValue, "message": "game closed"]])
        }
    }

    /// Pushes a native→skin message (`init`, `lifecycle`, `viewport`,
    /// `device`, `motionSample`) — no id, no reply.
    func push(type: String, payload: [String: Any]) {
        send(["type": type, "payload": payload])
    }

    /// `window.DigiaBridge.__receive(<json string literal>)`. The payload is
    /// JSON-encoded twice — once as the message, once as the string literal
    /// argument — so text values can never break out of the script.
    static func receiveScript(for message: [String: Any]) -> String? {
        stringLiteral(for: message).map { "window.DigiaBridge.__receive(\($0))" }
    }

    /// `message` as JSON, then as a JS string literal holding that JSON.
    static func stringLiteral(for message: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(message),
              let data = try? JSONSerialization.data(
                  withJSONObject: message, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8),
              let literalData = try? JSONEncoder().encode(json),
              let literal = String(data: literalData, encoding: .utf8)
        else { return nil }
        return literal
    }

    private func send(_ message: [String: Any]) {
        guard let script = Self.receiveScript(for: message) else {
            log.w("Game bridge reply dropped — payload not JSON")
            return
        }
        onSend?(script)
    }

    private func recordDrop(reason: String = "malformed", type: String? = nil) {
        if !dropNoted {
            dropNoted = true
            log.w("Game bridge message dropped (unknown, malformed, or over the message cap)")
            onDropped?(reason, type)
        } else if log.isEnabled(.debug) {
            log.d("Game bridge message dropped (unknown, malformed, or over the message cap)")
        }
    }

    // MARK: - Parsing

    /// Builds the typed request for a known `type`, or nil when the payload
    /// is malformed. Requests the skin cannot be answered for (no usable id)
    /// parse as nil too, so the caller drops them. `http` forwards the
    /// method and path verbatim — even blank — so the presenter rejects and
    /// health-reports them exactly like Android's session, instead of the
    /// intake swallowing the health leg.
    private static func parse(type: String, id: String?, payload: [String: Any]) -> GameBridgeRequest? {
        switch type {
        case "http":
            guard let id else { return nil }
            return .http(
                id: id, method: payload["method"] as? String ?? "",
                path: payload["path"] as? String ?? "",
                body: payload["body"] as? [String: Any])
        default:
            return nil
        }
    }

    /// A string, or a number or boolean read as its text; anything else is nil.
    private static func scalarString(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        guard let number = value as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
        return number.stringValue
    }

    /// `log` and `haptics` never get a reply, even with an id. Invalid
    /// forms are ignored: a log with no message or a haptics call with no
    /// style does nothing. An unknown log level is treated as debug; an
    /// unknown haptic style is a session-level no-op — the player is never
    /// invoked, so a regression that vibrates anyway fails the shared
    /// case-table run.
    private func handleNotification(type: String, id: String?, payload: [String: Any]) {
        switch type {
        case "log":
            guard let message = payload["message"] as? String, !message.isEmpty else { return }
            onRequest?(.log(
                id: id, level: Self.validatedLogLevel(payload.nonBlankString("level")),
                message: message))
        case "haptics":
            guard let raw = payload.nonBlankString("style"),
                  let style = GameHapticStyle(rawValue: raw)
            else { return }
            onRequest?(.haptics(id: id, style: style))
        default:
            break
        }
    }

    /// A skin `log` level the bridge accepts; anything else is `debug`, like
    /// Android — never a reject, never a pass-through the logger maps to error.
    private static func validatedLogLevel(_ raw: String?) -> String {
        switch raw {
        case "debug", "info", "warn", "error": return raw!
        default: return "debug"
        }
    }

    /// The `action` intake: `{steps:[{type,data}]}` → `{ok:true}`. Same JSON the
    /// canvas sends, parsed by the same action parser, run through the same
    /// executor. A pure dismiss closes through the session (keeps the
    /// before-ready fail handling), never the executor. Stage-only actions
    /// (`next`, `previous`, `openGame`, `showStory`) never run in a game.
    /// Links are policy-gated, close the game after they run, and count a click.
    /// A request the skin cannot be answered for (no usable id) is dropped —
    /// an id-less action still runs, it just gets no reply.
    private func handleAction(id: String?, payload: [String: Any]) {
        switch Self.parseActionResult(id: id, payload: payload) {
        case .request(let request):
            onRequest?(request)
        case .malformed:
            if let id { fail(id: id, code: .badRequest, message: "malformed action payload") }
            else { recordDrop(reason: "unknown", type: "action") }
        case .unknown:
            if let id { fail(id: id, code: .unsupported, message: "unsupported action") }
            else { recordDrop(reason: "unknown", type: "action") }
        }
    }

    private enum ActionParseOutcome {
        case request(GameBridgeRequest)
        case malformed
        case unknown
    }

    private static func parseActionResult(id: String?, payload: [String: Any]) -> ActionParseOutcome {
        // Old version-mismatch signal only: a newer skin on an older SDK sends
        // close with a reason before ready. Normal closes now come as dismiss steps.
        guard payload["steps"] != nil else {
            if (payload["op"] as? String) == "close" {
                return .request(.actionClose(id: id, reason: payload["reason"] as? String))
            }
            return .malformed
        }
        let parsed = EngageActionParser().parseReportingUnknown(payload)
        let dismisses = parsed.actions.filter { if case .dismiss = $0 { return true }; return false }
        let runnable = parsed.actions.filter {
            switch $0 {
            case .dismiss, .next, .previous, .openGame, .showStory, .openReels: return false
            default: return true
            }
        }
        if !dismisses.isEmpty && runnable.isEmpty {
            return .request(.actionClose(id: id, reason: nil))
        }
        if runnable.isEmpty {
            // Stage-only steps parsed but never run in a game: unsupported, not malformed.
            if !parsed.actions.isEmpty { return .unknown }
            return hasKnownStepType(payload) ? .malformed : .unknown
        }
        var canonical: [EngageAction] = []
        canonical.reserveCapacity(runnable.count)
        for action in runnable {
            switch action {
            case .openUrl(let raw):
                // The policy decides on the control-stripped string and hands back
                // that same canonical URL, so a scheme break can neither smuggle a
                // blocked scheme past the check nor ride along into the open.
                guard let url = GameLinkPolicy.openableURL(raw) else { return .malformed }
                canonical.append(.openUrl(url.absoluteString))
            case .openDeeplink(let raw):
                guard let url = GameLinkPolicy.openableURL(raw) else { return .malformed }
                canonical.append(.openDeeplink(url.absoluteString))
            default: canonical.append(action)
            }
        }
        return .request(.actionSteps(id: id, actions: canonical))
    }

    /// Known canvas step types: a steps batch with only these but nothing parsed is malformed.
    private static func hasKnownStepType(_ payload: [String: Any]) -> Bool {
        guard let steps = payload["steps"] as? [[String: Any]] else { return false }
        return steps.contains { KNOWN_STEP_TYPES.contains($0["type"] as? String ?? "") }
    }

    /// `motion`: one subscribe starts every listed sensor at the same rate, one
    /// unsubscribe stops the listed sensors. A missing op, a missing or empty
    /// sensor list, or an unknown sensor answers `bad_request`; an unknown op
    /// `unsupported`. An id-less motion has no reply path, so it drops with
    /// the health event.
    private func handleMotion(id: String?, payload: [String: Any]) {
        guard let id else {
            recordDrop(reason: "unknown", type: "motion")
            return
        }
        guard let op = payload.nonBlankString("op") else {
            fail(id: id, code: .badRequest, message: "malformed motion payload")
            return
        }
        switch op {
        case "subscribe":
            guard let sensors = payload["sensors"] as? [String], !sensors.isEmpty,
                  sensors.allSatisfy(Self.isMotionSensor)
            else {
                fail(id: id, code: .badRequest, message: "malformed motion payload")
                return
            }
            onRequest?(.motionSubscribe(
                id: id, sensors: sensors,
                hz: GameMotionSource.clampedHz(Self.number(payload["hz"]))))
        case "unsubscribe":
            guard let sensors = payload["sensors"] as? [String], !sensors.isEmpty,
                  sensors.allSatisfy(Self.isMotionSensor)
            else {
                fail(id: id, code: .badRequest, message: "malformed motion payload")
                return
            }
            onRequest?(.motionUnsubscribe(id: id, sensors: sensors))
        default:
            fail(id: id, code: .unsupported, message: "unsupported motion op")
        }
    }

    /// `storage`: the per-skin key-value store, `{op: get|set|remove, key,
    /// value?}`. An id-less `remove` still runs, like Android — there is just
    /// no reply path, so nothing is answered. Every id-less reject drops with
    /// the health event.
    private func handleStorage(id: String?, payload: [String: Any]) {
        guard let op = payload.nonBlankString("op") else {
            if let id { fail(id: id, code: .badRequest, message: "malformed storage payload") }
            else { recordDrop(reason: "unknown", type: "storage") }
            return
        }
        switch op {
        case "get":
            guard let id else {
                recordDrop(reason: "unknown", type: "storage")
                return
            }
            guard let key = payload.nonBlankString("key") else {
                fail(id: id, code: .badRequest, message: "malformed storage payload")
                return
            }
            onRequest?(.storageGet(id: id, key: key))
        case "set":
            guard let id else {
                recordDrop(reason: "unknown", type: "storage")
                return
            }
            guard let key = payload.nonBlankString("key"),
                  let value = payload["value"] as? String
            else {
                fail(id: id, code: .badRequest, message: "malformed storage payload")
                return
            }
            onRequest?(.storageSet(id: id, key: key, value: value))
        case "remove":
            guard let key = payload.nonBlankString("key") else {
                if let id { fail(id: id, code: .badRequest, message: "malformed storage payload") }
                else { recordDrop(reason: "unknown", type: "storage") }
                return
            }
            onRequest?(.storageRemove(id: id, key: key))
        default:
            if let id { fail(id: id, code: .unsupported, message: "unsupported storage op") }
            else { recordDrop(reason: "unknown", type: "storage") }
        }
    }

    private static func isMotionSensor(_ sensor: String) -> Bool {
        sensor == GameMotionSource.gyroscopeName || sensor == GameMotionSource.accelerometerName
    }

    /// A JSON number as a Double: `hz` may arrive as either. Non-numbers and
    /// non-finite values read as nil, and the caller falls back to the default.
    private static func number(_ raw: Any?) -> Double? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let double = value.doubleValue
        return double.isFinite ? double : nil
    }
}
