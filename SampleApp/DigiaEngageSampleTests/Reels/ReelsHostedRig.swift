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
    /// With `recordsPage`: the failure kind of every image failure (nil: a video, which has none) and the first-frame events.
    var failures: [String?] = []
    var firstFrames: [Bool] = []
    /// With `recordsPage`: every first-frame event with its page and whether the pager was moving when it fired.
    var pageEvents: [(page: Int, shown: Bool, moving: Bool)] = []
    let urls: [String]
    let folder: URL
    /// The Reduce Motion reader the rig replaced, put back by ``tearDown()`` (D24-r1-19): the seam is global.
    private let previousReduceMotion = ReelsPagerViewController.reduceMotion
    /// The page the session is on (the last `onVisit`; the first reel before any), for a test that has no observer of its own.
    private final class VisitLog: ReelsPlayerObserver {
        var page = 0
        func onVisit(_ page: Int) { self.page = page }
    }
    private let visitLog = VisitLog()
    var sessionPage: Int { visitLog.page }

    init(
        count: Int = 3, config: ReelsPlayerConfig = ReelsPlayerConfig(), chrome: CampaignCanvas? = nil,
        overlay: CampaignCanvas? = nil, urls override: [String]? = nil, posterUrl: String? = nil,
        recordsPage: Bool = false, rightToLeft: Bool = false, overlayOnEveryReel: Bool = false,
        reels reelsOverride: [Reel]? = nil, imageTuning: ReelsImageLoadTuning? = nil, observer: ReelsPlayerObserver? = nil,
        startIndex: Int = 0, volume: (any VolumeObserving)? = nil
    ) throws {
        // The simulator of the automation runs with Reduce Motion on, which makes a requested move jump (D22b): the hosted tests pin the
        // sliding move, as it is on a phone with the setting off (the one test of the jump sets its own).
        ReelsPagerViewController.reduceMotion = { false }
        let workspace = try #require(FixtureLoader.workspaceURL())
        let movie = workspace.appendingPathComponent("testkit/mock-server/assets/movie.mp4")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reels-touch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let urls = try override ?? (0 ..< (reelsOverride == nil ? count : 0)).map { index in
            let target = folder.appendingPathComponent("reel-\(index).mp4")
            try FileManager.default.copyItem(at: movie, to: target)
            return target.absoluteString
        }
        self.folder = folder
        self.urls = urls
        let reels = reelsOverride ?? urls.enumerated().map { index, url in
            Reel(id: "r\(index)", videoUrl: url, posterUrl: posterUrl, overlay: index == 0 || overlayOnEveryReel ? overlay : nil)
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        var host = ReelsPlayerHost()
        host.onProgress = { [weak self] page, position, duration in self?.progress.append((page, position, duration)) }
        host.onAction = { [weak self] page, _ in self?.actions.append(page) }
        host.onDismiss = { [weak self] reason in self?.dismissals.append(reason) }
        host.observer = observer ?? visitLog
        host.runActions = { actions, executor, _, _ in actions.forEach { _ = executor.execute($0) } }
        var content: ReelsPageContent?
        if recordsPage {
            // The real page, with its reports kept: a probe that needs to see a failure or a first frame.
            content = { [weak self] input, callbacks in
                let recorded = ReelsPageCallbacks(
                    onFirstFrame: { [weak self] shown in
                        self?.firstFrames.append(shown)
                        self?.pageEvents.append((input.index, shown, self?.pagerIsMoving ?? false))
                        callbacks.onFirstFrame(shown)
                    },
                    onEnded: callbacks.onEnded,
                    onFailed: { [weak self] kind in
                        self?.failures.append(kind)
                        callbacks.onFailed(kind)
                    },
                    onMutedByOther: callbacks.onMutedByOther, onProgress: callbacks.onProgress)
                let env = ReelsPageEnv(showSeekBar: config.showSeekBar, onAction: { [weak self] page, _ in self?.actions.append(page) })
                return input.reel.isImage
                    ? AnyView(ReelsImagePage(input: input, callbacks: recorded, env: env))
                    : AnyView(ReelsVideoPage(input: input, callbacks: recorded, env: env))
            }
        }
        let player = ReelsPlayer(reels: reels, startIndex: startIndex, config: config, chrome: chrome, host: host, content: content)
        let controller = UIHostingController(
            rootView: AnyView(
                player.environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
                    .environment(\.volumeObserver, volume ?? SystemVolumeObserver())
                    .environment(\.reelsImageLoadTuning, imageTuning ?? ReelsImageLoadTuning())))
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
        ReelsPagerViewController.reduceMotion = previousReduceMotion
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

    /// The pager's scroll view (the collection view or the paging scroll view), found in the window.
    var pager: UIScrollView? {
        func find(_ view: UIView) -> UIScrollView? {
            if let found = view as? UIScrollView, found.isPagingEnabled { return found }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(window)
    }

    /// The safe area the player keeps to: the pager's own (the window's `safeAreaInsets` is not the hosted controller's).
    var insets: UIEdgeInsets { pager?.safeAreaInsets ?? window.safeAreaInsets }

    /// Where the pager is DRAWN: a requested move slides with a view animation (D22b), whose end the offset property holds from its start.
    var pagerOffset: CGFloat? { pager.map { $0.layer.presentation()?.bounds.origin.y ?? $0.contentOffset.y } }

    /// A finger is dragging the pager, it decelerates, or its offset is between two pages.
    var pagerIsMoving: Bool {
        guard let pager, pager.bounds.height > 0 else { return false }
        let offset = pagerOffset ?? pager.contentOffset.y
        // A requested move's slide (D22b) sets the offset at once and draws it over 0.55 s: until the two agree it is moving
        // (the first frame of the slide still draws the old place).
        return pager.isDragging || pager.isDecelerating || abs(pager.contentOffset.y - offset) > 0.5
            || abs(offset - (offset / pager.bounds.height).rounded() * pager.bounds.height) > 0.5
    }

    /// The video layer of the pool player of reel `index`, wherever it is in the window (nil: no page shows it).
    func layer(of index: Int) -> AVPlayerLayer? {
        guard let held = player(index) else { return nil }
        func find(_ layer: CALayer) -> AVPlayerLayer? {
            if let found = layer as? AVPlayerLayer, found.player === held.avPlayer { return found }
            return layer.sublayers?.lazy.compactMap(find).first
        }
        return find(window.layer)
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

    /// The accessibility elements VoiceOver can reach in the window, in the order it walks them (a view or element under
    /// `accessibilityElementsHidden` is not reached).
    func accessibleElements() -> [NSObject] {
        var found: [NSObject] = []
        func walk(_ object: NSObject) {
            if object.accessibilityElementsHidden { return }
            if object.isAccessibilityElement { found.append(object); return }
            if let elements = object.accessibilityElements {
                for case let element as NSObject in elements { walk(element) }
                return
            }
            let count = object.accessibilityElementCount()
            if count != NSNotFound, count > 0 {
                for index in 0 ..< count { if let element = object.accessibilityElement(at: index) as? NSObject { walk(element) } }
                return
            }
            if let view = object as? UIView { for sub in view.subviews { walk(sub) } }
        }
        walk(window)
        return found
    }

    func pause(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// The reel on screen has drawn and plays, and its bar can be touched.
    func waitPlaying() async -> Bool {
        await wait { (player()?.isPlaying ?? false) && (player()?.positionMs ?? 0) > 300 && progress.last?.duration != nil }
    }

    /// A bottom call to action (the bottom 12% of a 360 x 640 canvas, 10%..90% wide) whose click is `Action.dismiss`.
    static func overlayWithDismissButton() throws -> CampaignCanvas {
        let json = """
            {"id":"c1","campaignKey":"k1","campaignType":"reels","templateConfig":{"templateType":"reels",
            "entry":{"kind":"direct"},"reels":[{"id":"a","videoUrl":"https://cdn.test/a.mp4","overlay":
            {"version":2,"canvasWidth":360,"canvasHeight":640,"children":[{"kind":"widget","id":"w",
            "rect":{"x":0.1,"y":0.88,"width":0.8,"height":0.12},"widget":{"type":"digia/button","props":
            {"label":{"spans":[{"text":"Go"}]},"onClick":{"steps":[{"type":"Action.dismiss"}]}}}}]}}]}}
            """
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        guard case let .reels(config) = try #require(try CampaignModel.fromJson(object)).config else {
            throw CancellationError()
        }
        return try #require(config.reels.first?.overlay)
    }
}
