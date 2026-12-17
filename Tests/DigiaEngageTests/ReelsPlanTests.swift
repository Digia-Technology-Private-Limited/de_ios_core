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

    // Fails if an image reel is planned as a video: a pool player (and a decoder) would be held for a picture, or the neighbours
    // of an image would wait for a frame it never draws, or its link would be read against the video negative cache.
    @Test("an image reel holds no player: the plan warms it, its neighbours get theirs once it drew, and only its own failure gives up")
    func imagesHoldNoPlayer() async throws {
        var list = reels(4)
        list[1] = Reel(id: "i1", videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: MediaOrigin.rawURL("i1.jpg"))
        list[3] = Reel(id: "i3", videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: MediaOrigin.rawURL("i3.jpg"))
        let (plan, pool, _) = make(list)
        defer { plan.cancel(); MediaOrigin.end() }

        let warmedLink = try #require(list[1].imageUrl)
        let warmed = try #require(URL(string: warmedLink))
        MediaOrigin.set(.status(200, solidPNG(.red)), for: warmed)

        plan.drive(settled: 0, firstFrameShown: true, showingFailed: false)
        #expect(await waitUntilMedia { plan.published == [0] }, "the video next to an image warms the image, no player")
        #expect(pool.heldKeys == keys(0))
        #expect(
            await waitUntilMedia { MediaOrigin.requests(for: warmed).contains { $0.range == nil } },
            "the image is warmed whole, as a picture (a video's warm reads byte ranges)")

        // The image's link is in the video negative cache: it must not count as given up (an image is not read against it).
        let imageUrl = try #require(list[1].imageUrl)
        let link = try #require(URL(string: imageUrl))
        pool.recordFailure(.invalidURL, for: link)
        plan.drive(settled: 1, firstFrameShown: false, showingFailed: false)
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(plan.published == [0], "the image has not drawn and has not failed: the video just left keeps its player, no next one is added")
        #expect(pool.heldKeys == keys(0))

        plan.drive(settled: 1, firstFrameShown: true, showingFailed: false)
        #expect(await waitUntilMedia { plan.published == [0, 2] }, "once it drew, the videos either side are held")
        #expect(pool.heldKeys == keys(0, 2), "and nothing is held for the image page itself")

        plan.drive(settled: 1, firstFrameShown: false, showingFailed: true)
        #expect(await waitUntilMedia { plan.published == [0, 2] }, "a failed image counts as settled")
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

    // Fails if the plan warms an image link already in the session negative cache (a 404 next to the page on screen
    // would be requested again at every settle, against PRD §6).
    @Test("a known-4xx image link is not warmed again on any update")
    func knownFailureIsNotWarmed() async throws {
        var list = reels(4)
        for i in [1, 3] { list[i] = Reel(id: "i\(i)", videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: MediaOrigin.rawURL("dead\(i).png")) }
        let (plan, _, _) = make(list)
        ReelsImageNegativeCache.reset()
        defer { plan.cancel(); ReelsImageNegativeCache.reset(); MediaOrigin.end() }
        let deadLink = try #require(list[1].imageUrl)
        let dead = try #require(URL(string: deadLink))
        MediaOrigin.set(.status(404, Data()), for: dead)
        ReelsImageNegativeCache.record(dead.absoluteString)

        for settled in [0, 2, 0, 2] {
            plan.drive(settled: settled, firstFrameShown: true, showingFailed: false)
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        #expect(MediaOrigin.requests(for: dead).isEmpty, "a cached failure is never requested by the warm")
    }

    // Fails if the plan's repeated image warms leave a decoded copy of a GIF in the memory cache: the plan warms the page
    // on screen and every image within two on each update, and a page reached later would draw frozen on its first frame.
    @Test("a GIF reel the plan warmed on several updates still animates when its page draws")
    func warmedGIFReelAnimates() async throws {
        let gif = try MediaPrefetchTests.twoFrameGIF()
        let links = (0 ..< 4).map { _ in MediaOrigin.rawURL("plan-\(UUID().uuidString).gif") }
        let list = links.enumerated().map { Reel(id: "g\($0)", videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: $1) }
        let (plan, _, _) = make(list)
        defer { plan.cancel(); MediaOrigin.end() }
        let urls = try links.map { try #require(URL(string: $0)) }
        for url in urls { MediaOrigin.set(.status(200, gif), for: url) }

        plan.drive(settled: 0, firstFrameShown: true, showingFailed: false)
        #expect(await waitUntilMedia { urls[0...2].allSatisfy { !MediaOrigin.requests(for: $0).isEmpty } })
        plan.drive(settled: 1, firstFrameShown: true, showingFailed: false)
        #expect(await waitUntilMedia { urls.allSatisfy { !MediaOrigin.requests(for: $0).isEmpty } })
        try? await Task.sleep(nanoseconds: 800_000_000)

        let drawn = CallCount()
        let window = MediaStage.image(url: links[2], fit: .contain, onSuccess: { drawn.value += 1 })
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { drawn.value > 0 })
        var seen = Set<Data>()
        for _ in 0 ..< 10 {
            ComponentTestHost.drainRunLoop(for: 0.25)
            if let data = ComponentTestHost.settledImage(of: window).pngData() { seen.insert(data) }
        }
        #expect(seen.count > 1, "the frames change: the picture plays")
        #expect(MediaOrigin.requests(for: urls[2]).count == 1, "warmed once, drawn from the cache")
    }
}
}
