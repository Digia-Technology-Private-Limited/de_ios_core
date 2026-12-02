import Foundation
import Testing

@testable import DigiaEngage

// INV-20 — Timers fire only for the arming load, while still loading.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/GameBridge.swift:124-140
//   (beginLoading re-enters loading with a fresh generation;
//   cancelReadyTimer invalidates the armed timer), :215-230 (ready/load timers
//   close only when the generation matches and the state is still loading),
//   :37-64 (ready 5 s, load 15 s, stuck-http watchdog 30 s, device-facts poll 5 s).
//
// Claim: readyTimeoutSeconds is 5, loadTimeoutSeconds 15, httpWatchdogSeconds 30,
//   deviceFactsPollSeconds 5; a timeout with a stale generation never fires; a
//   timeout after ready, after close, or after cancelReadyTimer never fires; the
//   load timer reports loadTimeout and the ready timer readyTimeout; at most one
//   of onClosed/onFailed ever fires.
// Proof: constant pins + generation-matrix tests + 10,000-case lockstep fuzz
//   over begin/cancel/ready/close/fire interleavings against a generation model.
// Verdict: PROVEN (machine check below).

@Suite("INV-20 bridge timers fire only for the arming load", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv20BridgeTimers {
    private func readyMsg() -> String {
        String(data: try! JSONSerialization.data(
            withJSONObject: ["type": "ready", "payload": [:] as [String: Any]]), encoding: .utf8)!
    }

    @Test("timer budgets match the cross-stack contract")
    func timerConstants() {
        #expect(GameBridge.readyTimeoutSeconds == 5.0)
        #expect(GameBridge.loadTimeoutSeconds == 15.0)
        #expect(GameBridge.httpWatchdogSeconds == 30.0)
        #expect(GameBridge.deviceFactsPollSeconds == 5.0)
    }

    @Test("stale generations never fire")
    func staleGenerationsNoOp() {
        let bridge = GameBridge()
        var failed: GameFailureReason?
        bridge.onFailed = { failed = $0 }
        let stale = bridge.beginLoading()
        let current = bridge.beginLoading()
        bridge.loadTimeoutFired(generation: stale)
        bridge.readyTimeoutFired(generation: stale)
        #expect(bridge.state == .loading)
        #expect(failed == nil)
        bridge.readyTimeoutFired(generation: current)
        #expect(failed == .readyTimeout)
    }

    @Test("load and ready timers report their own reason")
    func timerReasons() {
        for (fire, expected): ((GameBridge, Int) -> Void, GameFailureReason) in [
            ({ $0.loadTimeoutFired(generation: $1) }, .loadTimeout),
            ({ $0.readyTimeoutFired(generation: $1) }, .readyTimeout),
        ] {
            let bridge = GameBridge()
            var failed: GameFailureReason?
            bridge.onFailed = { failed = $0 }
            let gen = bridge.beginLoading()
            fire(bridge, gen)
            #expect(failed == expected)
        }
    }

    @Test("a timer after ready, after close, or after cancel is a no-op")
    func timerDisarms() {
        let afterReady = GameBridge()
        var failed1: GameFailureReason?
        afterReady.onFailed = { failed1 = $0 }
        let g1 = afterReady.beginLoading()
        afterReady.receive(readyMsg())
        afterReady.readyTimeoutFired(generation: g1)
        afterReady.loadTimeoutFired(generation: g1)
        #expect(failed1 == nil)
        #expect(afterReady.state == .idle)

        let afterCancel = GameBridge()
        var failed2: GameFailureReason?
        afterCancel.onFailed = { failed2 = $0 }
        let g2 = afterCancel.beginLoading()
        afterCancel.cancelReadyTimer()
        afterCancel.readyTimeoutFired(generation: g2)
        afterCancel.loadTimeoutFired(generation: g2)
        #expect(failed2 == nil)
        #expect(afterCancel.state == .loading)
    }

    @Test("10k interleavings lockstep a generation model; closed/failed exclusive")
    func fuzzTimerLockstep() {
        var rng = InvProofRng(seed: 0x2011)
        let ready = readyMsg()
        var violations: [String] = []
        for i in 0..<10_000 {
            let bridge = GameBridge()
            var failedCount = 0
            var closedCount = 0
            bridge.onFailed = { _ in failedCount += 1 }
            bridge.onClosed = { closedCount += 1 }
            // Model mirrors the bridge's generation counter and state.
            var gen = 0
            var state = GameBridge.State.loading
            var gens: [Int] = []
            var current = 0
            current = bridge.beginLoading(); gen += 1; gens.append(gen)
            for _ in 0..<rng.range(1, 9) {
                switch rng.bound(6) {
                case 0:
                    // The watchdog never re-arms after terminal; mirror that.
                    if state != .closed {
                        current = bridge.beginLoading(); gen += 1; gens.append(gen)
                        state = .loading
                    }
                case 1:
                    bridge.cancelReadyTimer(); gen += 1
                case 2:
                    bridge.receive(ready)
                    if state == .loading { state = .idle }
                case 3:
                    bridge.close()
                    if state != .closed { state = .closed }
                case 4:
                    let g = rng.bool() ? current : rng.pick(gens + [current + 7, 0])
                    bridge.readyTimeoutFired(generation: g)
                    if g == gen, state == .loading {
                        state = .closed
                    }
                default:
                    let g = rng.bool() ? current : rng.pick(gens + [current + 7, 0])
                    bridge.loadTimeoutFired(generation: g)
                    if g == gen, state == .loading {
                        state = .closed
                    }
                }
            }
            var problems: [String] = []
            if bridge.state != state { problems.append("state=\(bridge.state) model=\(state)") }
            if closedCount > 1 { problems.append("closed x\(closedCount)") }
            if failedCount > 1 { problems.append("failed x\(failedCount)") }
            if closedCount == 1, failedCount == 1 { problems.append("both fired") }
            if state == .closed, failedCount == 1, closedCount == 1 { problems.append("both fired") }
            if state != .closed, failedCount + closedCount != 0 {
                problems.append("terminal without close")
            }
            if !problems.isEmpty, violations.count < 5 {
                violations.append("i=\(i) " + problems.joined(separator: " "))
            }
        }
        #expect(violations.isEmpty, "INV-20 COUNTEREXAMPLE: \(violations)")
    }
}
