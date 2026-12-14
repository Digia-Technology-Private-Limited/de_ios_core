import Foundation
import Testing
import UIKit

@testable import DigiaEngage

/// The open watchdog's schedule: the phase timer must fire after its budget and not before, must
/// not fire once the game is ready, closed or failed, and the open wall must fire only for a
/// non-direct open that never became ready. Budgets are shrunk through the init seam; the
/// ordering under test is the production ordering.
@MainActor
@Suite("Game open watchdog schedule", .tags(.unit, .gamification), .serialized)
struct GameOpenWatchdogTests {
    private func request(entry: String) -> GameOpenRequest {
        GameOpenRequest(
            campaignKey: "bill_pay_spin", campaignId: "c1", skinId: "wheel", skinVersion: 2,
            chanceId: "ch-1", testInvocationId: nil, projectId: "p", userId: "u",
            entryFile: URL(fileURLWithPath: "/tmp/index.html"),
            bundleRoot: URL(fileURLWithPath: "/tmp"), showMute: false,
            onClose: nil, onFailure: nil, onCta: nil, onShown: nil, onHttpAnswer: nil,
            onHttpTimeout: nil, onForeground: nil,
            payload: CEPTriggerPayload(cepCampaignId: "cep-1", campaignKey: "bill_pay_spin", cepMetadata: [:]),
            entry: entry)
    }

    private func rig(
        load: TimeInterval = 0.3, ready: TimeInterval = 0.3, wall: TimeInterval = 0.3
    ) -> (GameOpenWatchdog, GameBridge, () -> [GameFailureReason]) {
        let bridge = GameBridge()
        var failures: [GameFailureReason] = []
        bridge.onFailed = { failures.append($0) }
        let watchdog = GameOpenWatchdog(
            bridge: bridge, loadSeconds: load, readySeconds: ready, openWallSeconds: wall)
        return (watchdog, bridge, { failures })
    }

    private func wait(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    // Fails if the phase timer fires early or never: the `Task.sleep` of `loadSeconds` in
    // `armPhase`. Before the budget the bridge is still loading; after it, it closed as a load
    // timeout, once.
    @Test("the load budget closes the game as load_timeout after the limit, not before")
    func loadBudgetBoundary() async throws {
        let (watchdog, bridge, failures) = rig(load: 0.4)
        try #require(UIApplication.shared.applicationState == .active)
        watchdog.arm(request: request(entry: "floating"))
        await wait(0.15)
        #expect(bridge.state == .loading)
        #expect(failures().isEmpty)
        await wait(0.6)
        #expect(bridge.state == .closed)
        #expect(failures() == [.loadTimeout])
        watchdog.cancel()
    }

    // Fails if the page commit stops starting its own budget (`committed ? readySeconds : loadSeconds`
    // in `armPhase`): the ready phase must report
    // ready_timeout, on the shorter budget, and not the load timeout.
    @Test("after the page commits the ready budget applies and reports ready_timeout")
    func readyPhaseAfterCommit() async throws {
        let (watchdog, bridge, failures) = rig(load: 5, ready: 0.3)
        try #require(UIApplication.shared.applicationState == .active)
        watchdog.arm(request: request(entry: "floating"))
        watchdog.signal(.pageCommitted)
        #expect(watchdog.lastPhaseReason == .readyTimeout)
        await wait(0.7)
        #expect(bridge.state == .closed)
        #expect(failures() == [.readyTimeout])
        watchdog.cancel()
    }

    // Fails if `ready`/`closed` stop cancelling the timers (`cancelTimers` / `cancel`): a game that
    // became ready, or was closed, must never be failed later by a stale timer.
    @Test("ready, shown and closed cancel the pending timer before it fires",
          arguments: [GameOpenWatchdog.Event.ready, .shown, .closed, .failed])
    func cancelBeforeFire(event: GameOpenWatchdog.Event) async throws {
        let (watchdog, bridge, failures) = rig(load: 0.3)
        try #require(UIApplication.shared.applicationState == .active)
        watchdog.arm(request: request(entry: "floating"))
        watchdog.signal(event)
        await wait(0.6)
        #expect(failures().isEmpty)
        #expect(bridge.state == .loading)
    }

    // Fails if `cancel()` stops setting `terminal = true`: after `closed`, a host
    // recreation or a foreground return must not arm a fresh timer.
    @Test("after a terminal signal later arms and re-arms are no-ops")
    func terminalIsFinal() async throws {
        let (watchdog, bridge, failures) = rig(load: 0.2)
        try #require(UIApplication.shared.applicationState == .active)
        watchdog.signal(.closed)
        watchdog.arm(request: request(entry: "floating"))
        watchdog.signal(.hostRecreated)
        watchdog.signal(.becameActive)
        await wait(0.5)
        #expect(failures().isEmpty)
        #expect(bridge.state == .loading)
    }

    // Fails if the wall stops being skipped for a direct entry (the `entry != direct` guard in
    // `armOpenWall`): the coordinator owns a direct open's window, a second timer would double-fail.
    // Also fails if a non-direct open's wall never fires `onOpenTimeout`.
    @Test("the open wall fires for a floating open and never for a direct one")
    func openWallSkipsDirect() async throws {
        let floating = rig(load: 5, wall: 0.2)
        var floatingFired = 0
        floating.0.onOpenTimeout = { floatingFired += 1 }
        floating.0.arm(request: request(entry: "floating"))
        let direct = rig(load: 5, wall: 0.2)
        var directFired = 0
        direct.0.onOpenTimeout = { directFired += 1 }
        direct.0.arm(request: request(entry: "direct"))
        await wait(0.6)
        #expect(floatingFired == 1)
        #expect(directFired == 0)
        floating.0.cancel()
        direct.0.cancel()
    }

    // Fails if `ready` stops disarming the wall (`cancelTimers` cancelling `openItem`): a game that
    // showed in time must not be failed open_timeout when the wall elapses.
    @Test("a ready game's open wall never fires")
    func readyDisarmsTheWall() async throws {
        let (watchdog, _, _) = rig(load: 5, wall: 0.2)
        var fired = 0
        watchdog.onOpenTimeout = { fired += 1 }
        watchdog.arm(request: request(entry: "floating"))
        watchdog.signal(.ready)
        await wait(0.5)
        #expect(fired == 0)
        watchdog.cancel()
    }

    // Fails if a re-arm for the same open stacks a second wall (the `openItem == nil` guard in
    // `armOpenWall`): a host recreation would fire the timeout twice.
    @Test("re-arming the same open keeps one wall")
    func rearmKeepsOneWall() async throws {
        let (watchdog, _, _) = rig(load: 5, wall: 0.2)
        var fired = 0
        watchdog.onOpenTimeout = { fired += 1 }
        let open = request(entry: "floating")
        watchdog.arm(request: open)
        watchdog.arm(request: open)
        watchdog.arm(request: open)
        await wait(0.6)
        #expect(fired == 1)
        watchdog.cancel()
    }
}
