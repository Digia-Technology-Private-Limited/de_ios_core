import Foundation
import Testing

@testable import DigiaEngage

// INV-18 — The intake never throws and routes every envelope exactly once.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/GameBridge.swift:144-173
//   (closed guard; oversize/malformed → drop; missing type → bad_request with an
//   id else drop; unknown type → unsupported with an id else drop with the
//   type), :174-210 (only answerable types join the pending set; ready/log/
//   haptics never do; id-less http is silent, never a drop).
//
// Claim: non-string, over-cap, and non-object input drops `malformed` (first
//   drop only reports); the cap boundary is exact (count bytes drops, count
//   itself parses); a missing type answers `bad_request` with an id and drops
//   otherwise; an unknown type answers `unsupported` with an id and drops with
//   the type otherwise; every intake yields at most one request or one reply.
// Proof: cap-boundary pin + malformed/unknown/missing-type matrix + 10,000-case
//   fuzz over (id × type × payload) with conservation and code-set checks.
// Verdict: PROVEN (machine check below).

@Suite("INV-18 bridge intake routes every envelope exactly once", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv18BridgeIntake {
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

    @Test("the default cap is 64 KiB and the boundary is exact")
    func capBoundary() {
        #expect(GameBridge.maxMessageBytes == 64 * 1024)
        let body = msg("http", id: "b", payload: ["method": "POST", "path": "play"])
        let count = body.utf8.count
        let tight = GameBridge(messageMaxBytes: count - 1)
        var drops: [(reason: String, type: String?)] = []
        var requests = 0
        tight.onDropped = { drops.append(($0, $1)) }
        tight.onRequest = { _ in requests += 1 }
        tight.receive(body)
        #expect(requests == 0)
        #expect(drops.count == 1)
        #expect(drops.first?.0 == "oversize")
        #expect(drops.first?.1 == nil)

        let exact = GameBridge(messageMaxBytes: count)
        var requests2 = 0
        var drops2 = 0
        exact.onRequest = { _ in requests2 += 1 }
        exact.onDropped = { _, _ in drops2 += 1 }
        exact.receive(body)
        #expect(requests2 == 1)
        #expect(drops2 == 0)
    }

    @Test("malformed input drops once and never answers")
    func malformedDrops() {
        let bridge = GameBridge()
        var scripts: [String] = []
        var drops: [(reason: String, type: String?)] = []
        var requests = 0
        bridge.onSend = { scripts.append($0) }
        bridge.onDropped = { drops.append(($0, $1)) }
        bridge.onRequest = { _ in requests += 1 }
        bridge.receive("not json at all")
        bridge.receive(42)
        bridge.receive(nil)
        bridge.receive("[1,2]")
        bridge.receive("\"str\"")
        bridge.receive("null")
        bridge.receive(String(data: try! JSONSerialization.data(withJSONObject: ["a": 1]), encoding: .utf8)!)
        #expect(bridge.state == .loading)
        #expect(bridge.dropNoted)
        #expect(requests == 0)
        #expect(scripts.isEmpty)
        #expect(drops.count == 1)
        #expect(drops.first?.0 == "malformed")
    }

    @Test("missing type answers bad_request with an id, drops without one")
    func missingType() throws {
        let withId = GameBridge()
        var scripts: [String] = []
        withId.onSend = { scripts.append($0) }
        withId.receive(msg("ready", id: "x").replacingOccurrences(of: "\"type\"", with: "\"nope\""))
        let firstWithId = try #require(scripts.first)
        #expect(scripts.count == 1)
        let payload = try #require(try decode(firstWithId)["payload"] as? [String: Any])
        #expect(payload["code"] as? String == GameBridgeError.badRequest.rawValue)

        let withoutId = GameBridge()
        var drops: [(reason: String, type: String?)] = []
        withoutId.onDropped = { drops.append(($0, $1)) }
        withoutId.receive(String(data: try! JSONSerialization.data(withJSONObject: ["payload": [:]]), encoding: .utf8)!)
        #expect(drops.count == 1)
        #expect(drops.first?.0 == "unknown")
        #expect(drops.first?.1 == nil)
    }

    @Test("unknown type answers unsupported with an id, drops with the type without one")
    func unknownType() throws {
        let withId = GameBridge()
        var scripts: [String] = []
        var drops = 0
        withId.onSend = { scripts.append($0) }
        withId.onDropped = { _, _ in drops += 1 }
        withId.receive(msg("teleport", id: "7"))
        #expect(scripts.count == 1)
        #expect(drops == 0)
        #expect(!withId.dropNoted)
        let firstWithId = try #require(scripts.first)
        let payload = try #require(try decode(firstWithId)["payload"] as? [String: Any])
        #expect(payload["code"] as? String == GameBridgeError.unsupported.rawValue)

        let withoutId = GameBridge()
        var drops2: [(reason: String, type: String?)] = []
        var scripts2: [String] = []
        withoutId.onDropped = { drops2.append(($0, $1)) }
        withoutId.onSend = { scripts2.append($0) }
        withoutId.receive(msg("teleport"))
        #expect(scripts2.isEmpty)
        #expect(drops2.count == 1)
        #expect(drops2.first?.0 == "unknown")
        #expect(drops2.first?.1 == "teleport")
    }

    @Test("10k envelopes: at most one request or one reply each, codes in-set")
    func fuzzIntakeConservation() throws {
        var rng = InvProofRng(seed: 0x1811)
        let types: [String?] = [
            "ready", "http", "log", "haptics", "motion", "storage", "action",
            "teleport", "", "READY", nil,
        ]
        var violations: [String] = []
        var requests = 0
        var replies = 0
        var receives = 0
        let bridge = GameBridge()
        bridge.onRequest = { _ in requests += 1 }
        bridge.onSend = { _ in replies += 1 }
        for i in 0..<10_000 {
            let id: String? = rng.bool() ? "f\(i)" : nil
            let body: Any? = {
                switch rng.bound(6) {
                case 0: return nil
                case 1: return 42
                case 2: return ["op": "subscribe", "sensors": ["gyroscope"], "hz": 30] as [String: Any]
                case 3: return "junk"
                case 4: return ["steps": [["type": "teleport", "data": [:]]]] as [String: Any]
                default: return ["message": "m", "level": "info"] as [String: Any]
                }
            }()
            let text: Any? = {
                guard let type = rng.pick(types) else {
                    var o: [String: Any] = ["payload": [:] as [String: Any]]
                    if let id { o["id"] = id }
                    return String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)!
                }
                var o: [String: Any] = ["type": type, "payload": (body as? [String: Any]) ?? [:]]
                if let id { o["id"] = id }
                if body != nil, !(body is [String: Any]) {
                    return 7 // non-string body
                }
                return String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)!
            }()
            let beforeReq = requests
            let beforeRep = replies
            bridge.receive(text)
            receives += 1
            if requests - beforeReq + (replies - beforeRep) > 1 {
                if violations.count < 5 { violations.append("i=\(i): more than one outcome") }
            }
        }
        #expect(requests + replies <= receives)
        #expect(bridge.state == .loading || bridge.state == .idle)
        #expect(violations.isEmpty, "INV-18 COUNTEREXAMPLE: \(violations)")
    }

    @Test("10k envelopes: every reply id was sent, every code is known")
    func fuzzReplyLegitimacy() throws {
        var rng = InvProofRng(seed: 0x1812)
        let types = ["ready", "http", "log", "haptics", "motion", "storage", "action", "teleport", ""]
        var violations: [String] = []
        var sentIds = Set<String>()
        var scripts: [String] = []
        let bridge = GameBridge()
        bridge.onSend = { scripts.append($0) }
        bridge.onRequest = { _ in }
        for i in 0..<10_000 {
            let id: String? = rng.bound(3) == 0 ? nil : "g\(i)"
            if let id { sentIds.insert(id) }
            var o: [String: Any] = ["type": rng.pick(types), "payload": ["x": 1]]
            if let id { o["id"] = id }
            bridge.receive(String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)!)
        }
        for script in scripts {
            let message = try decode(script)
            guard let code = (message["payload"] as? [String: Any])?["code"] as? String,
                  let id = message["id"] as? String
            else {
                if violations.count < 5 { violations.append("reply without id/code") }
                continue
            }
            if code != "unsupported" && code != "bad_request" {
                if violations.count < 5 { violations.append("code=\(code)") }
            }
            if !sentIds.contains(id) {
                if violations.count < 5 { violations.append("unsent id=\(id)") }
            }
        }
        #expect(violations.isEmpty, "INV-18 COUNTEREXAMPLE: \(violations)")
    }
}
