import Foundation
import Testing

@testable import DigiaEngage

// INV-21 — The storage/motion intake admits only well-formed ops and clamps hz.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/GameBridge.swift:445-476
//   (motion: id-less drops; missing op, missing/empty/unknown sensors, or
//   unknown op answer bad_request/unsupported; hz clamps through
//   GameMotionSource), :478-522 (storage: id-less get/set drop, id-less remove
//   and id-less close run; missing key/value answers bad_request; unknown op
//   answers unsupported with an id and drops without one).
//
// Claim: motion subscribes/unsubscribes only gyroscope+accelerometer with a
//   clamped hz (missing/non-number/non-positive/non-finite → 30, below 1 → 1,
//   above 60 → 60); any other sensor, op, or shape rejects without touching the
//   host; storage get/set/remove require the documented fields, an id-less
//   remove still runs silently, every other id-less reject drops with the
//   health event.
// Proof: intake-gate tables for every documented shape + 10,000-case oracle
//   fuzz comparing each receive against the documented outcome.
// Verdict: PROVEN (machine check below).

@Suite("INV-21 storage and motion intake gates", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv21StorageMotionIntake {
    private enum Outcome: Equatable {
        case request
        case reply(String)
        case drop
        case silent
    }

    private func msg(_ type: String, id: String? = nil, payload: [String: Any] = [:]) -> String {
        var object: [String: Any] = ["type": type, "payload": payload]
        if let id { object["id"] = id }
        return String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
    }

    private func decode(_ script: String) throws -> [String: Any] {
        let prefix = "window.DigiaBridge.__receive("
        #expect(script.hasPrefix(prefix))
        #expect(script.hasSuffix(")"))
        let start = script.index(script.startIndex, offsetBy: prefix.count)
        let literal = String(script[start...].dropLast())
        let literalData = try #require(literal.data(using: .utf8))
        let encoded = try JSONDecoder().decode(String.self, from: literalData)
        let messageData = try #require(encoded.data(using: .utf8))
        return try #require(JSONSerialization.jsonObject(with: messageData) as? [String: Any])
    }

    private func motionOracle(id: String?, op: String?, sensors: Any?, hz: Double?) -> Outcome {
        guard id != nil else { return .drop }
        guard let op, !op.isEmpty else { return .reply("bad_request") }
        switch op {
        case "subscribe", "unsubscribe":
            guard let list = sensors as? [String], !list.isEmpty,
                  list.allSatisfy({ $0 == "gyroscope" || $0 == "accelerometer" })
            else { return .reply("bad_request") }
            return .request
        default:
            return .reply("unsupported")
        }
    }

    private func storageOracle(id: String?, op: String?, key: String?, value: Any?) -> Outcome {
        guard let op, !op.isEmpty else { return id == nil ? .drop : .reply("bad_request") }
        switch op {
        case "get":
            guard id != nil else { return .drop }
            guard let key, !key.isEmpty else { return .reply("bad_request") }
            return .request
        case "set":
            guard id != nil else { return .drop }
            guard let key, !key.isEmpty, value is String else { return .reply("bad_request") }
            return .request
        case "remove":
            guard let key, !key.isEmpty else { return id == nil ? .drop : .reply("bad_request") }
            return .request
        default:
            return id == nil ? .drop : .reply("unsupported")
        }
    }

    @Test("motion gate: sensors, ops, and hz mapping")
    func motionGate() throws {
        let valid: [([String], Double, Double)] = [
            (["gyroscope"], 30, 30), (["accelerometer"], 30, 30),
            (["gyroscope", "accelerometer"], 45, 45),
            (["gyroscope"], 0.5, 1), (["gyroscope"], 100, 60),
        ]
        for (sensors, hzIn, hzOut) in valid {
            let bridge = GameBridge()
            var got: GameBridgeRequest?
            bridge.onRequest = { got = $0 }
            bridge.receive(msg("motion", id: "m", payload: ["op": "subscribe", "sensors": sensors, "hz": hzIn]))
            guard case .motionSubscribe(let id, let s, let hz) = got else {
                Issue.record("subscribe lost for \(sensors) hz=\(hzIn)")
                continue
            }
            #expect(id == "m")
            #expect(s == sensors)
            #expect(hz == hzOut)
        }
        // Missing, zero, negative, boolean, and string hz all read as the 30 Hz default.
        for hz in [nil as Double?, 0, -3] as [Double?] {
            let bridge = GameBridge()
            var gotHz = -1.0
            bridge.onRequest = {
                if case .motionSubscribe(_, _, let hz) = $0 { gotHz = hz }
            }
            var payload: [String: Any] = ["op": "subscribe", "sensors": ["gyroscope"]]
            if let hz { payload["hz"] = hz }
            bridge.receive(msg("motion", id: "m", payload: payload))
            #expect(gotHz == 30)
        }
        for raw in ["\"fast\"", "true", "null"] {
            let bridge = GameBridge()
            var gotHz = -1.0
            bridge.onRequest = {
                if case .motionSubscribe(_, _, let hz) = $0 { gotHz = hz }
            }
            bridge.receive("{\"id\":\"m\",\"type\":\"motion\",\"payload\":{\"op\":\"subscribe\",\"sensors\":[\"gyroscope\"],\"hz\":\(raw)}}")
            #expect(gotHz == 30, "hz=\(raw)")
        }
        // Rejects: id-less, bad sensors, bad ops.
        let rejects: [(String?, [String: Any], String?, Bool)] = [
            (nil, ["op": "subscribe", "sensors": ["gyroscope"]], nil, true),
            ("m", ["op": "subscribe", "sensors": ["lidar"]], "bad_request", false),
            ("m", ["op": "subscribe", "sensors": ["gyroscope", "lidar"]], "bad_request", false),
            ("m", ["op": "subscribe", "sensors": [] as [String]], "bad_request", false),
            ("m", ["op": "subscribe"], "bad_request", false),
            ("m", ["op": "dance", "sensors": ["gyroscope"]], "unsupported", false),
            ("m", ["sensors": ["gyroscope"]], "bad_request", false),
            ("m", ["op": "unsubscribe", "sensors": ["gravity"]], "bad_request", false),
        ]
        for (id, payload, code, drops) in rejects {
            let bridge = GameBridge()
            var requests = 0
            var scripts: [String] = []
            var dropCount = 0
            bridge.onRequest = { _ in requests += 1 }
            bridge.onSend = { scripts.append($0) }
            bridge.onDropped = { _, _ in dropCount += 1 }
            bridge.receive(msg("motion", id: id, payload: payload))
            #expect(requests == 0)
            if let code {
                #expect(scripts.count == 1)
                let first = try #require(scripts.first)
                let got = try #require(try decode(first)["payload"] as? [String: Any])
                #expect(got["code"] as? String == code)
                #expect(dropCount == 0)
            } else {
                #expect(scripts.isEmpty)
                #expect(drops && dropCount == 1)
            }
        }
    }

    @Test("storage gate: id-less remove runs, every other id-less reject drops")
    func storageGate() throws {
        // Id-less remove runs silently.
        let remove = GameBridge()
        var removeReq: GameBridgeRequest?
        var removeScripts: [String] = []
        remove.onRequest = { removeReq = $0 }
        remove.onSend = { removeScripts.append($0) }
        remove.receive(msg("storage", payload: ["op": "remove", "key": "k"]))
        guard case .storageRemove(let id, let key) = removeReq else {
            Issue.record("id-less remove did not run")
            return
        }
        #expect(id == nil)
        #expect(key == "k")
        #expect(removeScripts.isEmpty)

        // Id-less get/set/missing-key/unknown-op drop with the health event.
        for payload in [
            ["op": "get", "key": "k"], ["op": "set", "key": "k", "value": "v"],
            ["op": "remove"], ["op": "wipe", "key": "k"], ["key": "k"],
        ] as [[String: Any]] {
            let bridge = GameBridge()
            var requests = 0
            var drops = 0
            bridge.onRequest = { _ in requests += 1 }
            bridge.onDropped = { _, _ in drops += 1 }
            bridge.receive(msg("storage", payload: payload))
            #expect(requests == 0, "payload=\(payload)")
            #expect(drops == 1, "payload=\(payload)")
        }
        // With an id the same shapes answer bad_request/unsupported.
        let rejects: [([String: Any], String)] = [
            (["op": "get"], "bad_request"),
            (["op": "set", "key": "k"], "bad_request"),
            (["op": "set", "key": "k", "value": 7], "bad_request"),
            (["op": "remove"], "bad_request"),
            (["op": "wipe", "key": "k"], "unsupported"),
            (["key": "k"], "bad_request"),
        ]
        for (payload, code) in rejects {
            let bridge = GameBridge()
            var scripts: [String] = []
            bridge.onSend = { scripts.append($0) }
            bridge.receive(msg("storage", id: "s", payload: payload))
            #expect(scripts.count == 1, "payload=\(payload)")
            let first = try #require(scripts.first)
            let got = try #require(try decode(first)["payload"] as? [String: Any])
            #expect(got["code"] as? String == code, "payload=\(payload)")
        }
    }

    @Test("10k motion/storage envelopes match the documented oracle")
    func fuzzGates() throws {
        var rng = InvProofRng(seed: 0x2111)
        let ops: [String?] = ["subscribe", "unsubscribe", "get", "set", "remove", "wipe", "dance", "", nil]
        let sensorSets: [Any?] = [
            ["gyroscope"], ["accelerometer"], ["gyroscope", "accelerometer"],
            ["gravity"], ["lidar"], ["gyroscope", "lidar"], [], nil, "gyro",
        ]
        let keys: [String?] = ["k", "hi.score", "", nil, "a/b", String(repeating: "k", count: 65)]
        let values: [Any?] = ["v", "", 7, nil]
        let hzs: [Any?] = [30.0, 0.5, 100.0, 0.0, -3.0, "fast", true, nil]
        var violations: [String] = []
        for i in 0..<10_000 {
            let isMotion = rng.bool()
            let type = isMotion ? "motion" : "storage"
            let id: String? = rng.bool() ? "q\(i)" : nil
            let op = rng.pick(ops)
            var payload: [String: Any] = [:]
            if let op { payload["op"] = op }
            var sensors: Any? = nil
            var key: String? = nil
            var value: Any? = nil
            if isMotion {
                sensors = rng.pick(sensorSets)
                if let sensors { payload["sensors"] = sensors }
                if let hz = rng.pick(hzs) { payload["hz"] = hz }
            } else {
                key = rng.pick(keys)
                if let key { payload["key"] = key }
                value = rng.pick(values)
                if op == "set", let value { payload["value"] = value }
            }
            let expected: Outcome = isMotion
                ? motionOracle(id: id, op: op, sensors: sensors, hz: nil)
                : storageOracle(id: id, op: op, key: key, value: op == "set" ? value : "v")
            let bridge = GameBridge()
            var request: GameBridgeRequest?
            var scripts: [String] = []
            var drops = 0
            bridge.onRequest = { request = $0 }
            bridge.onSend = { scripts.append($0) }
            bridge.onDropped = { _, _ in drops += 1 }
            bridge.receive(msg(type, id: id, payload: payload))
            let actual: Outcome = {
                if request != nil { return .request }
                if let script = scripts.first {
                    let code = ((try? decode(script))?["payload"] as? [String: Any])?["code"] as? String ?? "?"
                    return .reply(code)
                }
                if drops == 1 { return .drop }
                return .silent
            }()
            // Motion subscribe hz is checked by shape, not value, here; values are pinned above.
            if actual != expected {
                if violations.count < 5 {
                    violations.append("i=\(i) type=\(type) id=\(String(describing: id)) payload=\(payload) want=\(expected) got=\(actual)")
                }
            }
        }
        #expect(violations.isEmpty, "INV-21 COUNTEREXAMPLE: \(violations)")
    }
}
