import Testing
@testable import DigiaEngage

/// `Action.openReels { index }` (reels plan A3/I3, P7): how the authored index reads, and which reel a
/// tap opens when it is out of range. Port of Android `OpenReelsActionParseTest` and `ReelsOpenIndexTest`.
@Suite("Reels open action", .tags(.unit, .actions))
struct ReelsActionTests {
    private func parse(_ data: [String: Any]?) -> [EngageAction] {
        var step: [String: Any] = ["type": "Action.openReels"]
        if let data { step["data"] = data }
        return EngageActionParser().parse(["steps": [step]])
    }

    // Unlike `Action.showStory`, a negative index is kept as authored: the clamp logs it.
    @Test("the authored index is kept, and a missing or unreadable one is 0")
    func authoredIndex() {
        #expect(parse(["index": 3]) == [.openReels(3)])
        #expect(parse(["index": -2]) == [.openReels(-2)])
        #expect(parse(["index": "4"]) == [.openReels(4)])
        #expect(parse([:]) == [.openReels(0)])
        #expect(parse(nil) == [.openReels(0)])
        #expect(parse(["index": "second"]) == [.openReels(0)])
    }

    @Test("an out-of-range index opens the nearest valid reel", arguments: [
        (requested: 2, count: 5, opens: 2),
        (requested: 0, count: 5, opens: 0),
        (requested: 4, count: 5, opens: 4),
        (requested: 5, count: 5, opens: 4),
        (requested: 99, count: 5, opens: 4),
        (requested: -1, count: 5, opens: 0),
        (requested: -5, count: 5, opens: 0),
        (requested: Int.max, count: 5, opens: 4),
        (requested: Int.min, count: 5, opens: 0),
        (requested: 3, count: 1, opens: 0),
        (requested: 3, count: 0, opens: 0),
    ])
    func clamp(requested: Int, count: Int, opens: Int) {
        #expect(ReelsOpenIndex.resolve(requested, reelCount: count) == opens)
    }
}
