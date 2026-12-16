import Combine
import Foundation
internal import DigiaVideoEngine

/// What the pages read besides the session: which pages may mount a player, the page the heavy-content window
/// follows, and whether anything covers the player.
@MainActor
final class ReelsPlayerState: ObservableObject {
    /// The pages the plan holds a player for (published after the driver's update).
    @Published fileprivate(set) var mounted: Set<Int> = []
    /// The page on screen for the heavy-content window: the settled page at rest, the page nearest the viewport
    /// centre while the pager moves, so a fling loads the posters it brings in and releases those left behind.
    @Published fileprivate(set) var anchor: Int
    @Published fileprivate(set) var playbackAllowed = true
    /// Each page's first-frame state, reported by the page and read at every settle (not remembered from an event
    /// that fired while the page was a neighbour), or the plan keeps waiting on a frame that already drew.
    fileprivate(set) var firstFrames: Set<Int> = []

    init(anchor: Int) { self.anchor = anchor }
}

/// The reels player's state and wiring (reels plan I5): the session, the pages' state and the download plan, so the
/// pager and the pages stay views. One model per player open.
@MainActor
final class ReelsPlayerModel: ObservableObject {
    let reels: [Reel]
    let session: ReelsSession
    let state: ReelsPlayerState
    private let lowClass: Bool
    private var plan: ReelsPlan?
    private var lastDriven: DriveKey?

    private struct DriveKey: Equatable {
        let settled: Int
        let firstFrameShown: Bool
        let gaveUp: Bool
    }

    init(reels: [Reel], startIndex: Int, config: ReelsPlayerConfig, lowClass: Bool = ReelsWindow.isLowClass) {
        self.reels = reels
        self.lowClass = lowClass
        session = ReelsSession(count: reels.count, startIndex: startIndex, config: config)
        state = ReelsPlayerState(anchor: session.index)
    }

    /// Starts the plan for the settled reel. Called when the player appears.
    func start(services: MediaServices, namespace: String?, slow: any SlowNetworkSource) {
        guard plan == nil, !reels.isEmpty else { return }
        plan = ReelsPlan(
            reels: reels, namespace: namespace, services: services, slow: slow, lowClass: lowClass,
            published: state.mounted,
            publish: { [weak self] pages in self?.state.mounted = pages })
        lastDriven = nil
        drive()
    }

    /// Gives every hold back (the player closed).
    func stop() {
        plan?.cancel()
        plan = nil
    }

    func setPlaybackAllowed(_ allowed: Bool) {
        if state.playbackAllowed != allowed { state.playbackAllowed = allowed }
    }

    /// The page nearest the middle of the viewport changed (the pager is moving, or has landed).
    func setAnchor(_ page: Int) {
        if state.anchor != page { state.anchor = page }
    }

    /// The pager came to rest on `page`: the session follows, and the plan with it.
    func pagerSettled(_ page: Int) {
        let changed = session.settle(page)
        setAnchor(session.index)
        if changed { drive() }
    }

    /// The network class changed since the plan was driven: drive it again.
    func replanIfNetworkChanged() {
        if plan?.networkChanged == true { drive(force: true) }
    }

    private func drive(force: Bool = false) {
        guard let plan else { return }
        let settled = session.index
        let firstFrameShown = state.firstFrames.contains(settled)
        let failed = session.failedAt(settled)
        // The key of "first frame or gave up": the plan runs again only when the settled page, its first-frame
        // state or its failure changes (or the network class did).
        let key = DriveKey(settled: settled, firstFrameShown: firstFrameShown, gaveUp: failed)
        guard force || key != lastDriven else { return }
        lastDriven = key
        plan.drive(settled: settled, firstFrameShown: firstFrameShown, showingFailed: failed)
    }

    /// What the page at `page` reports into the session and the plan.
    func callbacks(for page: Int) -> ReelsPageCallbacks {
        ReelsPageCallbacks(
            onFirstFrame: { [weak self] shown in
                guard let self else { return }
                if shown {
                    state.firstFrames.insert(page)
                    session.reelRecovered(page)
                } else {
                    state.firstFrames.remove(page)
                }
                if page == session.index { drive() }
            },
            onEnded: { [weak self] in self?.session.reelEnded(page) },
            onFailed: { [weak self] _ in
                guard let self else { return }
                session.reelFailed(page)
                if page == session.index { drive() }
            },
            onMutedByOther: { [weak self] in self?.session.mutedByOther(page) })
    }

    /// The input of the page at `page` from the current state.
    func input(for page: Int, namespace: String?) -> ReelsPageInput? {
        guard reels.indices.contains(page) else { return nil }
        let settled = session.index
        let mounts = ReelsWindow.mountsPlayer(page, mounted: state.mounted)
        return ReelsPageInput(
            reel: reels[page], index: page, count: reels.count, mountsPlayer: mounts,
            rank: ReelsWindow.rank(for: page, settled: settled), isSettled: page == settled,
            playing: page == settled && state.playbackAllowed, muted: session.muted, loop: session.loops(page),
            playerKey: reelsPoolKey(namespace: namespace, index: page),
            releasesHeavy: !mounts && ReelsWindow.releasesHeavyContent(page, anchor: state.anchor))
    }
}
