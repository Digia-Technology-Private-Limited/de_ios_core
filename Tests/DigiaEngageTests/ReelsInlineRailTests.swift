import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

/// The reels rail on a `canvas` card and its rules (reels plan I8; port of the rail cases of Android `ReelsInlineTest`): the
/// story rail's own view over the entry's reels, in a real window over a real pool and a local movie.
extension RenderedUITests {
@Suite(
    "Reels rail", .serialized, .tags(.integration, .media),
    .enabled(if: testkitAvailable, testkitSkipReason)
)
@MainActor
struct ReelsInlineRailTests {
    private static let namespace = "reels_rail"

    /// What the entry's host says, as the test moves it.
    @MainActor
    private final class Hosting: ObservableObject {
        /// One value, so the open player and its pending handover change together, as the surface publishes them.
        @Published var phase = (open: false, pending: false)
        var opened: [(index: Int, handedOver: Bool)] = []
    }

    private struct Stage: View {
        let reels: [Reel]
        let showRail: Bool
        let provideHost: Bool
        let metrics: ReelsRailMetrics
        @ObservedObject var hosting: Hosting

        var body: some View {
            ReelsRail(showRail: showRail, metrics: metrics)
                .frame(width: 360, height: 200)
                .environment(
                    \.reelsInlineHost,
                    provideHost
                        ? ReelsInlineHost(
                            reels: reels, playerOpen: hosting.phase.open, handoverPending: hosting.phase.pending,
                            open: { [hosting] index, handedOver in
                                hosting.opened.append((index, handedOver != nil))
                                return true
                            })
                        : nil)
                .environment(\.digiaCampaignKey, ReelsInlineRailTests.namespace)
        }
    }

    @MainActor
    private struct Rig {
        let pool: VideoPlayerPool
        let hosting: Hosting
        let window: UIWindow

        func key(_ index: Int) -> String { reelsPoolKey(namespace: ReelsInlineRailTests.namespace, index: index) }
        func player(_ index: Int) -> DigiaVideoPlayer? { pool.heldPlayer(for: key(index)) }
        func rate(_ index: Int) -> Float { player(index)?.avPlayer.rate ?? 0 }
    }

    private func start(
        _ cleanups: inout [() -> Void], showRail: Bool = true, provideHost: Bool = true, count: Int = 3
    ) throws -> Rig {
        let pool = VideoPlayerPool(maxPlayers: 4, makeItem: { AVPlayerItem(url: $0) })
        MediaServices.override(videoPool: pool)
        cleanups.append { MediaServices.reset() }
        let workspace = try #require(FixtureLoader.workspaceURL())
        let movie = workspace.appendingPathComponent("testkit/mock-server/assets/movie.mp4").absoluteString
        let reels = (0..<count).map { Reel(id: "r\($0)", videoUrl: movie, posterUrl: nil, overlay: nil) }
        let hosting = Hosting()
        let size = CGSize(width: 390, height: 844)
        let window = ComponentTestHost.makeWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = UIHostingController(
            rootView: Stage(
                reels: reels, showRail: showRail, provideHost: provideHost,
                metrics: ReelsRailMetrics(aspectRatio: 0.5625, spacing: 12, cornerRadius: 12), hosting: hosting)
            .frame(width: size.width, height: size.height, alignment: .topLeading))
        window.makeKeyAndVisible()
        ComponentTestHost.drainRunLoop(for: 0.05)
        cleanups.append { ComponentTestHost.unmount(window) }
        return Rig(pool: pool, hosting: hosting, window: window)
    }

    /// Every pause, until `until` is called: the player's rate going to 0 is a pause (a hand-over to the next tile, a cover).
    @MainActor
    private final class PauseWatch {
        var paused = false
        private var observation: NSKeyValueObservation?
        init(_ player: DigiaVideoPlayer) {
            observation = player.avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] _, change in
                if change.newValue == .paused { self?.paused = true }
            }
        }
    }

    // Fails if the rail borrows under the story rail's own keys (`poolKeyOf`): the player's page, which joins under the
    // reels key, would find no player to take over.
    @Test("the rail's tiles borrow under the reels keys, never the story rail's")
    func tilesBorrowUnderTheReelsKeys() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let rig = try start(&cleanups)

        #expect(await waitUntilMedia { rig.rate(0) > 0 }, "tile 0 plays under the reels key")
        #expect(rig.pool.heldPlayer(for: storyPoolKey(namespace: Self.namespace, index: 0)) == nil)
    }

    // Fails if the rail draws or plays when the widget has `showRail` off or no host provides reels: nothing is drawn, no
    // player is borrowed, and nothing can be hit (no scroll view takes the touch).
    @Test("with showRail off, or with no reels host, nothing is drawn and no player is borrowed", arguments: ["showRailOff", "noHost"])
    func drawsNothing(case kind: String) async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let rig = try start(&cleanups, showRail: kind != "showRailOff", provideHost: kind != "noHost")

        try await Task.sleep(nanoseconds: 1_500_000_000)

        #expect(rig.player(0) == nil)
        #expect(rig.player(1) == nil)
        #expect(!subviews(of: rig.window).contains { $0 is UIScrollView }, "no rail to scroll or hit")
    }

    private func subviews(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap { subviews(of: $0) }
    }

    // Fails if the rail yields to the open player while a handover is pending (the `holdForHandover` gate on the cover): the
    // tile would stop and let go of the player the page is about to join. Once the handover is joined the rail yields.
    @Test("a tile keeps playing while a handover is pending and yields once it is joined")
    func tileKeepsPlayingWhilePending() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let rig = try start(&cleanups)
        #expect(await waitUntilMedia { rig.rate(0) > 0 }, "tile 0 plays")
        let player = try #require(rig.player(0))
        let watch = PauseWatch(player)

        rig.hosting.phase = (open: true, pending: true)
        try await Task.sleep(nanoseconds: 1_200_000_000)

        #expect(rig.player(0) === player, "tile 0 still holds its player")
        #expect(!watch.paused, "and never paused it")
        #expect(player.avPlayer.rate > 0)

        rig.hosting.phase = (open: true, pending: false)
        #expect(await waitUntilMedia { rig.player(0) == nil }, "joined: the rail yields to the open player")
    }

    // Fails if a turn passes on while a handover is pending (the gate on `complete`, `skip` and `fail`, P4r2-01): the tapped
    // tile's 5 s window ends before the page has joined, and the tile would let go of the player the page is about to take
    // (tile 1 takes its turn, tile 0 stops), so the page would borrow a fresh one: a black frame and a restart from 0.
    @Test("a tile keeps its turn and its player while a handover is pending, past its window")
    func tileKeepsItsTurnPastItsWindow() async throws {
        var cleanups: [() -> Void] = []
        defer { cleanups.reversed().forEach { $0() } }
        let rig = try start(&cleanups)
        #expect(await waitUntilMedia { rig.rate(0) > 0 }, "tile 0 plays")
        let player = try #require(rig.player(0))
        let watch = PauseWatch(player)

        rig.hosting.phase = (open: false, pending: true)
        // The playhead passes the tile's 5 s window while the handover is still pending.
        player.seek(toMillis: Int64(reelsRailTileMs) + 500)
        try await Task.sleep(nanoseconds: 1_500_000_000)

        #expect(rig.player(0) === player, "tile 0 still holds its player")
        #expect(!watch.paused)
        #expect(rig.player(1) == nil, "the turn did not pass on")

        // Joined: the player is open over the rail, which yields (and restarts from its first tile once it is closed).
        rig.hosting.phase = (open: true, pending: false)
        #expect(await waitUntilMedia { rig.player(0) == nil }, "joined: the rail yields to the open player")
    }
}

/// The rail's and the preview's rules that are plain functions.
@Suite("Reels inline rules", .tags(.unit))
struct ReelsInlineRulesTests {
    // Fails if the clamps go: a huge authored spacing or radius would size a tile or a gap out of the row, an aspect ratio
    // of 0 would make a zero-width tile and a negative or non-finite one a crash.
    @Test("a rail's settings are clamped: spacing and radius 0–500, aspect 0.1–10, non-finite ones fall back")
    func railMetricsAreClamped() {
        let wild = ReelsRailMetrics(aspectRatio: 99, spacing: 1e9, cornerRadius: -5)
        #expect(wild == ReelsRailMetrics(aspectRatio: 10, spacing: 500, cornerRadius: 0))
        let tiny = ReelsRailMetrics(aspectRatio: 0.0001, spacing: -1, cornerRadius: 1e9)
        #expect(tiny == ReelsRailMetrics(aspectRatio: 0.1, spacing: 0, cornerRadius: 500))
        let broken = ReelsRailMetrics(aspectRatio: .nan, spacing: .infinity, cornerRadius: .nan)
        #expect(broken == ReelsRailMetrics(aspectRatio: 0.5625, spacing: 12, cornerRadius: 12))
        #expect(ReelsRailMetrics(aspectRatio: 0.5625, spacing: 12, cornerRadius: 12).aspectRatio == 0.5625)
    }

    // Fails if the preview takes the slot's offered height when it is larger, or ignores it when it is smaller: the
    // preview is full width at 9:16 and the slot's own shape wins only when it gives less (O24).
    @Test("the preview is 9:16 at full width, and never taller than the slot offers")
    func previewHeight() {
        #expect(reelsPreviewHeight(width: 360, offeredHeight: nil) == 640)
        #expect(reelsPreviewHeight(width: 360, offeredHeight: .infinity) == 640)
        #expect(reelsPreviewHeight(width: 360, offeredHeight: 300) == 300)
        #expect(reelsPreviewHeight(width: 360, offeredHeight: 900) == 640)
        #expect(reelsPreviewHeight(width: 360, offeredHeight: 0) == 0)
    }

    // Fails if any of the four conditions stops stopping the preview: not half visible, covered, the player open (its
    // page holds the player: on a LOW phone there is no second decoder), a metered network (D6).
    @Test("the preview plays only when exposed, uncovered, with the player closed and the network not metered")
    func previewPlaysOnlyWhenAllClear() {
        #expect(reelsPreviewPlays(exposed: true, covered: false, playerOpen: false, metered: false))
        #expect(!reelsPreviewPlays(exposed: false, covered: false, playerOpen: false, metered: false))
        #expect(!reelsPreviewPlays(exposed: true, covered: true, playerOpen: false, metered: false))
        #expect(!reelsPreviewPlays(exposed: true, covered: false, playerOpen: true, metered: false))
        #expect(!reelsPreviewPlays(exposed: true, covered: false, playerOpen: false, metered: true))
    }

    // Fails if the preview drops its video while a handover of its player is pending (the `handoverPending && handedOver`
    // arm): it would fall back to its poster under the opening player, a flash of another picture through the fade. A
    // preview that handed nothing over, or whose handover is joined, keeps only what plays.
    @Test("the preview keeps its video while its handover is pending and not otherwise")
    func previewKeepsItsVideoWhilePending() {
        #expect(reelsPreviewShowsVideo(plays: false, handoverPending: true, handedOver: true))
        #expect(!reelsPreviewShowsVideo(plays: false, handoverPending: true, handedOver: false))
        #expect(!reelsPreviewShowsVideo(plays: false, handoverPending: false, handedOver: true))
        #expect(reelsPreviewShowsVideo(plays: true, handoverPending: false, handedOver: false))
    }

    // Fails if a tile loses its poster or its fixed turn: the tile shows the reel's poster (P10) and takes a 5 s turn.
    @Test("a reel is a rail tile with its poster and a fixed 5 s turn")
    func reelRailItemShape() {
        let item = reelRailItem(Reel(id: "a", videoUrl: "https://c.test/a.mp4", posterUrl: "https://c.test/a.jpg", overlay: nil))
        #expect(item.type == .video)
        #expect(item.thumbnailPlayback.durationMode == .fixed)
        #expect(item.thumbnailPlayback.durationMs == 5_000)
        #expect(item.thumbnail == .image(source: "https://c.test/a.jpg", fit: .cover, placeholder: nil))
        let bare = reelRailItem(Reel(id: "b", videoUrl: "https://c.test/b.mp4", posterUrl: nil, overlay: nil))
        #expect(bare.thumbnail == nil)
    }
}
}
