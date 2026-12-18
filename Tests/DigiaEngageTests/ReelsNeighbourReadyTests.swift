import Foundation
import Testing

@testable import DigiaEngage

/// The `neighbour_ready_at_swipe` telemetry (D21): the ordering of a reel's first frame and the drag, and the line.
/// Port of Android `ReelsNeighbourReadyTest`.
@MainActor
@Suite("Reels neighbour ready", .tags(.unit))
struct ReelsNeighbourReadyTests {
    private final class Clock { var now: Int64 = 0 }

    private func tracker(_ clock: Clock, start: Int = 4) -> ReelsNeighbourReadyTracker {
        ReelsNeighbourReadyTracker(startPage: start, clock: { clock.now })
    }

    private func settle(_ t: ReelsNeighbourReadyTracker, _ clock: Clock, at: Int64, page: Int) -> ReelsNeighbourReadyRecord? {
        clock.now = at
        return t.onSettle(page: page, deviceClass: "MID") { _ in .ok }
    }

    // Fails if a first frame that arrives after the drag started (or never) counts as ready, or one before it does not.
    @Test("the landing reel is ready only if its first frame came before the drag")
    func readyOnlyIfTheFrameCameBeforeTheDrag() {
        let clock = Clock()
        let t = tracker(clock)
        clock.now = 100; t.onFirstFrame(5)
        clock.now = 200; t.onMoveStart()
        let ready = settle(t, clock, at: 500, page: 5)
        #expect(ready?.ready == true)
        #expect(ready?.frameVsDragMs == -100)
        #expect(ready?.frameVsSettleMs == -400)

        clock.now = 600; t.onMoveStart()
        clock.now = 700; t.onFirstFrame(6)
        let late = settle(t, clock, at: 900, page: 6)
        #expect(late?.ready == false)
        #expect(late?.frameVsDragMs == 100)
        #expect(late?.frameVsSettleMs == -200)

        clock.now = 1_000; t.onMoveStart()
        let none = settle(t, clock, at: 1_200, page: 7)
        #expect(none?.ready == false)
        #expect(none?.frameVsSettleMs == nil)
    }

    // Fails if a drag that springs back to the page it left logs, or a lost frame still counts.
    @Test("a spring-back is no swipe and a lost frame is not ready")
    func springBackAndLostFrame() {
        let clock = Clock()
        let t = tracker(clock)
        clock.now = 10; t.onFirstFrame(5)
        clock.now = 20; t.onMoveStart()
        #expect(settle(t, clock, at: 30, page: 4) == nil)
        clock.now = 40; t.onFrameLost(5); t.onMoveStart()
        #expect(settle(t, clock, at: 50, page: 5)?.ready == false)
    }

    // Fails if the formatter changes shape (the text is the same on Android) or the hold reason stops following the plan's rules
    // in their order.
    @Test("the line and the hold reason")
    func lineAndHoldReason() {
        let record = ReelsNeighbourReadyRecord(
            page: 5, from: 4, ready: true, frameVsDragMs: -2400, frameVsSettleMs: -2600, deviceClass: "MID", hold: .ok)
        #expect(
            reelsNeighbourReadyLog(record)
                == "neighbour_ready_at_swipe (page=5, from=4, dir=next, ready=true, frameVsDragMs=-2400, frameVsSettleMs=-2600, class=MID, hold=ok)")
        #expect(
            reelsNeighbourReadyLog(ReelsNeighbourReadyRecord(
                page: 3, from: 4, ready: false, frameVsDragMs: nil, frameVsSettleMs: nil, deviceClass: "LOW", hold: .low))
                == "neighbour_ready_at_swipe (page=3, from=4, dir=prev, ready=false, frameVsDragMs=none, frameVsSettleMs=none, class=LOW, hold=LOW)")
        #expect(reelsNeighbourHold(held: true, leftPageHadFirstFrame: true, slow: true, lowClass: true, backwards: true) == .ok)
        #expect(reelsNeighbourHold(held: false, leftPageHadFirstFrame: false, slow: true, lowClass: true, backwards: true) == .firstFramePending)
        #expect(reelsNeighbourHold(held: false, leftPageHadFirstFrame: true, slow: true, lowClass: true, backwards: true) == .slow)
        #expect(reelsNeighbourHold(held: false, leftPageHadFirstFrame: true, slow: false, lowClass: true, backwards: true) == .low)
        #expect(reelsNeighbourHold(held: false, leftPageHadFirstFrame: true, slow: false, lowClass: true, backwards: false) == .other)
    }
}
