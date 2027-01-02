import Foundation
internal import DigiaVideoEngine

/// Which reels hold a real player, at which pool rank, what the download plan is given and which reels keep their
/// heavy content (reels plan I5; port of Android `ReelsWindow` plus the iOS memory rule). Pure functions, no view.
/// Every input is the *settled* page, never the page the pager is passing.
enum ReelsWindow {
    /// Whether `page` mounts a real player (otherwise it shows its poster): only when the *current* plan holds a
    /// player for it (`mounted`), the settled page included. Where the plan holds none (before the settled reel's
    /// first frame, on a slow network, for a server without Range on a slow or metered link, or the previous page
    /// on a LOW-memory device) a dragged-in neighbour shows its poster, and no player is borrowed, prepared or
    /// downloaded outside the plan.
    static func mountsPlayer(_ page: Int, mounted: Set<Int>) -> Bool { mounted.contains(page) }

    /// The pages that may mount a player, from the plan just handed to the driver: the pages of its `.player`
    /// actions (the plan always names the settled page), plus the pages the driver was told to keep that were
    /// mounted before (`previous`), because the driver keeps only holders it already had. It is published after
    /// the driver's `update`, so a page mounts once the driver has freed the old holds.
    static func mountedPages(
        _ actions: [StoryDownloadPlan.Action], keepPlayersFor keep: Set<Int>, previous: Set<Int>
    ) -> Set<Int> {
        var pages = keep.intersection(previous)
        for case let .player(index, _) in actions { pages.insert(index) }
        return pages
    }

    /// The pool rank a mounted `page` holds, from its place beside the settled page.
    static func rank(for page: Int, settled: Int) -> PoolPriority {
        if page == settled { return .viewerPage }
        return page < settled ? .viewerPrev : .viewerNext
    }

    /// Whether the settled reel will never draw a frame, so the neighbours must not wait for one: its showing failed,
    /// or its link is in the session negative cache (a 4xx or invalid link that failed before, on any surface).
    /// `knownFailed` is the pool's `recordedFailure(for:) != nil`.
    /// An image reel (`url` nil) gives up only through its own failure, never the video negative cache (D17).
    static func currentGaveUp(showingFailed: Bool, url: String?, knownFailed: (URL) -> Bool) -> Bool {
        if showingFailed { return true }
        guard let url, let usable = mediaUsableURL(url) else { return false }
        return knownFailed(usable)
    }

    /// The plan for the settled page: the engine's plan with the "gave up" overload, and on a LOW-memory device
    /// without the hold on the previous page (page + next only). A reel is a video unless its page is in `images` (D17): the plan
    /// gives an image a whole-file warm, never a player.
    static func plan(
        count: Int, settled: Int, firstFrameShown: Bool, currentGaveUp: Bool,
        slowNetwork: Bool, rangeSupported: Bool, metered: Bool, lowClass: Bool, images: Set<Int> = []
    ) -> [StoryDownloadPlan.Action] {
        let planned = StoryDownloadPlan.plan(
            stories: (0 ..< max(count, 0)).map { StoryDownloadPlan.Item(isVideo: !images.contains($0)) },
            currentIndex: settled, firstFrameShown: firstFrameShown, slowNetwork: slowNetwork,
            rangeSupported: rangeSupported, meteredNetwork: metered, currentGaveUp: currentGaveUp)
        guard lowClass else { return planned }
        return planned.filter { action in
            if case let .player(index, _) = action { return index >= settled }
            return true
        }
    }

    /// Holders the plan must keep although it no longer names them: until the settled page is *settled* (it drew its
    /// first frame, or gave up) the plan names only that page, yet the page just left and the one a back-swipe returns
    /// to keep their players. After it the plan alone decides.
    static func keepPlayersFor(
        count: Int, settled: Int, firstFrameShown: Bool, currentGaveUp: Bool, lowClass: Bool
    ) -> Set<Int> {
        if firstFrameShown || currentGaveUp { return [] }
        let kept: Set<Int> = lowClass ? [settled + 1] : [settled - 1, settled + 1]
        return kept.filter { $0 >= 0 && $0 < count }
    }

    /// How far from the page on screen a reel still keeps its heavy content (poster bitmap, overlay content).
    static let heavyReach = 2

    /// Whether the reel at `page` lets go of its heavy content: only reels MORE than two away from `anchor` (the
    /// page on screen). Never for the current reel and its neighbours, so a swipe always lands on a drawn page, and
    /// a reel coming back within two reloads it. (Memory condition of the iOS pager, option 1.)
    static func releasesHeavyContent(_ page: Int, anchor: Int) -> Bool {
        abs(page - anchor) > heavyReach
    }

    /// The device is LOW for the pool (physical memory under 4 GiB; the pool holds two players).
    static var isLowClass: Bool {
        deviceClassFor(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory) == .low
    }
}
