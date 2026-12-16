import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

/// A real reels player in a window of the sample app, over a local movie, with a record of what it reported. For the
/// hosted touch tests and the visual probe.
@MainActor
final class ReelsHostedRig {
    let window: UIWindow
    var dismissals: [DismissReason] = []
    var progress: [(page: Int, position: Int64, duration: Int64?)] = []
    var actions: [Int] = []
    /// With `recordsPage`: the `failure_kind` of every failure (nil: the engine gave none) and the first-frame events.
    var failures: [String?] = []
    var firstFrames: [Bool] = []
    let urls: [String]
    let folder: URL

    init(
        count: Int = 3, config: ReelsPlayerConfig = ReelsPlayerConfig(), chrome: CampaignCanvas? = nil,
        overlay: CampaignCanvas? = nil, urls override: [String]? = nil, posterUrl: String? = nil,
        recordsPage: Bool = false
    ) throws {
        let workspace = try #require(FixtureLoader.workspaceURL())
        let movie = workspace.appendingPathComponent("testkit/mock-server/assets/movie.mp4")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reels-touch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let urls = try override ?? (0 ..< count).map { index in
            let target = folder.appendingPathComponent("reel-\(index).mp4")
            try FileManager.default.copyItem(at: movie, to: target)
            return target.absoluteString
        }
        self.folder = folder
        self.urls = urls
        let reels = urls.enumerated().map { index, url in
            Reel(id: "r\(index)", videoUrl: url, posterUrl: posterUrl, overlay: index == 0 ? overlay : nil)
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        var host = ReelsPlayerHost()
        host.onProgress = { [weak self] page, position, duration in self?.progress.append((page, position, duration)) }
        host.onAction = { [weak self] page, _ in self?.actions.append(page) }
        host.onDismiss = { [weak self] reason in self?.dismissals.append(reason) }
        host.runActions = { actions, executor, _, _ in actions.forEach { _ = executor.execute($0) } }
        var content: ReelsPageContent?
        if recordsPage {
            // The real page, with its reports kept: a probe that needs to see a failure or a first frame.
            content = { [weak self] input, callbacks in
                let recorded = ReelsPageCallbacks(
                    onFirstFrame: { [weak self] shown in
                        self?.firstFrames.append(shown)
                        callbacks.onFirstFrame(shown)
                    },
                    onEnded: callbacks.onEnded,
                    onFailed: { [weak self] kind in
                        self?.failures.append(kind)
                        callbacks.onFailed(kind)
                    },
                    onMutedByOther: callbacks.onMutedByOther, onProgress: callbacks.onProgress)
                return AnyView(ReelsVideoPage(
                    input: input, callbacks: recorded,
                    env: ReelsPageEnv(showSeekBar: config.showSeekBar, onAction: { _, _ in })))
            }
        }
        let player = ReelsPlayer(reels: reels, startIndex: 0, config: config, chrome: chrome, host: host, content: content)
        let controller = UIHostingController(rootView: player)
        controller.view.backgroundColor = .black
        window.rootViewController = controller
        window.makeKeyAndVisible()
    }

    /// What the screen shows now, as a PNG at `path` (the window drawn with the player's layer in it).
    @discardableResult
    func snapshot(to path: String? = nil) -> UIImage {
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        if let path, let data = image.pngData() { try? data.write(to: URL(fileURLWithPath: path)) }
        return image
    }

    func tearDown() {
        window.rootViewController = nil
        window.isHidden = true
        try? FileManager.default.removeItem(at: folder)
        TouchSynthesizer.drainRunLoop(for: 0.2)
    }

    func player(_ index: Int = 0) -> DigiaVideoPlayer? {
        MediaServices.current.videoPool.heldPlayer(for: reelsPoolKey(namespace: nil, index: index))
    }

    var size: CGSize { window.bounds.size }

    /// A point of the bar's strip (the bottom safe-area edge up by half its height) at `fraction` of the width.
    func barPoint(_ fraction: CGFloat) -> CGPoint {
        CGPoint(
            x: size.width * fraction,
            y: size.height - insets.bottom - reelsSeekBarTouchHeight / 2)
    }

    /// The safe area the player keeps to: the pager's own (the window's `safeAreaInsets` is not the hosted controller's).
    var insets: UIEdgeInsets {
        func find(_ view: UIView) -> UICollectionView? {
            if let found = view as? UICollectionView { return found }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(window)?.safeAreaInsets ?? window.safeAreaInsets
    }

    var pagerOffset: CGFloat? {
        func find(_ view: UIView) -> UICollectionView? {
            if let found = view as? UICollectionView { return found }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(window).map(\.contentOffset.y)
    }

    /// Waits by suspending, not by spinning the run loop: the plan's tasks run on the main actor, which a spinning
    /// test body would hold.
    func wait(_ seconds: TimeInterval = 8, until condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    func pause(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// The reel on screen has drawn and plays, and its bar can be touched.
    func waitPlaying() async -> Bool {
        await wait { (player()?.isPlaying ?? false) && (player()?.positionMs ?? 0) > 300 && progress.last?.duration != nil }
    }
}

