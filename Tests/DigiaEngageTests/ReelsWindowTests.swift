import Foundation
import Testing

@testable import DigiaEngage
@testable import DigiaVideoEngine

/// Which reels hold a player and what the plan is given (reels plan §6.2: the LOW-memory rule, the plan inputs, the
/// gave-up rule) and which reels keep their heavy content. Port of Android `ReelsWindowTest`.
@Suite("Reels window", .tags(.unit))
struct ReelsWindowTests {
    private func players(_ actions: [StoryDownloadPlan.Action]) -> [Int: PoolPriority] {
        var found: [Int: PoolPriority] = [:]
        for case let .player(index, priority) in actions { found[index] = priority }
        return found
    }

    private func plan(
        _ settled: Int, firstFrame: Bool = false, gaveUp: Bool = false, low: Bool = false, slow: Bool = false,
        rangeSupported: Bool = true, metered: Bool = false
    ) -> [StoryDownloadPlan.Action] {
        ReelsWindow.plan(
            count: 10, settled: settled, firstFrameShown: firstFrame, currentGaveUp: gaveUp, slowNetwork: slow,
            rangeSupported: rangeSupported, metered: metered, lowClass: low)
    }

    /// The pages that may mount a player: the pages the plan holds one for (the settled page always).
    private func mounted(
        _ actions: [StoryDownloadPlan.Action], keep: Set<Int> = [], previous: Set<Int> = []
    ) -> [Int] {
        let pages = ReelsWindow.mountedPages(actions, keepPlayersFor: keep, previous: previous)
        return (0 ..< 10).filter { ReelsWindow.mountsPlayer($0, mounted: pages) }
    }

    // Fails if a neighbour mounts (borrows, prepares, downloads) before the settled reel drew its first frame: the plan
    // holds only that page until then (PRD §6 "neighbour work waits for the first frame").
    @Test("no neighbour mounts before the settled reel's first frame")
    func noNeighbourBeforeFirstFrame() {
        #expect(mounted(plan(5)) == [5])
        #expect(mounted(plan(5, firstFrame: true)) == [4, 5, 6])
        #expect(mounted(plan(0, firstFrame: true)) == [0, 1])
    }

    // Fails if a neighbour mounts where the plan holds no player for it: a slow network (first bytes of the next only)
    // and a server without Range on a slow or metered link (a prepared player reads the whole file).
    @Test("no neighbour mounts on a slow network, or without Range on a metered link")
    func noNeighbourOnSlowOrMeteredNoRange() {
        #expect(mounted(plan(5, firstFrame: true, slow: true)) == [5])
        #expect(mounted(plan(5, firstFrame: true, rangeSupported: false, metered: true)) == [5])
    }

    // Fails if a LOW-memory device mounts the previous page (the pool has two players: page + next only).
    @Test("on a low-memory device only the page and the next one mount, in the plan too")
    func lowClassPageAndNext() {
        let low = plan(5, firstFrame: true, low: true)
        #expect(mounted(low) == [5, 6])
        #expect(players(low) == [5: .viewerPage, 6: .viewerNext])
        #expect(players(plan(5, firstFrame: true))[4] == .viewerPrev)
    }

    // Fails if the pages the driver is told to keep mount although the driver never held them (a settle onto a reel that
    // has not drawn: the plan names only it, and kept pages are only those that were mounted before), or if a kept page
    // that was mounted stops being mounted, which would free the player under the frame still on screen.
    @Test("a kept page mounts only if it was mounted before")
    func keptPageNeedsAPriorMount() {
        let settledNoFrame = plan(5)
        #expect(mounted(settledNoFrame, keep: [4, 6]) == [5])
        #expect(mounted(settledNoFrame, keep: [4, 6], previous: [3, 4]) == [4, 5])
    }

    // Fails if `currentGaveUp` is not passed to the plan: a reel that failed would keep its neighbours waiting for a
    // frame it never draws.
    @Test("a reel that gave up settles the plan like a first frame")
    func gaveUpSettlesThePlan() {
        #expect(Set(players(plan(5)).keys) == [5])
        #expect(Set(players(plan(5, gaveUp: true)).keys) == [4, 5, 6])
        #expect(Set(players(plan(5, firstFrame: true)).keys) == [4, 5, 6])
    }

    // Fails if keepPlayersFor holds the neighbours after the page is settled (a stale hold on the page just left), or
    // drops them before it is (the page just left loses its player under the new page).
    @Test("the neighbours are kept only until the page is settled")
    func keptOnlyUntilSettled() {
        func keep(_ settled: Int = 5, count: Int = 10, frame: Bool = false, gaveUp: Bool = false, low: Bool = false) -> Set<Int> {
            ReelsWindow.keepPlayersFor(count: count, settled: settled, firstFrameShown: frame, currentGaveUp: gaveUp, lowClass: low)
        }
        #expect(keep() == [4, 6])
        #expect(keep(frame: true) == [])
        #expect(keep(gaveUp: true) == [])
        #expect(keep(low: true) == [6])
        #expect(keep(0, count: 2) == [1])
    }

    // Fails if either half of "failed showing or negative-cached link" is dropped, or a link the engine cannot use
    // (a template token) is looked up.
    @Test("the current reel gave up when its showing failed or its link is known bad")
    func currentGaveUp() {
        let bad: (URL) -> Bool = { $0.absoluteString == "https://bad.test/a.mp4" }
        #expect(ReelsWindow.currentGaveUp(showingFailed: true, url: "https://ok.test/a.mp4", knownFailed: bad))
        #expect(ReelsWindow.currentGaveUp(showingFailed: false, url: "https://bad.test/a.mp4", knownFailed: bad))
        #expect(!ReelsWindow.currentGaveUp(showingFailed: false, url: "https://ok.test/a.mp4", knownFailed: bad))
        #expect(!ReelsWindow.currentGaveUp(showingFailed: false, url: "{{video}}", knownFailed: { _ in true }))
    }

    // Fails if a reel within two of the page on screen loses its poster and overlay (a swipe would land on a bare
    // placeholder), or one further away keeps them (the footprint would grow with the reel count). Never for current ±1.
    @Test("only reels more than two away from the page on screen release their heavy content")
    func heavyContentWindow() {
        let released = (0 ..< 20).filter { ReelsWindow.releasesHeavyContent($0, anchor: 10) }
        #expect(released == Array(0 ... 7) + Array(13 ... 19))
        for page in 9 ... 11 { #expect(!ReelsWindow.releasesHeavyContent(page, anchor: 10)) }
        #expect(!ReelsWindow.releasesHeavyContent(8, anchor: 10), "within two: reloaded and ready")
    }

    // Fails if the last warm's measured throughput votes on the reels' player decision again: that 512 KiB warm runs while the
    // reels download too, so it under-reads on a fast link (D21 P2) and the plan used to drop the neighbours' players. Low Data
    // Mode still votes, and the engine's own source (the stories') still sees the measurement.
    @Test("a measured warm does not drop the neighbours' players, Low Data Mode still does")
    func measuredWarmDoesNotDropNeighbourPlayers() {
        let reels = ReelsLinkSource(flags: { (expensive: false, constrained: false) })
        let engine = PathSlowNetworkSource()
        for source in [reels, engine] as [any SlowNetworkSource] {
            source.noteWarm(bytes: 512 * 1024, elapsed: 3.5)  // about 1.2 Mbit/s, read while the reels download too
        }
        #expect(!reels.isSlow)
        #expect(engine.isSlow, "the engine's rule (stories) keeps the measured vote")
        #expect(ReelsLinkSource(flags: { (expensive: false, constrained: true) }).isSlow)
        #expect(!ReelsLinkSource(flags: { (expensive: true, constrained: false) }).isSlow, "mobile data alone is not slow")
        #expect(ReelsLinkSource(flags: { (expensive: true, constrained: false) }).isMetered)
        #expect(players(plan(3, firstFrame: true, slow: reels.isSlow))[4] == .viewerNext)
    }

    private struct FixedNetwork: SlowNetworkSource {
        var isSlow: Bool
        var isMetered = false
    }

    // Fails if the source a reels surface plans with by default is the engine's measuring one (`reelsSlowSource`, used by the
    // full-screen player, its network poll and the slot): a slow warm would flip `isSlow` and give the neighbours' players back
    // again (r1-08). An override (the stories' test hook) is still honoured.
    @Test("a reels surface's own link source ignores a measured warm, and an override is honoured")
    func surfacesPlanWithTheReelsLinkSource() {
        let source = reelsSlowSource(override: nil)
        source.noteWarm(bytes: 512 * 1024, elapsed: 3.5)
        #expect(source is ReelsLinkSource)
        #expect(!source.isSlow)
        #expect(reelsSlowSource(override: FixedNetwork(isSlow: true)).isSlow)
    }
}
