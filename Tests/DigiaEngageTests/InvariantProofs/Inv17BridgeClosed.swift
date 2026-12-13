import Foundation
import Testing

@testable import DigiaEngage

// INV-17 — Close is terminal and exactly-once; every pending request settles `closed` once.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/GameBridge.swift:144
//   (receive ignores everything once closed), :224-230 (a timeout fires only for
//   the arming generation while still loading), :234-239 (close: first call wins
//   and fails every pending id as `closed`), :242-264 (answer/fail after close
//   are silent; pending ids fail in sorted id order).
//
// Claim: after close, receive/answer/fail/timeout change nothing and send
//   nothing; onClosed fires exactly once; a timeout close fires onFailed exactly
//   once and never onClosed; every id still owed an answer at close gets exactly
//   one `error closed`, in sorted id order; late answers are dropped.
// Proof: terminal-state matrix (loading/idle × close/close, timeout-then-close,
//   close-then-timeout) + pending-settlement sweep + 10,000-case fuzz over
//   send/answer/fail/close interleavings against a pending-set model.
// Verdict: PROVEN (machine check below).

@Suite("INV-17 bridge close is terminal and exactly-once", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv17BridgeClosed {
    private func msg(_ type: String, id: String? = nil, payload: [String: Any] = [:]) -> String {
        var object: [String: Any] = ["type": type, "payload": payload]
        if let id { object["id"] = id }
        return String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
    }

    private func http(_ id: String) -> String {
        msg("http", id: id, payload: ["method": "POST", "path": "play", "body": ["chanceId": "c"]])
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

    private func decodedIds(_ scripts: [String]) throws -> [String] {
        try scripts.map { script in
            let message = try decode(script)
            return try #require(message["id"] as? String)
        }
    }

    @Test("close from loading or idle lands once, then everything is ignored")
    func closeLandsOnce() {
        for makeReady in [false, true] {
            let bridge = GameBridge()
            if makeReady { bridge.receive(msg("ready")) }
            var closedCount = 0
            var readyCount = 0
            var requests = 0
            bridge.onClosed = { closedCount += 1 }
            bridge.onReady = { _ in readyCount += 1 }
            bridge.onRequest = { _ in requests += 1 }
            bridge.close()
            bridge.close()
            bridge.receive(msg("ready"))
            bridge.receive(http("1"))
            // Guards the `state != .closed` checks in close and receive.
            #expect(bridge.state == .closed)
            #expect(closedCount == 1)
            #expect(readyCount == 0)
            #expect(requests == 0)
        }
    }

    @Test("a timeout close reports failure, and a later close stays silent")
    func timeoutThenClose() {
        for reason in [GameFailureReason.readyTimeout, GameFailureReason.loadTimeout] {
            let bridge = GameBridge()
            var failed: GameFailureReason?
            var closedCount = 0
            bridge.onFailed = { failed = $0 }
            bridge.onClosed = { closedCount += 1 }
            let gen = bridge.beginLoading()
            if reason == .readyTimeout {
                bridge.readyTimeoutFired(generation: gen)
            } else {
                bridge.loadTimeoutFired(generation: gen)
            }
            bridge.close()
            // Guards timeoutFired: the failure fires once, close after it is a no-op.
            #expect(bridge.state == .closed)
            #expect(failed == reason)
            #expect(closedCount == 0)
        }
    }

    @Test("close disarms a pending timer")
    func closeThenTimeout() {
        let bridge = GameBridge()
        var failed: GameFailureReason?
        var closedCount = 0
        bridge.onFailed = { failed = $0 }
        bridge.onClosed = { closedCount += 1 }
        let gen = bridge.beginLoading()
        bridge.close()
        bridge.readyTimeoutFired(generation: gen)
        bridge.loadTimeoutFired(generation: gen)
        #expect(failed == nil)
        #expect(closedCount == 1)
    }

    @Test("close while closed drops malformed input without a health event")
    func garbageAfterCloseIsSilent() {
        let bridge = GameBridge()
        var drops = 0
        bridge.onDropped = { _, _ in drops += 1 }
        bridge.close()
        bridge.receive("not json at all")
        bridge.receive(String(repeating: "x", count: GameBridge.maxMessageBytes + 1))
        bridge.receive(nil)
        #expect(!bridge.dropNoted)
        #expect(drops == 0)
    }

    @Test("every pending id fails closed exactly once, in sorted order")
    func pendingSettlesClosedSorted() throws {
        let bridge = GameBridge()
        var scripts: [String] = []
        bridge.onSend = { scripts.append($0) }
        for id in ["z", "a", "m"] { bridge.receive(http(id)) }
        bridge.answer(id: "m", payload: [:])
        bridge.fail(id: "gone", code: .badRequest, message: "x")
        let preClose = scripts.count
        bridge.close()
        let closedScripts = Array(scripts.dropFirst(preClose))
        // Only a and z were still owed an answer, sorted.
        #expect(try decodedIds(closedScripts) == ["a", "z"])
        for script in closedScripts {
            let payload = try #require(try decode(script)["payload"] as? [String: Any])
            #expect(payload["code"] as? String == GameBridgeError.closed.rawValue)
        }
        // Late answers are silent.
        bridge.answer(id: "a", payload: [:])
        bridge.fail(id: "z", code: .badRequest, message: "x")
        #expect(scripts.count == preClose + closedScripts.count)
    }

    @Test("10k interleavings: close stays terminal, pending settles closed once")
    func fuzzCloseTerminal() throws {
        var rng = InvProofRng(seed: 0x1711)
        var violations: [String] = []
        for i in 0..<10_000 {
            let bridge = GameBridge()
            var scripts: [String] = []
            var requests = 0
            var closedCount = 0
            var failedCount = 0
            bridge.onSend = { scripts.append($0) }
            bridge.onRequest = { _ in requests += 1 }
            bridge.onClosed = { closedCount += 1 }
            bridge.onFailed = { _ in failedCount += 1 }

            let gen = bridge.beginLoading()
            let n = rng.range(1, 6)
            var sent: [String] = []
            for k in 0..<n {
                let id = "c\(i)-k\(k)"
                sent.append(id)
                bridge.receive(http(id))
            }
            // Never-pending notifications with ids: no reply, no pending.
            bridge.receive(msg("ready", id: "r\(i)"))
            bridge.receive(msg("log", payload: ["level": "info"]))
            bridge.receive(msg("haptics", payload: ["style": "nope"]))
            var pending = Set(sent)
            for id in sent where rng.bool() {
                if rng.bool() { bridge.answer(id: id, payload: [:]) }
                else { bridge.fail(id: id, code: .badRequest, message: "x") }
                pending.remove(id)
            }
            let preClose = scripts.count
            bridge.close()
            bridge.close()
            for id in sent {
                bridge.answer(id: id, payload: [:])
                bridge.fail(id: id, code: .badRequest, message: "x")
                bridge.receive(http("late-\(id)"))
            }
            bridge.receive(msg("ready"))
            bridge.readyTimeoutFired(generation: gen)
            bridge.loadTimeoutFired(generation: gen + 99)

            var problems: [String] = []
            if closedCount != 1 { problems.append("closed=\(closedCount)") }
            if failedCount != 0 { problems.append("failed=\(failedCount)") }
            if requests != n { problems.append("requests=\(requests) sent=\(n)") }
            if bridge.state != .closed { problems.append("state=\(bridge.state)") }
            let closedScripts = Array(scripts.dropFirst(preClose))
            let ids = (try? decodedIds(closedScripts)) ?? ["<decode-failed>"]
            if ids != pending.sorted() {
                problems.append("settled=\(ids) pending=\(pending.sorted())")
            }
            if scripts.count != preClose + pending.count {
                problems.append("scripts=\(scripts.count) preClose=\(preClose) pending=\(pending.count)")
            }
            if !problems.isEmpty, violations.count < 5 {
                violations.append("i=\(i) " + problems.joined(separator: " "))
            }
        }
        #expect(violations.isEmpty, "INV-17 COUNTEREXAMPLE: \(violations)")
    }
}
