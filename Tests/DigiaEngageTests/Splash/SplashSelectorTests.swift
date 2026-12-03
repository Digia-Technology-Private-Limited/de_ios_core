import Foundation
import Testing

#if canImport(DigiaEngage)
    @testable import DigiaEngage
#endif

/// Guards the splash choice and the cache action. Both are pure, so nothing is faked.
@Suite("Splash selection and cache plan", .tags(.unit, .splash))
struct SplashSelectorTests {
    private func splash(
        _ id: String, key: String? = nil, gated: Bool = false, priority: Int = 600, updatedAt: String? = nil
    ) -> SplashCandidate {
        SplashCandidate(
            id: id, campaignKey: key ?? "key-\(id)", audienceGated: gated, priority: priority, updatedAt: updatedAt)
    }

    @Test("the highest priority wins")
    func highestPriorityWins() {
        // Guards the priority comparison in isBetter.
        let winner = SplashSelector.select([splash("a", priority: 100), splash("b", priority: 900)], eligibleKeys: [])
        #expect(winner?.id == "b")
    }

    @Test("an audience gives no advantage in either direction")
    func audienceHasNoAdvantage() {
        // Guards that isBetter never looks at audienceGated.
        let everyone = splash("everyone", priority: 800)
        let members = splash("members", key: "m", gated: true, priority: 600)
        #expect(SplashSelector.select([everyone, members], eligibleKeys: ["m"])?.id == "everyone")
        let boosted = splash("members", key: "m", gated: true, priority: 900)
        #expect(SplashSelector.select([everyone, boosted], eligibleKeys: ["m"])?.id == "members")
    }

    @Test("an audience splash needs its key in the eligible list")
    func audienceNeedsEligibility() {
        // Guards the eligibility filter: the same list, with and without the key.
        let members = splash("members", key: "m", gated: true, priority: 900)
        let everyone = splash("everyone", priority: 100)
        #expect(SplashSelector.select([members, everyone], eligibleKeys: ["other"])?.id == "everyone")
        #expect(SplashSelector.select([members, everyone], eligibleKeys: [])?.id == "everyone")
        #expect(SplashSelector.select([members], eligibleKeys: []) == nil)
    }

    @Test("a priority tie goes to the newest updatedAt, then the smaller id")
    func tieBreak() {
        // Guards the tie-break order in isBetter: date first, id last.
        let older = splash("a", updatedAt: "2026-01-01T00:00:00.000Z")
        let newer = splash("z", updatedAt: "2026-02-01T00:00:00.000Z")
        #expect(SplashSelector.select([older, newer], eligibleKeys: [])?.id == "z")
        let sameA = splash("a", updatedAt: "2026-02-01T00:00:00Z")
        let sameB = splash("b", updatedAt: "2026-02-01T00:00:00Z")
        #expect(SplashSelector.select([sameB, sameA], eligibleKeys: [])?.id == "a")
        // Plain byte order: uppercase sorts before lowercase.
        #expect(SplashSelector.select([splash("b"), splash("B")], eligibleKeys: [])?.id == "B")
    }

    @Test("a missing or unreadable updatedAt counts as oldest")
    func unreadableDateLoses() {
        // Guards the parse fallback to distantPast.
        let dated = splash("z", updatedAt: "2020-01-01T00:00:00Z")
        #expect(SplashSelector.select([splash("a", updatedAt: "yesterday"), dated], eligibleKeys: [])?.id == "z")
        #expect(SplashSelector.select([splash("a"), dated], eligibleKeys: [])?.id == "z")
    }

    @Test("a missing or bad priority reads as 600")
    func defaultPriority() {
        // Guards SplashSelector.priority(from:): only a real number counts.
        #expect(SplashSelector.priority(from: nil) == 600)
        #expect(SplashSelector.priority(from: "900") == 600)
        #expect(SplashSelector.priority(from: true) == 600)
        #expect(SplashSelector.priority(from: NSNumber(value: 900)) == 900)
    }

    @Test("no candidates gives none")
    func none() {
        #expect(SplashSelector.select([], eligibleKeys: ["x"]) == nil)
    }

    // MARK: Cache action

    private func stored(_ id: String = "a", _ updatedAt: String? = "t1", owner: String? = nil) -> SplashCachePlan.Stored {
        .init(id: id, updatedAt: updatedAt, ownerUserId: owner)
    }

    @Test("same id and updatedAt keeps, a change of either downloads")
    func invalidation() {
        // Guards the id and updatedAt equality check in decide.
        let winner = splash("a", updatedAt: "t1")
        func plan(_ s: SplashCachePlan.Stored?) -> SplashCacheAction {
            SplashCachePlan.decide(winner: winner, stored: s, ownerNow: nil, deferSelection: false)
        }
        #expect(plan(stored("a", "t1")) == .keep)
        #expect(plan(stored("a", "t0")) == .download)
        #expect(plan(stored("other", "t1")) == .download)
        #expect(plan(nil) == .download)
    }

    @Test("no winner clears what is stored")
    func noWinnerClears() {
        #expect(SplashCachePlan.decide(winner: nil, stored: stored(), ownerNow: nil, deferSelection: false) == .clear)
        #expect(SplashCachePlan.decide(winner: nil, stored: nil, ownerNow: nil, deferSelection: false) == .keep)
    }

    @Test("the defer rule keeps the cache whatever the selection says")
    func deferKeeps() {
        // Guards the first line of decide: an identified user with no context must not lose the cache.
        #expect(SplashCachePlan.decide(winner: nil, stored: stored(), ownerNow: "u", deferSelection: true) == .keep)
        #expect(SplashCachePlan.decide(winner: splash("b"), stored: stored(), ownerNow: "u", deferSelection: true) == .keep)
    }

    @Test("an audience splash chosen for another user is downloaded again")
    func ownerChange() {
        // Guards the owner comparison: a splash with no audience is not owned.
        let gated = splash("a", key: "m", gated: true, updatedAt: "t1")
        #expect(SplashCachePlan.decide(winner: gated, stored: stored(owner: "u1"), ownerNow: "u2", deferSelection: false) == .download)
        #expect(SplashCachePlan.decide(winner: gated, stored: stored(owner: "u1"), ownerNow: "u1", deferSelection: false) == .keep)
        let open = splash("a", updatedAt: "t1")
        #expect(SplashCachePlan.decide(winner: open, stored: stored(owner: "u1"), ownerNow: "u2", deferSelection: false) == .keep)
    }
}
