import AVFoundation
import Testing

@testable import DigiaEngage
@testable import DigiaVideoEngine

/// The reels plan driven through the real engine driver and a real pool (reels plan I5): which pages may mount a
/// player and when, and the session negative cache. Port of Android `ReelsPlayerPoolTest` / `ReelsPlayerPlanTest`.
///
/// Nested in `RenderedUITests` with the other suites that install `MediaOrigin`: it swaps the process-wide URL protocol
/// and media services, and `MediaOrigin.end()` would pull the origin from under a media test running beside it (P3i-r1-05).
extension RenderedUITests {
@MainActor
@Suite("Reels plan", .serialized, .tags(.integration, .media))
struct ReelsPlanTests {
    private struct Network: SlowNetworkSource {
        var isSlow = false
        var isMetered = false
    }

    private static let namespace = "camp"

    private func key(_ index: Int) -> String { reelsPoolKey(namespace: Self.namespace, index: index) }

    private func keys(_ pages: Int...) -> Set<String> { Set(pages.map(key)) }

    private func reels(_ count: Int) -> [Reel] {
        (0 ..< count).map { Reel(id: "r\($0)", videoUrl: MediaOrigin.rawURL("r\($0).mp4"), posterUrl: nil, overlay: nil) }
    }

    struct Published {
        let pages: Set<Int>
        let held: Set<String>
    }

    /// The services over a pool whose players never read the network, and the plan with a log of what was
    /// published and what the pool held at that moment.
    private func make(_ reels: [Reel], lowClass: Bool = false) -> (plan: ReelsPlan, pool: VideoPlayerPool, log: PublishLog) {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
        var services = MediaServices.current
        let pool = VideoPlayerPool(
            maxPlayers: 4, makeItem: { _ in AVPlayerItem(url: URL(fileURLWithPath: "/nonexistent/reel.mp4")) })
        services.videoPool = pool
        let log = PublishLog()
        let plan = ReelsPlan(
            reels: reels, namespace: Self.namespace, services: services, slow: Network(), lowClass: lowClass,
            publish: { [log] pages in log.entries.append(Published(pages: pages, held: pool.heldKeys)) })
        return (plan, pool, log)
    }

    @MainActor
    final class PublishLog {
        fileprivate var entries: [Published] = []
    }

    // Fails if a page may mount before the driver holds its player (the page would borrow a second player over the
    // driver's, or one too many on a small pool), or if a page leaving the window is not published away before the
    // driver takes the next hold (three keys at once on a LOW-memory device).
    @Test("a page mounts only once the driver holds its player, and a page leaving is published away first")
    func publishFollowsTheDriver() async throws {
        let (plan, pool, log) = make(reels(8))
        defer { plan.cancel(); MediaOrigin.end() }

        plan.drive(settled: 2, firstFrameShown: false, showingFailed: false)
        #expect(await waitUntilMedia { plan.published == [2] })
        #expect(log.entries.last?.held == keys(2), "the settled page mounts with its player already held")

        plan.drive(settled: 2, firstFrameShown: true, showingFailed: false)
        #expect(await waitUntilMedia { plan.published == [1, 2, 3] })
        #expect(log.entries.last?.held == keys(1, 2, 3))

        // A forward swipe to a page that drew nothing yet: the plan names only it, the page just left stays.
        plan.drive(settled: 4, firstFrameShown: false, showingFailed: false)
        #expect(await waitUntilMedia { plan.published == [3, 4] })
        #expect(log.entries.contains { $0.pages == [3] && $0.held.isSuperset(of: keys(1, 2, 3)) },
                "pages 1 and 2 are published away while their holds are still taken")
        #expect(log.entries.last?.held == keys(3, 4))
        #expect(pool.heldKeys == keys(3, 4))
    }

    // Fails if the driver is not opted in to the negative cache (a link that failed would be borrowed again), or the
    // gave-up flag is not read from the pool (the neighbours of a reel known to fail would wait for a frame it never draws).
    @Test("a link in the session negative cache is not held, and the reel counts as having given up")
    func negativeCache() async throws {
        let list = reels(8)
        let (plan, pool, _) = make(list)
        defer { plan.cancel(); MediaOrigin.end() }
        let link = try #require(list[3].videoUrl)
        let broken = try #require(URL(string: link))
        pool.recordFailure(.invalidURL, for: broken)

        plan.drive(settled: 3, firstFrameShown: false, showingFailed: false)
        #expect(await waitUntilMedia { plan.published == [2, 3, 4] }, "no first frame needed: the reel gave up")
        #expect(pool.heldKeys == keys(2, 4), "nothing is held for the known-bad link")
    }
}
}
