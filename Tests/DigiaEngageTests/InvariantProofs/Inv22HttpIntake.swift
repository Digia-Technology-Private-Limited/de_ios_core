import Foundation
import Testing

@testable import DigiaEngage

// INV-22 — The http intake forwards method/path verbatim and never strands a call.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/GameBridge.swift:204-210
//   (a request the bridge cannot answer — no usable id — is dropped, except an
//   id-less http which is silently ignored, never a drop), :317-329 (parse:
//   http needs an id, the body must be an object, method and path ride verbatim
//   — even blank — so the presenter rejects them with health).
//
// Claim: an http message with an id always yields exactly one typed request or
//   exactly one bad_request reply; method and path arrive verbatim (blank stays
//   blank); a non-object body rejects; an id-less http never runs, never
//   replies, and never reports a drop.
// Proof: verbatim table + body-shape table + id-less silence sweep + 10,000-case
//   oracle fuzz over (id × method × path × body).
// Verdict: PROVEN (machine check below).

@Suite("INV-22 http intake forwards verbatim, strands nothing", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv22HttpIntake {
    private enum Outcome: Equatable {
        case request(String, String, Bool)
        case reply(String)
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

    private func oracle(id: String?, method: Any?, path: Any?, body: Any?) -> Outcome {
        guard id != nil else { return .silent }
        let m = method as? String ?? ""
        let p = path as? String ?? ""
        if let body, !(body is [String: Any]) { return .reply("bad_request") }
        return .request(m, p, body is [String: Any])
    }

    @Test("method and path ride verbatim, even blank")
    func verbatim() {
        for (method, path) in [("POST", "play"), ("", ""), ("post", "play"), ("GET", ""), ("", "state")] {
            let bridge = GameBridge()
            var got: GameBridgeRequest?
            bridge.onRequest = { got = $0 }
            bridge.receive(msg("http", id: "h", payload: ["method": method, "path": path]))
            guard case .http(let id, let m, let p, let body) = got else {
                Issue.record("http lost for method=\(method) path=\(path)")
                continue
            }
            #expect(id == "h")
            #expect(m == method)
            #expect(p == path)
            #expect(body == nil)
        }
        // A JSON body rides through untouched.
        let bridge = GameBridge()
        var got: GameBridgeRequest?
        bridge.onRequest = { got = $0 }
        bridge.receive(msg("http", id: "h", payload: [
            "method": "POST", "path": "play", "body": ["chanceId": "c", "n": 3],
        ]))
        guard case .http(_, _, _, let body) = got else {
            Issue.record("http body lost")
            return
        }
        #expect((body?["chanceId"] as? String) == "c")
        #expect((body?["n"] as? NSNumber)?.intValue == 3)
    }

    @Test("a non-object body answers bad_request with an id, stays silent without one")
    func nonObjectBody() throws {
        for raw in ["\"str\"", "[1,2]", "42", "null"] {
            let withId = GameBridge()
            var scripts: [String] = []
            withId.onSend = { scripts.append($0) }
            withId.receive("{\"id\":\"h\",\"type\":\"http\",\"payload\":{\"method\":\"POST\",\"path\":\"play\",\"body\":\(raw)}}")
            #expect(scripts.count == 1, "body=\(raw)")
            let firstWithId = try #require(scripts.first)
            let code = try #require(try decode(firstWithId)["payload"] as? [String: Any])
            #expect(code["code"] as? String == "bad_request")

            let withoutId = GameBridge()
            var requests = 0
            var scripts2: [String] = []
            var drops = 0
            withoutId.onRequest = { _ in requests += 1 }
            withoutId.onSend = { scripts2.append($0) }
            withoutId.onDropped = { _, _ in drops += 1 }
            withoutId.receive("{\"type\":\"http\",\"payload\":{\"method\":\"POST\",\"path\":\"play\",\"body\":\(raw)}}")
            #expect(requests == 0)
            #expect(scripts2.isEmpty)
            #expect(drops == 0)
        }
    }

    @Test("an id-less http is silent for every shape, never a drop")
    func idlessSilence() {
        let shapes: [[String: Any]] = [
            [:], ["method": "POST"], ["path": "play"],
            ["method": "POST", "path": "play"],
            ["method": "POST", "path": "play", "body": ["a": 1]],
            ["method": "", "path": ""], ["method": 7, "path": 7],
        ]
        for payload in shapes {
            let bridge = GameBridge()
            var requests = 0
            var scripts: [String] = []
            var drops = 0
            bridge.onRequest = { _ in requests += 1 }
            bridge.onSend = { scripts.append($0) }
            bridge.onDropped = { _, _ in drops += 1 }
            bridge.receive(msg("http", payload: payload))
            #expect(requests == 0, "payload=\(payload)")
            #expect(scripts.isEmpty, "payload=\(payload)")
            #expect(drops == 0, "payload=\(payload)")
            #expect(!bridge.dropNoted, "payload=\(payload)")
        }
    }

    @Test("10k http envelopes match the verbatim oracle")
    func fuzzHttp() throws {
        var rng = InvProofRng(seed: 0x2211)
        let methods: [Any?] = ["GET", "POST", "post", "", "PUT", "DELETE", "GET ", 42, true, nil]
        let paths: [Any?] = ["play", "state", "getRewards", "", "a/b", "grantChance", 42, nil]
        let bodies: [Any?] = [nil, ["chanceId": "c"] as [String: Any], ["a": 1] as [String: Any], "str", [1], 42]
        var violations: [String] = []
        for i in 0..<10_000 {
            let id: String? = rng.bound(4) == 0 ? nil : "h\(i)"
            let method = rng.pick(methods)
            let path = rng.pick(paths)
            let body = rng.pick(bodies)
            var payload: [String: Any] = [:]
            if let method { payload["method"] = method }
            if let path { payload["path"] = path }
            if let body { payload["body"] = body }
            let expected = oracle(id: id, method: method, path: path, body: body)
            let bridge = GameBridge()
            var request: GameBridgeRequest?
            var scripts: [String] = []
            var drops = 0
            bridge.onRequest = { request = $0 }
            bridge.onSend = { scripts.append($0) }
            bridge.onDropped = { _, _ in drops += 1 }
            bridge.receive(msg("http", id: id, payload: payload))
            let actual: Outcome = {
                if case .http(_, let m, let p, let b) = request {
                    return .request(m, p, b != nil)
                }
                if scripts.count == 1,
                   let code = ((try? decode(scripts[0]))?["payload"] as? [String: Any])?["code"] as? String
                {
                    return .reply(code)
                }
                return .silent
            }()
            var match = (actual == expected)
            if case .request(let m, let p, let hasBody) = actual,
               case .request(let em, let ep, let eHas) = expected
            {
                match = (m == em && p == ep && hasBody == eHas && drops == 0)
                if hasBody, case .http(_, _, _, let b) = request {
                    let lhs = NSDictionary(dictionary: b ?? [:])
                    let rhs = NSDictionary(dictionary: (body as? [String: Any]) ?? [:])
                    match = match && lhs.isEqual(to: rhs as! [AnyHashable: Any])
                }
            }
            if case .silent = expected {
                match = (actual == .silent && drops == 0)
            }
            if !match {
                if violations.count < 5 {
                    violations.append("i=\(i) payload=\(payload) want=\(expected) got=\(actual)")
                }
            }
        }
        #expect(violations.isEmpty, "INV-22 COUNTEREXAMPLE: \(violations)")
    }
}
