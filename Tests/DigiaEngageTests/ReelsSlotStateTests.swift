import CoreGraphics
import Testing

@testable import DigiaEngage

/// The rules of the `inSlot` player that carry real logic (reels plan R41, D16; port of Android `ReelsInSlotPlayerTest`'s rule
/// cases): when the slot plays, who holds the slot turn, what a tap does, and which drags the slot's pager takes.
@MainActor
@Suite("Reels inSlot rules", .tags(.unit, .canvas))
struct ReelsSlotStateTests {
    private func slot(_ turn: ReelsSlotTurn, metered: Bool = false) -> ReelsSlotState {
        let state = ReelsSlotState(turn: turn)
        state.metered = metered
        return state
    }

    private func visible(_ state: ReelsSlotState) {
        state.exposed = true
        state.covered = false
    }

    // Fails if any of the conditions stops stopping the slot (`wantsToPlay`): not half visible (or the app in the background,
    // which the exposure includes), covered, or a metered link not yet tapped (D6, D16).
    @Test("the slot plays only when exposed, uncovered and started")
    func playsOnlyWhenAllClear() {
        let state = slot(ReelsSlotTurn())
        #expect(!state.active, "not exposed: no player")
        state.exposed = true
        #expect(state.active)
        state.covered = true
        #expect(!state.active, "covered")
        state.covered = false
        state.exposed = false
        #expect(!state.active, "scrolled below half, or the app in the background")
        state.exposed = true
        #expect(state.active, "and it comes back")
    }

    // Fails if a metered link plays before a tap (`started`), or the first tap does not start it for good.
    @Test("a metered slot shows the poster until the first tap, which starts it")
    func meteredWaitsForATap() {
        let state = slot(ReelsSlotTurn(), metered: true)
        visible(state)
        #expect(!state.started && !state.active)
        #expect(state.tap() == false, "it was not playing before the tap")
        #expect(state.started && state.active)
        state.metered = false
        state.metered = true
        #expect(state.active, "once tapped it stays started")
    }

    // Fails if two slots can play at once (the turn): the second would hold up to three more players past the pool's size.
    // The slot that wanted first keeps the turn until it stops wanting, then the other takes it.
    @Test("one slot plays at a time; the turn passes when the holder is no longer exposed")
    func oneSlotAtATime() async {
        let turn = ReelsSlotTurn()
        let first = slot(turn), second = slot(turn)
        visible(first)
        visible(second)
        #expect(first.active && !second.active)

        first.exposed = false
        await Task.yield()
        await Task.yield()
        #expect(!first.active && second.active, "the second takes the turn when the first scrolls away")
    }

    // Fails if a tap on a visible slot that does not hold the turn is ignored (D16a-r1-04): its sound would toggle with no
    // player. The tap takes the turn, and the other slot goes idle (it resumes where it was when it gets the turn back).
    @Test("a tap on an idle visible slot takes the turn")
    func tapTakesTheTurn() {
        let turn = ReelsSlotTurn()
        let first = slot(turn), second = slot(turn)
        visible(first)
        visible(second)

        second.tap()

        #expect(second.active && !first.active)
    }

    // Fails if a slot that is not visible can take the turn with a tap (`eligible`): a covered slot would take the players
    // of the one that is on screen.
    @Test("a tap on a covered slot does not take the turn")
    func coveredTapDoesNotTake() {
        let turn = ReelsSlotTurn()
        let first = slot(turn), second = slot(turn)
        visible(first)
        visible(second)
        second.covered = true

        second.tap()

        #expect(first.active && !second.active)
    }

    // Fails if the slot's pager traps a drag the host should have (`pagerTakesDrag`): at the first reel a drag down, at the
    // last reel a drag up, a horizontal drag, and any drag of a one-reel slot belong to the host (D16, O30).
    @Test("the pager takes a vertical drag only when it can move that way")
    func pagerDragRule() {
        let take = ReelsPagerCollectionView.pagerTakesDrag
        let down = CGPoint(x: 0, y: 20), up = CGPoint(x: 0, y: -20), sideways = CGPoint(x: 30, y: 10)
        // Three reels of 100: offsets 0, 100, 200.
        #expect(!take(down, 0, 200), "first reel, finger down: the host's")
        #expect(take(up, 0, 200), "first reel, finger up: the next reel")
        #expect(take(down, 100, 200) && take(up, 100, 200), "interior: both ways")
        #expect(take(down, 200, 200), "last reel, finger down: the previous reel")
        #expect(!take(up, 200, 200), "last reel, finger up: the host's")
        #expect(!take(sideways, 100, 200), "a horizontal drag is a horizontal parent's")
        #expect(!take(down, 0, 0) && !take(up, 0, 0), "one reel: the page is never trapped")
    }
}
