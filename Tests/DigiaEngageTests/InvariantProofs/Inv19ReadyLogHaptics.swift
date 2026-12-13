import Foundation
import Testing

@testable import DigiaEngage

// INV-19 — Ready shakes hands once; log and haptics never get a reply.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/GameBridge.swift:189-199
//   (ready moves loading→idle once, re-fires as repeated, never answered even
//   with an id), :200-202 + :337-360 (log/haptics never answered; blank log and
//   unknown haptic style are silent no-ops; unknown log level reads debug).
//
// Claim: the first ready fires onReady once with the declared version (default
//   bridgeVersion); later readies fire onRepeatedReady; no ready/log/haptics
//   ever produces a reply script; a log without a message and a haptics with an
//   unknown or missing style produce nothing at all; every other log level maps
//   into {debug, info, warn, error} with anything unknown reading debug.
// Proof: handshake/version matrix + level/style tables + 10,000-case fuzz over
//   ready/log/haptics envelopes asserting reply-silence and mapping exactness.
// Verdict: PROVEN (machine check below).

@Suite("INV-19 ready handshake, log and haptics mapping", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv19ReadyLogHaptics {
    private func msg(_ type: String, id: String? = nil, payload: [String: Any] = [:]) -> String {
        var object: [String: Any] = ["type": type, "payload": payload]
        if let id { object["id"] = id }
        return String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
    }

    @Test("bridge version contract is 2")
    func bridgeVersion() {
        #expect(GameBridge.bridgeVersion == 2)
    }

    @Test("ready fires once, repeats re-fire, nothing is ever answered")
    func readyHandshake() {
        let bridge = GameBridge()
        var ready: [Int] = []
        var repeated: [Int] = []
        var scripts: [String] = []
        var requests = 0
        bridge.onReady = { ready.append($0) }
        bridge.onRepeatedReady = { repeated.append($0) }
        bridge.onSend = { scripts.append($0) }
        bridge.onRequest = { _ in requests += 1 }
        bridge.receive(msg("ready"))
        bridge.receive(msg("ready", id: "r1"))
        bridge.receive(msg("ready", payload: ["bridgeVersion": 7]))
        bridge.receive(msg("ready", id: "r2", payload: ["bridgeVersion": 9]))
        #expect(ready == [GameBridge.bridgeVersion])
        #expect(repeated == [GameBridge.bridgeVersion, 7, 9])
        #expect(bridge.state == .idle)
        #expect(scripts.isEmpty)
        #expect(requests == 0)
    }

    @Test("log levels map into the four real levels, unknown reads debug")
    func logLevels() {
        let cases: [(Any?, String, Bool)] = [
            ("debug", "debug", true), ("info", "info", true),
            ("warn", "warn", true), ("error", "error", true),
            ("ERROR", "debug", true), ("", "debug", true),
            (nil, "debug", true), (42, "debug", true),
            ("verbose", "debug", true),
        ]
        for (raw, expected, _) in cases {
            let bridge = GameBridge()
            var got: [(String, String)] = []
            var scripts: [String] = []
            bridge.onRequest = {
                if case .log(_, let level, let message) = $0 { got.append((level, message)) }
            }
            bridge.onSend = { scripts.append($0) }
            var payload: [String: Any] = ["message": "hello"]
            if let raw { payload["level"] = raw }
            bridge.receive(msg("log", id: "l", payload: payload))
            #expect(got.count == 1, "level=\(String(describing: raw))")
            #expect(got.first?.0 == expected)
            #expect(got.first?.1 == "hello")
            #expect(scripts.isEmpty)
        }
        // A log without a message is silent, with or without an id.
        for payload in [[String: Any](), ["level": "info"], ["message": ""], ["message": 7]] {
            let bridge = GameBridge()
            var requests = 0
            var scripts: [String] = []
            bridge.onRequest = { _ in requests += 1 }
            bridge.onSend = { scripts.append($0) }
            bridge.receive(msg("log", payload: payload))
            bridge.receive(msg("log", id: "l", payload: payload))
            #expect(requests == 0)
            #expect(scripts.isEmpty)
        }
    }

    @Test("known haptic styles pass, anything else is a silent no-op")
    func hapticStyles() {
        for style in ["selection", "light", "medium", "heavy", "success", "warning", "error"] {
            let bridge = GameBridge()
            var got: [String] = []
            var scripts: [String] = []
            bridge.onRequest = {
                if case .haptics(_, let s) = $0 { got.append(s.rawValue) }
            }
            bridge.onSend = { scripts.append($0) }
            bridge.receive(msg("haptics", id: "h", payload: ["style": style]))
            #expect(got == [style])
            #expect(scripts.isEmpty)
        }
        for payload in [[String: Any](), ["style": "buzz"], ["style": ""], ["style": 7], ["style": "Light"]] {
            let bridge = GameBridge()
            var requests = 0
            var scripts: [String] = []
            bridge.onRequest = { _ in requests += 1 }
            bridge.onSend = { scripts.append($0) }
            bridge.receive(msg("haptics", payload: payload))
            bridge.receive(msg("haptics", id: "h", payload: payload))
            #expect(requests == 0)
            #expect(scripts.isEmpty)
        }
    }

    @Test("10k ready/log/haptics envelopes: never a reply, mapping exact")
    func fuzzNotifications() {
        var rng = InvProofRng(seed: 0x1911)
        let levels: [Any?] = ["debug", "info", "warn", "error", "ERROR", "", nil, 42, "verbose"]
        let styles: [Any?] = ["selection", "light", "medium", "heavy", "success", "warning", "error", "buzz", "", nil, 7]
        var violations: [String] = []
        let bridge = GameBridge()
        var scripts = 0
        var readyCount = 0
        var repeatedCount = 0
        var logs: [(String, String)] = []
        var haptics: [String] = []
        bridge.onSend = { _ in scripts += 1 }
        bridge.onReady = { _ in readyCount += 1 }
        bridge.onRepeatedReady = { _ in repeatedCount += 1 }
        bridge.onRequest = {
            switch $0 {
            case .log(_, let level, let message): logs.append((level, message))
            case .haptics(_, let style): haptics.append(style.rawValue)
            default: break
            }
        }
        for i in 0..<10_000 {
            let kind = rng.bound(3)
            let id: String? = rng.bool() ? "n\(i)" : nil
            switch kind {
            case 0:
                var payload: [String: Any] = [:]
                if rng.bool() { payload["bridgeVersion"] = rng.bound(10) }
                bridge.receive(msg("ready", id: id, payload: payload))
            case 1:
                var payload: [String: Any] = [:]
                if rng.bound(4) != 0 { payload["message"] = rng.bool() ? "m\(i)" : "" }
                if let level = rng.pick(levels) { payload["level"] = level }
                let before = logs.count
                bridge.receive(msg("log", id: id, payload: payload))
                if let text = payload["message"] as? String, !text.isEmpty {
                    if logs.count != before + 1 {
                        if violations.count < 5 { violations.append("i=\(i): log lost") }
                    } else if !["debug", "info", "warn", "error"].contains(logs.last!.0) {
                        if violations.count < 5 { violations.append("i=\(i): level=\(logs.last!.0)") }
                    }
                } else if logs.count != before {
                    if violations.count < 5 { violations.append("i=\(i): blank log passed") }
                }
            default:
                var payload: [String: Any] = [:]
                if let style = rng.pick(styles) { payload["style"] = style }
                let before = haptics.count
                bridge.receive(msg("haptics", id: id, payload: payload))
                let valid = (payload["style"] as? String).flatMap(GameHapticStyle.init(rawValue:)) != nil
                if (haptics.count == before + 1) != valid {
                    if violations.count < 5 { violations.append("i=\(i): haptics gate wrong") }
                }
            }
        }
        #expect(scripts == 0)
        #expect(readyCount <= 1)
        #expect(violations.isEmpty, "INV-19 COUNTEREXAMPLE: \(violations)")
    }
}
