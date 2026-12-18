import Foundation
internal import DigiaVideoEngine

/// Drives the download plan for the settled reel, as `StoryViewer` does for a story (reels plan I5): the held players
/// of the settled page and its neighbours, the first bytes two away, the slow and metered rules, all under the reels
/// keys. Opted in to the session negative cache; "first frame or gave up" settles the plan.
///
/// `reRanksKeptHolds` stays off, as Android's reference behaves (P1r1-10): the page just left keeps its old rank until
/// the new page's first frame ("taken last"), and the plan alone decides after it.
///
/// After each update it publishes the pages the plan holds a player for: only those may mount one. A page that
/// leaves the window is published away first and given a frame or two to give its player back before the driver
/// takes the next, so a LOW-memory device never holds three keys at once.
@MainActor
final class ReelsPlan {
    private let reels: [Reel]
    private let namespace: String?
    private let services: MediaServices
    private let slow: any SlowNetworkSource
    private let lowClass: Bool
    /// The engine's driver (read by the tests).
    let driver: StoryPlanDriver
    private let publish: (Set<Int>) -> Void
    private var task: Task<Void, Never>?
    private var plannedSlow: Bool?
    private var plannedMetered: Bool?
    /// The slow answer the plan was last driven with (the telemetry's hold reason).
    var lastPlannedSlow: Bool { plannedSlow ?? false }
    /// The pages currently allowed to mount a player.
    private(set) var published: Set<Int>

    /// How long a page leaving the window gets to give its player back (about two frames).
    static let releaseGraceNanoseconds: UInt64 = 34_000_000

    init(
        reels: [Reel], namespace: String?, services: MediaServices, slow: any SlowNetworkSource, lowClass: Bool,
        published: Set<Int> = [], startOf: ((Int) -> Int64?)? = nil, publish: @escaping (Set<Int>) -> Void
    ) {
        self.reels = reels
        self.namespace = namespace
        self.services = services
        self.slow = slow
        self.lowClass = lowClass
        self.published = published
        self.publish = publish
        driver = StoryPlanDriver(
            pool: services.videoPool,
            warm: { [services] url, kind, bytes in
                // A link known to fail with a 4xx is not asked for again (O43): an image warm answers 0, so the
                // driver never records it as warmed and would request it on every update.
                if kind == .image, await MainActor.run(body: { ReelsImageNegativeCache.contains(url) }) { return 0 }
                return await MediaPrefetch.warm(url, kind: kind, bytes: bytes, services: services)
            },
            // Reels' own source ignores warm samples (``ReelsLinkSource``): the stories' shared source no longer hears the
            // warms of the reels' plan, which it did before D21 P2 (a story viewer's slow decision is its own warms' now).
            onWarm: { [slow] bytes, elapsed in slow.noteWarm(bytes: bytes, elapsed: elapsed) }
        )
        driver.usesNegativeCache = true
        // A reel that lost its player and is taken back as a neighbour is prepared where it was left, not at 0 (D21b).
        driver.startOf = startOf
    }

    /// The pages of the image reels: they hold no player, the plan only warms them (D17).
    private var imagePages: Set<Int> { Set(reels.indices.filter { reels[$0].isImage }) }

    /// Whether the network class changed since the last plan (slow, metered): the plan is then driven again.
    var networkChanged: Bool {
        guard let plannedSlow else { return false }
        return slow.isSlow != plannedSlow || slow.isMetered != plannedMetered
    }

    func drive(settled: Int, firstFrameShown: Bool, showingFailed: Bool) {
        guard reels.indices.contains(settled) else { return }
        task?.cancel()
        let pool = services.videoPool
        let gaveUp = ReelsWindow.currentGaveUp(
            showingFailed: showingFailed, url: reels[settled].videoUrl,
            knownFailed: { pool.recordedFailure(for: $0) != nil })
        let isSlow = slow.isSlow
        let metered = slow.isMetered
        plannedSlow = isSlow
        plannedMetered = metered
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            // Range support is per server; the playing page's fetch has already recorded its server's answer.
            var rangeSupported = true
            if let link = reels[settled].videoUrl, let url = mediaUsableURL(link),
               let info = await services.videoStore.contentInfo(for: url) {
                rangeSupported = info.byteRangeAccessSupported
            }
            guard !Task.isCancelled else { return }
            let actions = ReelsWindow.plan(
                count: reels.count, settled: settled, firstFrameShown: firstFrameShown, currentGaveUp: gaveUp,
                slowNetwork: isSlow, rangeSupported: rangeSupported, metered: metered, lowClass: lowClass,
                images: imagePages)
            let keep = ReelsWindow.keepPlayersFor(
                count: reels.count, settled: settled, firstFrameShown: firstFrameShown, currentGaveUp: gaveUp,
                lowClass: lowClass)
            let mounted = ReelsWindow.mountedPages(actions, keepPlayersFor: keep, previous: published)
            if !published.subtracting(mounted).isEmpty {
                set(published.intersection(mounted))
                try? await Task.sleep(nanoseconds: Self.releaseGraceNanoseconds)
                guard !Task.isCancelled else { return }
            }
            let reels = reels
            let namespace = namespace
            driver.update(
                actions: actions,
                urlOf: { reels[$0].imageUrl ?? reels[$0].videoUrl ?? "" },
                isVideoOf: { !reels[$0].isImage },
                keyOf: { reelsPoolKey(namespace: namespace, index: $0) },
                keepPlayersFor: keep)
            // After the update: the driver has freed the holds the plan dropped and holds the new ones, so a page that
            // mounts now joins the player the driver already holds.
            set(mounted)
        }
    }

    /// Gives back every hold and stops the work in flight.
    func cancel() {
        task?.cancel()
        task = nil
        driver.cancelAll()
        set([])
    }

    private func set(_ pages: Set<Int>) {
        guard pages != published else { return }
        published = pages
        publish(pages)
    }
}
