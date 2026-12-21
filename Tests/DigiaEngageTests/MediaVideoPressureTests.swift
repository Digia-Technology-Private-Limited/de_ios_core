import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

/// What a video's pool does under memory pressure, seen from the views (F-iOS-2): a destroyed player must not be kept
/// alive by a page view SwiftUI has not updated yet (a host out of the window, as the reels pager keeps one per reel).
/// Nested in `RenderedUITests`: the pool and the media services are process-wide.
extension RenderedUITests {
@MainActor
@Suite("Media video under memory pressure", .serialized, .tags(.integration, .media))
struct MediaVideoPressureTests {
    private final class WeakAV {
        weak var value: AVPlayer?
        init(_ value: AVPlayer) { self.value = value }
    }

    /// Every player a pool made, held weakly.
    @MainActor
    private final class Tracker {
        private var made: [WeakAV] = []
        func add(_ player: DigiaVideoPlayer) { made.append(WeakAV(player.avPlayer)) }
        var aliveAV: Int { made.filter { $0.value != nil }.count }
    }

    private func trackedPool(_ tracker: Tracker, max: Int) -> VideoPlayerPool {
        VideoPlayerPool(
            maxPlayers: max, makeItem: { AVPlayerItem(url: $0) },
            makePlayer: { item in
                let player = DigiaVideoPlayer(player: AVPlayer(playerItem: item))
                tracker.add(player)
                return player
            })
    }

    @MainActor
    private final class Flags { var firstFrame = false }

    private struct OneVideo: View {
        let url: String
        let key: String
        let rank: PoolPriority
        let flags: Flags
        var body: some View {
            MediaVideo(
                url: url, loop: true, muted: true, autoplay: rank == .viewerPage, bare: true, playerKey: key,
                poolPriority: rank, onFirstFrame: { flags.firstFrame = true })
                .frame(width: 200, height: 120)
        }
    }

    // Fails without `PlayerLayerView.detach()` on a gone player in `MediaPlayerLayerView.updateUIView` / the weak `player`
    // (the stale representable keeps the wrapper), and without `release()` detaching its layers (the layer keeps the AVPlayer).
    @Test("a video whose host is out of the window lets its destroyed player go when the pool takes it back")
    func outOfWindowHostFreesItsPlayer() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mvp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let videoA = folder.appendingPathComponent("a.mp4")
        let videoB = folder.appendingPathComponent("b.mp4")
        try testkitAsset("movie.mp4").write(to: videoA)
        try testkitAsset("movie.mp4").write(to: videoB)
        let pool = trackedPool(Tracker(), max: 4)
        MediaServices.override(videoPool: pool)
        defer { MediaServices.reset() }

        let window = ComponentTestHost.makeWindow(frame: UIScreen.main.bounds)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { ComponentTestHost.unmount(window) }
        let flagsA = Flags(), flagsB = Flags()
        let hostA = UIHostingController(rootView: OneVideo(url: videoA.absoluteString, key: "a", rank: .viewerPage, flags: flagsA))
        let hostB = UIHostingController(rootView: OneVideo(url: videoB.absoluteString, key: "b", rank: .viewerNext, flags: flagsB))
        for (index, host) in [hostA, hostB].enumerated() {
            root.addChild(host)
            host.view.frame = CGRect(x: 0, y: CGFloat(index) * 200, width: 200, height: 120)
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
        }
        #expect(await waitUntilMedia(timeout: 8) { flagsA.firstFrame && flagsB.firstFrame }, "both drew")
        weak var weakAV: AVPlayer?
        weak var weakVisible: DigiaVideoPlayer?
        do {
            weakAV = try #require(pool.heldPlayer(for: "b")).avPlayer
            weakVisible = try #require(pool.heldPlayer(for: "a"))
        }
        // Out of the window, kept alive by its controller (as the pager keeps an off-screen page's host): SwiftUI defers its update.
        hostB.view.removeFromSuperview()
        ComponentTestHost.drainRunLoop(for: 0.3)

        pool.onMemoryPressure()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        ComponentTestHost.drainRunLoop(for: 0.2)

        #expect(weakAV == nil, "the destroyed AVPlayer is still held by the host that is out of the window")
        #expect(weakVisible != nil, "the page on screen keeps its player")
        #expect(pool.heldKeys == ["a"])
    }

    // Fails without `weak var player` in `StoryPlanDriver.Held` (the driver keeps every evicted player until the next
    // settle), through the real pager, page and plan.
    @Test("in the reels pager, the AVPlayers alive are the pool's live players right after a memory warning")
    func pagerDoesNotKeepEvictedPlayers() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mvp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // One file per reel, so a re-point is a real new item.
        let reels = try (0 ..< 6).map { index -> Reel in
            let video = folder.appendingPathComponent("clip\(index).mp4")
            try testkitAsset("movie.mp4").write(to: video)
            return Reel(id: "r\(index)", videoUrl: video.absoluteString, posterUrl: nil, overlay: nil)
        }
        let tracker = Tracker()
        let pool = trackedPool(tracker, max: 4)
        MediaServices.override(videoPool: pool)
        defer { MediaServices.reset() }

        let model = ReelsPlayerModel(reels: reels, startIndex: 0, config: ReelsPlayerConfig(startMuted: true, endBehavior: .loop))
        let controller = ReelsPagerViewController(
            model: model, namespace: "mvp", environment: StoryLayerEnvironment(EnvironmentValues()),
            content: { input, callbacks in
                AnyView(ReelsVideoPage(input: input, callbacks: callbacks, env: ReelsPageEnv(showSeekBar: false, onAction: { _, _ in })))
            })
        let window = ComponentTestHost.makeWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { ComponentTestHost.unmount(window) }
        controller.view.layoutIfNeeded()
        model.start(services: MediaServices.current, namespace: "mvp", slow: PathSlowNetworkSource.shared)
        defer { model.stop() }

        func settle(on page: Int) async {
            let collection = controller.collectionView!
            let from = collection.contentOffset.y
            let to = CGFloat(page) * collection.bounds.height
            for step in 1 ... 30 {
                collection.setContentOffset(CGPoint(x: 0, y: from + (to - from) * CGFloat(step) / 30), animated: false)
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
            controller.scrollViewDidEndDecelerating(collection)
            _ = await waitUntilMedia(timeout: 5) { model.session.index == page && model.state.firstFrames.contains(page) }
            try? await Task.sleep(nanoseconds: 900_000_000)
        }

        #expect(await waitUntilMedia(timeout: 8) { model.state.firstFrames.contains(0) })
        await settle(on: 1)
        await settle(on: 2)
        let before = tracker.aliveAV
        pool.onMemoryPressure()
        try await Task.sleep(nanoseconds: 300_000_000)

        #expect(before > pool.livePlayerCount, "the warning destroyed neighbours")
        #expect(tracker.aliveAV == pool.livePlayerCount, "AVPlayers alive \(tracker.aliveAV), pool live \(pool.livePlayerCount)")
    }
}
}
