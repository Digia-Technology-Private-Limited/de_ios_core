import AVFoundation
import AVKit
import Foundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

// `MediaVideo` over the fake origin: the video item reads through the real range cache, whose
// session is routed to `MediaOrigin`. What is on screen before the first frame is proved by the
// goldens; the other tests assert callbacks and health records.

@Suite("MediaVideo rules", .tags(.media, .unit))
struct MediaVideoRuleTests {
    // Guards the branch order in `MediaVideoStill.init` (Q1) and `MediaVideoStill.canShow`,
    // which decides the spinner (R1-17: the same rule on every stack).
    @Test("the still is the thumbnail, else the BlurHash, else the dark backdrop")
    func stillOrder() {
        #expect(MediaVideoStill(thumbnailUrl: "https://a.test/t.jpg", blurHash: "LEHV") == .thumbnail("https://a.test/t.jpg"))
        #expect(MediaVideoStill(thumbnailUrl: "  ", blurHash: "LEHV") == .blurHash("LEHV"))
        #expect(MediaVideoStill(thumbnailUrl: nil, blurHash: "") == .backdrop)
        // An unusable thumbnail still goes to MediaImage (which reports it); only the BlurHash
        // can show, so with none the spinner is allowed.
        #expect(MediaVideoStill(thumbnailUrl: "{{thumb}}", blurHash: nil) == .thumbnail("{{thumb}}"))
        #expect(!MediaVideoStill.canShow(thumbnailUrl: "{{thumb}}", blurHash: nil))
        #expect(MediaVideoStill.canShow(thumbnailUrl: "{{thumb}}", blurHash: "LEHV"))
        #expect(MediaVideoStill.canShow(thumbnailUrl: "https://a.test/t.jpg", blurHash: nil))
    }
}

@MainActor
private final class MuteModel: ObservableObject {
    @Published var muted = true
}

private struct VolumeHost: View {
    @ObservedObject var model: MuteModel
    let url: String
    let key: String
    let volume: Float

    var body: some View {
        MediaVideo(url: url, muted: model.muted, volume: volume, autoplay: false, playerKey: key)
    }
}

@MainActor
private final class ShownModel: ObservableObject {
    @Published var shown = true
}

/// A video with native controls that the test takes away, as a nudge's dismissal does.
private struct ControlsHost: View {
    @ObservedObject var model: ShownModel
    let url: String

    var body: some View {
        if model.shown {
            MediaVideo(url: url, autoplay: true, showControls: true, playerKey: "fullscreen")
        } else {
            Color.clear
        }
    }
}

/// An AVKit full-screen transition that never settles: the test plays only its start, the way
/// AVKit's delegate hears one; the completions are kept, never run.
@MainActor
final class PendingTransitionCoordinator: NSObject, UIViewControllerTransitionCoordinator {
    private(set) var completions: [((any UIViewControllerTransitionCoordinatorContext) -> Void)?] = []
    var isAnimated: Bool { false }
    var presentationStyle: UIModalPresentationStyle { .fullScreen }
    var initiallyInteractive: Bool { false }
    var isInterruptible: Bool { false }
    var isInteractive: Bool { false }
    var isCancelled: Bool { false }
    var transitionDuration: TimeInterval { 0 }
    var percentComplete: CGFloat { 0 }
    var completionVelocity: CGFloat { 1 }
    var completionCurve: UIView.AnimationCurve { .linear }
    var containerView: UIView { UIView() }
    var targetTransform: CGAffineTransform { .identity }
    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { nil }
    func view(forKey key: UITransitionContextViewKey) -> UIView? { nil }
    func animate(
        alongsideTransition animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
        completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?
    ) -> Bool {
        completions.append(completion)
        return true
    }
    func animateAlongsideTransition(
        in view: UIView?, animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
        completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?
    ) -> Bool {
        completions.append(completion)
        return true
    }
    func notifyWhenInteractionEnds(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}
    func notifyWhenInteractionChanges(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}
}

private final class PlayModel: ObservableObject {
    @Published var autoplay = false
}

@MainActor
private final class RankModel: ObservableObject {
    @Published var priority: PoolPriority = .viewerNext
}

private struct RankHost: View {
    @ObservedObject var model: RankModel
    let url: String

    var body: some View {
        MediaVideo(url: url, playerKey: "rank", poolPriority: model.priority)
    }
}

private struct AutoplayHost: View {
    @ObservedObject var model: PlayModel
    let url: String

    var body: some View {
        MediaVideo(url: url, autoplay: model.autoplay, playerKey: "autoplay")
    }
}

extension RenderedUITests {
@MainActor
@Suite("MediaVideo wrapper", .serialized, .tags(.media, .component))
struct MediaVideoComponentTests {
    private static let blurHash = "LEHV6nWB2yk8pyo0adR*.7kCMdnj"
    private static let backdrop = UIColor(red: 0x1A / 255, green: 0x1A / 255, blue: 0x1A / 255, alpha: 1)

    private func install() {
        MediaOrigin.install()
        MediaServices.override(videoSession: MediaOrigin.session())
    }

    @Test("shows the thumbnail until the first frame", .tags(.golden))
    func thumbnailWhileLoading() async throws {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("held-thumb.mp4")
        let thumbnail = MediaOrigin.url("tint-star-icon.png")
        MediaOrigin.set(.status(200, Data()), for: video, held: true)
        MediaOrigin.set(.status(200, try testkitAsset("tint-star-icon.png")), for: thumbnail)

        let window = MediaStage.mount(MediaVideo(
            url: video.absoluteString, fit: .contain, thumbnailUrl: thumbnail.absoluteString,
            blurHash: Self.blurHash))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { !MediaOrigin.requests(for: video).isEmpty && !MediaOrigin.requests(for: thumbnail).isEmpty })
        // The thumbnail decodes after its request: wait until the black star covers the box's centre.
        #expect(await waitUntilMedia {
            let image = ComponentTestHost.settledImage(of: window)
            return pixelColor(
                of: image, atX: Int(image.size.width / 2 * image.scale), y: Int(image.size.height / 2 * image.scale)
            ).map { colorsNearly($0, .black) } ?? false
        })

        MediaStage.assertGolden(window, named: "video_thumbnail_loading")
        MediaOrigin.release(video)
    }

    @Test("shows the BlurHash and no spinner until the first frame", .tags(.golden))
    func blurHashWhileLoading() async {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("held-blur.mp4")
        MediaOrigin.set(.status(200, Data()), for: video, held: true)

        let window = MediaStage.mount(MediaVideo(url: video.absoluteString, blurHash: Self.blurHash))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { !MediaOrigin.requests(for: video).isEmpty })
        _ = await waitUntilMedia(timeout: MediaVideo.defaultSpinnerDelay + 0.3) { false }

        MediaStage.assertGolden(window, named: "video_blur_loading")
        MediaOrigin.release(video)
    }

    @Test("shows the dark backdrop before the spinner delay", .tags(.golden))
    func darkBeforeSpinner() async {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("held-dark.mp4")
        MediaOrigin.set(.status(200, Data()), for: video, held: true)

        let window = MediaStage.mount(MediaVideo(url: video.absoluteString, spinnerDelay: 60))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { !MediaOrigin.requests(for: video).isEmpty })

        MediaStage.assertGolden(window, named: "video_dark_loading")
        MediaOrigin.release(video)
    }

    @Test("the spinner appears only after 400 ms with nothing to show")
    func spinnerAfterDelay() async {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("held-spinner.mp4")
        MediaOrigin.set(.status(200, Data()), for: video, held: true)

        let window = MediaStage.mount(MediaVideo(url: video.absoluteString))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { !MediaOrigin.requests(for: video).isEmpty })
        // Well before the delay: still only the backdrop (guards `Task.sleep(spinnerDelay)` in `open`).
        _ = await waitUntilMedia(timeout: 0.1) { false }
        #expect(!Self.lit(ComponentTestHost.settledImage(of: window)), "no spinner at 100 ms")
        _ = await waitUntilMedia(timeout: MediaVideo.defaultSpinnerDelay + 0.2) { false }

        // The spinner animates, so its frame can't be a golden: the proof is that something
        // lighter than the backdrop is drawn in the box (the dark test proves the box is the backdrop).
        let image = ComponentTestHost.settledImage(of: window)
        let scale = image.scale
        let box = CGRect(
            x: (image.size.width - MediaStage.size.width) / 2, y: (image.size.height - MediaStage.size.height) / 2,
            width: MediaStage.size.width, height: MediaStage.size.height)
        let lit = stride(from: box.minX + 4, to: box.maxX - 4, by: 2).contains { x in
            stride(from: box.minY + 4, to: box.maxY - 4, by: 2).contains { y in
                pixelColor(of: image, atX: Int(x * scale), y: Int(y * scale)).map { !colorsNearly($0, Self.backdrop, tolerance: 0.2) } ?? false
            }
        }
        #expect(lit)
        MediaOrigin.release(video)
    }

    @Test("a video that was never uploaded shows the failed box and reports http_4xx", .tags(.golden))
    func notFoundReportsHttp4xx() async {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("never-uploaded.mp4")
        MediaOrigin.set(.status(404, Data("not found".utf8)), for: video)
        let recorder = HealthRecorder()
        let failures = CallCount()

        let window = MediaStage.mount(MediaVideo(url: video.absoluteString, onFailure: { failures.value += 1 }))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { failures.value > 0 })

        #expect(recorder.all == [.init(campaignKey: MediaStage.campaign, kind: .video, cause: "http_4xx")])
        MediaStage.assertGolden(window, named: "video_failed")
    }

    // Guards the engine's network hold reaching the screen: a network failure before the first frame is no
    // failure (no failed box, no `onFailure`, no health), and `MediaVideo` draws the engine's spinner over
    // the thumbnail (the `showing.showSpinner` branch, which only AVKit's controls past the first frame skip).
    @Test("a network failure before the first frame waits with the spinner over the thumbnail, shows no failed box and reports nothing")
    func networkFailureWaitsWithSpinner() async throws {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("offline.mp4")
        let thumbnail = MediaOrigin.url("offline-thumb.png")
        MediaOrigin.set(.fail(.notConnectedToInternet), for: video)
        MediaOrigin.set(.status(200, solidPNG(.red)), for: thumbnail)
        let recorder = HealthRecorder()
        let failures = CallCount()

        let window = MediaStage.mount(MediaVideo(
            url: video.absoluteString, thumbnailUrl: thumbnail.absoluteString, onFailure: { failures.value += 1 }))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { !MediaOrigin.requests(for: video).isEmpty })
        // The box's top-left corner, which the spinner never reaches: the thumbnail once loaded, black were it the failed box.
        func corner() -> UIColor? {
            let image = ComponentTestHost.settledImage(of: window)
            return pixelColor(
                of: image, atX: Int((image.size.width - MediaStage.size.width) / 2 * image.scale) + 8,
                y: Int((image.size.height - MediaStage.size.height) / 2 * image.scale) + 8)
        }
        #expect(await waitUntilMedia { corner().map { colorsNearly($0, .red, tolerance: 0.1) } ?? false }, "the thumbnail shows")

        // With a thumbnail the engine's wait spinner (1 s after the failure) is the only one that can come.
        #expect(await waitUntilMedia(timeout: 6) { stageCentreHolds(window, otherThan: .red) }, "the spinner shows over the thumbnail")
        #expect(failures.value == 0)
        #expect(recorder.all.isEmpty)
        #expect(corner().map { colorsNearly($0, .red, tolerance: 0.1) } == true, "the thumbnail stays, no failed box over it")
    }

    @Test("an unresolved URL reports invalid_url without fetching")
    func unresolvedURLReportsInvalidURL() async {
        install()
        defer { MediaOrigin.end() }
        let recorder = HealthRecorder()
        let failures = CallCount()

        let window = MediaStage.mount(MediaVideo(url: "{{video}}", onFailure: { failures.value += 1 }))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { failures.value > 0 })

        #expect(recorder.all == [.init(campaignKey: MediaStage.campaign, kind: .video, cause: "invalid_url")])
        #expect(MediaOrigin.totalRequestCount() == 0)
    }

    // Guards the `MediaImage` branch for a non-blank thumbnail and `canShow` in `MediaVideo.open`.
    @Test("an unusable thumbnail is reported and does not hold back the spinner")
    func unusableThumbnailReportsAndAllowsSpinner() async {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("held-bad-thumb.mp4")
        MediaOrigin.set(.status(200, Data()), for: video, held: true)
        let recorder = HealthRecorder()

        let window = MediaStage.mount(MediaVideo(url: video.absoluteString, thumbnailUrl: "{{thumb}}"))
        defer { ComponentTestHost.unmount(window) }
        _ = await waitUntilMedia(timeout: MediaVideo.defaultSpinnerDelay + 0.3) { false }

        #expect(recorder.all == [.init(campaignKey: MediaStage.campaign, kind: .image, cause: "invalid_url")])
        #expect(Self.lit(ComponentTestHost.settledImage(of: window)))
        MediaOrigin.release(video)
    }

    // Guards the `showControls` branch in `MediaVideo.playerView` (OD-6).
    @Test("controls show only when showControls is on")
    func controlsOnlyWhenOn() async {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("held-controls.mp4")
        MediaOrigin.set(.status(200, Data()), for: video, held: true)

        let plain = MediaStage.mount(MediaVideo(url: video.absoluteString))
        #expect(await waitUntilMedia { !MediaOrigin.requests(for: video).isEmpty })
        #expect(Self.playerControllers(in: plain.rootViewController).isEmpty)
        ComponentTestHost.unmount(plain)

        let controlled = MediaStage.mount(MediaVideo(url: video.absoluteString, showControls: true))
        defer { ComponentTestHost.unmount(controlled) }
        #expect(await waitUntilMedia { !Self.playerControllers(in: controlled.rootViewController).isEmpty })
        #expect(Self.playerControllers(in: controlled.rootViewController).allSatisfy { $0.showsPlaybackControls })
        MediaOrigin.release(video)
    }

    // Guards the `.fileFailedToParse` case in the engine's `videoFailure(error:errorLogStatus:)` and
    // the `.decode` mapping in `mediaFailureCause(videoFailure:)`: random bytes in an
    // mp4 fail AVFoundation with -11829 (underlying OSStatus -12848), which used to be unmapped,
    // so a corrupt video showed the failed box and reported nothing. Local file and range cache.
    @Test("a corrupt mp4 reports decode once", arguments: ["file", "http"])
    func corruptMP4ReportsDecode(source: String) async throws {
        install()
        defer { MediaOrigin.end() }
        let bytes = Data((0..<8192).map { UInt8(truncatingIfNeeded: ($0 &* 2654435761) >> 7) })
        let url: String
        if source == "file" {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("corrupt-\(UUID().uuidString).mp4")
            try bytes.write(to: file)
            url = file.absoluteString
        } else {
            let video = MediaOrigin.url("corrupt.mp4")
            MediaOrigin.set(.status(200, bytes), for: video)
            url = video.absoluteString
        }
        let recorder = HealthRecorder()
        let failures = CallCount()

        let window = MediaStage.mount(MediaVideo(url: url, onFailure: { failures.value += 1 }))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { failures.value > 0 })
        _ = await waitUntilMedia(timeout: 0.3) { false }

        #expect(recorder.all == [.init(campaignKey: MediaStage.campaign, kind: .video, cause: "decode")])
        #expect(failures.value == 1)
    }

    // Guards `setPlaying(autoplay)` in `MediaVideoPlayback.open` and `.onChange(of: autoplay)` in
    // `MediaVideo.body`: a video authored not to play stays paused once loaded, and the flag turns
    // it on and off afterwards.
    @Test("autoplay off keeps a loaded video paused, and the flag then plays and pauses it")
    func autoplayFollowsTheFlag() async throws {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("autoplay.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)
        let pool = MediaServices.current.videoPool
        let model = PlayModel()

        let window = MediaStage.mount(AutoplayHost(model: model, url: video.absoluteString))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { pool.heldPlayer(for: "autoplay")?.avPlayer.currentItem?.status == .readyToPlay })
        let player = try #require(pool.heldPlayer(for: "autoplay"))
        _ = await waitUntilMedia(timeout: 0.5) { player.avPlayer.rate > 0 }
        #expect(player.avPlayer.rate == 0, "authored not to play")

        model.autoplay = true
        #expect(await waitUntilMedia { player.avPlayer.rate > 0 })
        model.autoplay = false
        #expect(await waitUntilMedia { player.avPlayer.rate == 0 })
    }

    // Guards `priority: poolPriority` in `MediaVideo.spec`: a reel the pager moves from next to the
    // settled page changes only the rank of its hold, and keeps its player and its request.
    @Test("a rank change moves the hold, not the player")
    func rankChangeMovesTheHold() async throws {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("rank.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)
        let pool = MediaServices.current.videoPool
        let model = RankModel()

        let window = MediaStage.mount(RankHost(model: model, url: video.absoluteString))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { pool.heldPlayer(for: "rank")?.avPlayer.currentItem?.status == .readyToPlay })
        let player = try #require(pool.heldPlayer(for: "rank"))
        #expect(pool.priority(of: "rank") == .viewerNext)
        let requests = MediaOrigin.requests(for: video).count

        model.priority = .viewerPage
        #expect(await waitUntilMedia { pool.priority(of: "rank") == .viewerPage }, "the hold moved to the new rank")
        _ = await waitUntilMedia(timeout: 0.3) { false }
        #expect(pool.heldPlayer(for: "rank") === player, "the same player, not a new borrow")
        #expect(MediaOrigin.requests(for: video).count == requests, "no second request")
    }

    @Test("a video that does not opt in keeps playing in the background")
    func backgroundIsIgnoredWithoutOptIn() async throws {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("no-background.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)
        let pool = MediaServices.current.videoPool

        let window = MediaStage.mount(MediaVideo(url: video.absoluteString, loop: true, playerKey: "no-background"))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { (pool.heldPlayer(for: "no-background")?.avPlayer.rate ?? 0) > 0 })
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        // The app is active again afterwards, so no later test starts in a resigned app.
        defer { NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil) }
        _ = await waitUntilMedia(timeout: 0.5) { pool.heldPlayer(for: "no-background")?.avPlayer.rate == 0 }
        #expect((pool.heldPlayer(for: "no-background")?.avPlayer.rate ?? 0) > 0)
    }

    // ID-01, ID-04 (owner decision). Guards the `MediaVisibilityProbe` in `MediaVideoContent`: a host
    // ScrollView keeps a video scrolled off screen mounted, so it used to play on unseen (and heard).
    // With `pausesWhenHidden` it pauses there and plays on from the same place when seen again.
    @Test("a video scrolled fully off screen pauses, and plays on from there when scrolled back")
    func scrolledOffScreenPauses() async throws {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("scrolled.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)
        let pool = MediaServices.current.videoPool

        let window = MediaStage.mount(ScrollView {
            VStack(spacing: 0) {
                MediaVideo(url: video.absoluteString, loop: true, pausesWhenHidden: true, playerKey: "scrolled")
                    .frame(height: MediaStage.size.height)
                Color.clear.frame(height: 4 * MediaStage.size.height)
            }
        })
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { (pool.heldPlayer(for: "scrolled")?.avPlayer.currentTime().seconds ?? 0) > 1 })
        let player = try #require(pool.heldPlayer(for: "scrolled"))
        let scrollView = try #require(Self.firstScrollView(in: window))

        scrollView.contentOffset = CGPoint(x: 0, y: 2 * MediaStage.size.height)

        #expect(await waitUntilMedia { player.avPlayer.timeControlStatus == .paused }, "paused while unseen")
        let pausedAt = player.avPlayer.currentTime().seconds
        ComponentTestHost.drainRunLoop(for: 0.5)
        #expect(abs(player.avPlayer.currentTime().seconds - pausedAt) < 0.05, "still where it paused")

        scrollView.contentOffset = .zero

        #expect(await waitUntilMedia { player.avPlayer.currentTime().seconds > pausedAt + 0.3 }, "plays on when seen")
        #expect(pool.heldPlayer(for: "scrolled") === player)
    }

    private static func firstScrollView(in view: UIView) -> UIScrollView? {
        if let scrollView = view as? UIScrollView { return scrollView }
        for subview in view.subviews { if let found = firstScrollView(in: subview) { return found } }
        return nil
    }

    /// A pool of one player reading through the fake origin, for every video the test draws.
    private func onePlayerPool() -> VideoPlayerPool {
        let loader = MediaServices.current.videoLoader
        let pool = VideoPlayerPool(
            maxPlayers: 1, makeItem: { mediaVideoItem(for: $0, loader: loader) },
            releaseItem: { loader.cancelLoading(for: $0) })
        MediaServices.override(videoPool: pool)
        return pool
    }

    /// A playing video under `key`, and a second one under "busy" whose bytes never arrive, so its
    /// item is not ready when the OS says no decoder is free.
    private func mountPlayingAndBusy(
        _ pool: VideoPlayerPool, replaceOnDecoderBusy: Bool = true, failed: CallCount = CallCount()
    ) async throws -> (playing: UIWindow, busy: UIWindow, busyPlayer: DigiaVideoPlayer) {
        let playing = MediaOrigin.url("playing.mp4")
        let stuck = MediaOrigin.url("busy.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: playing)
        MediaOrigin.set(.status(200, Data()), for: stuck, held: true)
        let first = MediaStage.mount(MediaVideo(url: playing.absoluteString, autoplay: true, playerKey: "playing"))
        #expect(await waitUntilMedia { (pool.heldPlayer(for: "playing")?.avPlayer.currentTime().seconds ?? 0) > 0.5 })
        let second = MediaStage.mount(MediaVideo(
            url: stuck.absoluteString, autoplay: true, playerKey: "busy",
            replaceOnDecoderBusy: replaceOnDecoderBusy, onFailure: { failed.value += 1 }))
        #expect(await waitUntilMedia { pool.heldPlayer(for: "busy") != nil })
        return (first, second, try #require(pool.heldPlayer(for: "busy")))
    }

    // Guards `replaceOnDecoderBusy: replaceOnDecoderBusy` in `MediaVideo.spec`: with the prop off a
    // decoder-busy video takes nobody's player. It shows its still, and the playing video plays on.
    @Test("with replaceOnDecoderBusy off a decoder-busy video takes nobody's player")
    func decoderBusyWithThePropOffTakesNobody() async throws {
        install()
        defer { MediaOrigin.end() }
        let pool = onePlayerPool()
        let failed = CallCount()
        let (first, second, busyPlayer) = try await mountPlayingAndBusy(pool, replaceOnDecoderBusy: false, failed: failed)
        defer { ComponentTestHost.unmount(first); ComponentTestHost.unmount(second) }

        simulateDecoderBusy(busyPlayer)

        #expect(await waitUntilMedia { pool.heldPlayer(for: "busy") == nil }, "the busy video shows its still")
        #expect((pool.heldPlayer(for: "playing")?.avPlayer.rate ?? 0) > 0, "the playing video plays on")
        #expect(failed.value == 0, "decoder busy is not a failure")
    }

    // Guards `volume: volume` in `MediaVideo.spec` (W8-03; Flutter Y8-02, Android `configuredVolume...`):
    // the authored level reaches the player independent of mute, so unmuting gives that level. How the
    // engine sets and keeps it, also on a reused player, is the engine's (`VideoShowingTests`).
    @Test("the authored volume reaches the player and is the level after unmute")
    func authoredVolumeReachesThePlayer() async throws {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("volume.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)
        let pool = MediaServices.current.videoPool
        let model = MuteModel()

        let window = MediaStage.mount(VolumeHost(model: model, url: video.absoluteString, key: "pip", volume: 0.5))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { pool.heldPlayer(for: "pip") != nil })
        let player = try #require(pool.heldPlayer(for: "pip"))
        #expect(player.avPlayer.isMuted)
        #expect(player.avPlayer.volume == 0.5, "set while muted")

        model.muted = false
        #expect(await waitUntilMedia { !player.avPlayer.isMuted })
        #expect(player.avPlayer.volume == 0.5, "audible at the authored level")
    }

    // C-5: guards the owed `onFullScreen(false)` in `MediaPlayerControllerView.dismantleUIViewController`.
    // A view taken away while AVKit's full screen was up never hears its delegate again.
    @Test("dismantling the controls view while in full screen reports full screen ended")
    func dismantleInFullScreenReportsEnd() async {
        var reported: [Bool] = []
        let view = MediaPlayerControllerView(
            player: AVPlayer(), gravity: .resizeAspect, onFullScreen: { reported.append($0) },
            onReadyForDisplay: { _ in })
        let coordinator = view.makeCoordinator()
        coordinator.onFullScreen = view.onFullScreen
        let controller = AVPlayerViewController()
        controller.delegate = coordinator
        coordinator.playerViewController(
            controller, willBeginFullScreenPresentationWithAnimationCoordinator: PendingTransitionCoordinator())
        #expect(reported == [true])

        MediaPlayerControllerView.dismantleUIViewController(controller, coordinator: coordinator)
        #expect(controller.delegate == nil)
        #expect(await waitUntilMedia { reported == [true, false] })
        #expect(!coordinator.inFullScreen)
        _ = await waitUntilMedia(timeout: 0.2) { false }
        #expect(reported == [true, false], "reported once")
    }

    // C-5: a video with controls dismissed while AVKit's full screen was up closes its showing:
    // its pool lease goes, so the videos below get the playback back.
    @Test("a video dismissed in AVKit full screen closes its showing")
    func dismissedInFullScreenCloses() async throws {
        install()
        defer { MediaOrigin.end() }
        let video = MediaOrigin.url("fullscreen.mp4")
        MediaOrigin.set(.status(200, try testkitAsset("movie.mp4")), for: video)
        let pool = MediaServices.current.videoPool
        let model = ShownModel()

        let window = MediaStage.mount(ControlsHost(model: model, url: video.absoluteString))
        defer { ComponentTestHost.unmount(window) }
        #expect(await waitUntilMedia { !Self.playerControllers(in: window.rootViewController).isEmpty })
        #expect(await waitUntilMedia { pool.heldPlayer(for: "fullscreen") != nil })
        let controller = try #require(Self.playerControllers(in: window.rootViewController).first)
        let delegate = try #require(controller.delegate)
        delegate.playerViewController?(
            controller, willBeginFullScreenPresentationWithAnimationCoordinator: PendingTransitionCoordinator())

        model.shown = false
        #expect(await waitUntilMedia { pool.heldPlayer(for: "fullscreen") == nil },
                "the showing closes and gives its player back")
    }

    /// The players the window's layers draw.
    private static func drawnPlayers(in view: UIView) -> [AVPlayer] {
        // A video view draws through the engine player's layer, a sublayer of its own.
        let own = ([view.layer] + (view.layer.sublayers ?? [])).compactMap { ($0 as? AVPlayerLayer)?.player }
        return own + view.subviews.flatMap { drawnPlayers(in: $0) }
    }

    private static func playerControllers(in controller: UIViewController?) -> [AVPlayerViewController] {
        guard let controller else { return [] }
        let own = (controller as? AVPlayerViewController).map { [$0] } ?? []
        return own + controller.children.flatMap { playerControllers(in: $0) }
    }

    /// Whether something lighter than the backdrop is drawn in the stage box.
    private static func lit(_ image: UIImage) -> Bool {
        let scale = image.scale
        let box = CGRect(
            x: (image.size.width - MediaStage.size.width) / 2, y: (image.size.height - MediaStage.size.height) / 2,
            width: MediaStage.size.width, height: MediaStage.size.height)
        return stride(from: box.minX + 4, to: box.maxX - 4, by: 2).contains { x in
            stride(from: box.minY + 4, to: box.maxY - 4, by: 2).contains { y in
                pixelColor(of: image, atX: Int(x * scale), y: Int(y * scale)).map { !colorsNearly($0, backdrop, tolerance: 0.2) } ?? false
            }
        }
    }
}
}

// R2-02 / R3-02: the video must animate with its view when the PIP or the floater expands and
// collapses. Guards `PlayerLayerView.layerClass = AVPlayerLayer`: a sublayer framed in
// `layoutSubviews` with actions disabled gets no `bounds` animation and jumps to its end size.
@MainActor
@Suite("MediaVideo layer view", .tags(.media, .component))
struct PlayerLayerViewAnimationTests {
    @Test("a frame change inside UIView.animate animates the video layer's bounds")
    func videoLayerFollowsTheViewsAnimation() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.isHidden = false
        defer { window.isHidden = true }
        let view = PlayerLayerView(frame: CGRect(x: 0, y: 0, width: 120, height: 200))
        window.addSubview(view)
        let player = DigiaVideoPlayer()
        defer { player.release() }
        view.apply(player: player, gravity: .resizeAspectFill, onReady: { _ in })
        window.layoutIfNeeded()

        UIView.animate(withDuration: 1) {
            view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
            view.layoutIfNeeded()
        }

        let video = try #require(
            (view.layer as? AVPlayerLayer) ?? view.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first
        )
        #expect(video.player === player.avPlayer)
        #expect(video.animation(forKey: "bounds") != nil || video.animation(forKey: "bounds.size") != nil)
        view.layer.removeAllAnimations()
    }
}
