import AVFoundation
import Foundation
import Testing
import UIKit
@testable import DigiaEngage

/// The launch splash as the host app sees it: its startup-work handles and its
/// dismissed handler, both made again at every launch as a host app makes them.
/// Mirrors `handlers/splash.dart`.
///
/// Everything the driver does for the splash beyond its six commands runs only
/// for test files in a `splash` folder (`isSplashTest`); every other test takes
/// the path it always took.
@MainActor
final class YamlSplash {
    var countsDismissals = false
    var dismissed = 0
    var handles: [AppLoading] = []

    /// `beginAppLoading` calls (their `maxWait` in seconds) made while the app
    /// was not running.
    var pending: [TimeInterval] = []
}

/// The launch splash commands (tests/splash).
let yamlSplashHandlers: [String: YamlHandler] = [
    "beginAppLoading": { world, args in
        let maxWait = (args["maxWait"] as? YamlDuration).map { Double($0.milliseconds) / 1000 } ?? 10
        if world.launched {
            world.splash.handles.append(Digia.splash.beginAppLoading(maxWait: maxWait))
        } else {
            world.splash.pending.append(maxWait)
        }
    },
    "finishAppLoading": { world, _ in
        for handle in world.splash.handles { handle.finish() }
    },
    "assertAppLoading": { world, args in
        guard let handle = world.splash.handles.last else {
            throw YamlTestFailure(
                "no beginAppLoading this launch",
                expected: "beginAppLoading before assertAppLoading",
                line: world.step.line)
        }
        let showing = handle.isSplashShowing
        if showing != args["showing"] as? Bool {
            throw YamlTestFailure(
                "isSplashShowing", expected: "\(args["showing"] ?? "nil")", actual: "\(showing)",
                line: world.step.line)
        }
    },
    "setOnDismissed": { world, _ in
        world.splash.countsDismissals = true
        // A new handler replaces the last one: a new spy, counting from 0.
        if world.launched {
            world.splash.dismissed = 0
            installOnDismissed(world.splash)
        }
    },
    "assertOnDismissed": { world, args in
        let count = world.splash.dismissed
        if count != args["count"] as? Int {
            throw YamlTestFailure(
                "onDismissed calls this launch", expected: "\(args["count"] ?? "nil")", actual: "\(count)",
                line: world.step.line)
        }
    },
    "assertSplash": { world, args in
        guard args["visible"] != nil || args["revealed"] != nil || args["campaign"] != nil else {
            throw YamlTestFailure(
                "assertSplash: nothing to check", expected: "visible, revealed or campaign",
                line: world.step.line)
        }
        let controller = SplashController.shared
        let visible = controller.phase == .showing || controller.phase == .leaving
        let actual = [
            "visible": "\(visible)",
            "revealed": "\(visible && controller.contentRevealed)",
            "campaign": controller.shownCampaignKey ?? "none",
        ]
        for key in ["visible", "revealed", "campaign"] {
            guard let want = args[key], "\(want)" != actual[key] else { continue }
            throw YamlTestFailure(
                "splash \(key)", expected: "\(want)", actual: "\(actual)", line: world.step.line)
        }
    },
    "assertSplashVideo": { world, args in
        let want = args["playing"] as? Bool ?? false
        @MainActor func findSplashPlayer() -> AVPlayer? {
            @MainActor func walk(_ view: UIView) -> AVPlayer? {
                if let sp = view as? SplashPlayerView, let player = sp.videoLayer?.player {
                    return player
                }
                for sub in view.subviews {
                    if let found = walk(sub) { return found }
                }
                return nil
            }
            for win in world.splashWindows {
                if let p = walk(win) { return p }
            }
            return nil
        }
        let deadline = Date().addingTimeInterval(want ? 2.5 : 0.35)
        var lastPlaying: Bool?
        repeat {
            if let player = findSplashPlayer() {
                let isPlaying = player.rate > 0 || player.timeControlStatus == .playing
                lastPlaying = isPlaying
                if isPlaying == want && want {
                    return
                }
                if !want && isPlaying {
                    // Fail fast when we expected paused and it is actually playing!
                    throw YamlTestFailure(
                        "splash video playing",
                        expected: "playing: false",
                        actual: "playing: true (rate=\(player.rate), status=\(player.timeControlStatus.rawValue))",
                        line: world.step.line)
                }
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        } while Date() <= deadline
        guard let actual = lastPlaying else {
            throw YamlTestFailure(
                "assertSplashVideo: no splash video player active",
                expected: "playing: \(want)",
                actual: "no SplashPlayerView found in splashWindows (\(world.splashWindows.count))",
                line: world.step.line)
        }
        if actual != want {
            throw YamlTestFailure(
                "splash video playing",
                expected: "playing: \(want)",
                actual: "playing: \(actual)",
                line: world.step.line)
        }
    },
]

extension YamlWorld {
    /// The test file sits in `tests/splash/`.
    var isSplashTest: Bool { yamlDir.lastPathComponent == "splash" }
}

@MainActor private func installOnDismissed(_ splash: YamlSplash) {
    Digia.splash.onDismissed { splash.dismissed += 1 }
}

/// Run by `launchApp` before `initialize`: a new process for the splash, which
/// reads its cache again, with these test doubles in place of its production
/// dependencies:
/// - `download`, a fake: serves the Test Kit media from disk and fails as the
///   real downloader does;
/// - `nowMs` and `now`, fake clocks: the test's, so `advanceTime` and `setTime`
///   move them;
/// - `timer`, a fake: sleeps on the test's clock;
/// - `inBackground`, a stub: whether the test launched the app in the background.
///
/// Then the hook is installed as the loader's `+load` installs it at process
/// start, and the host app's own start-up calls are made, before `initialize` as
/// an app makes them first in `didFinishLaunching`: its `onDismissed` handler
/// and the `beginAppLoading` calls the test made while the app was not running.
/// The launch decision comes later, with the scene (`scheduleSplashSceneConnect`).
@MainActor
func prepareSplashLaunch(_ world: YamlWorld) {
    guard world.isSplashTest else { return }
    let splash = world.splash
    splash.dismissed = 0
    splash.handles = []
    let time = world.time
    let clock = world.clock
    SDKInstance.shared.newSplashProcessForTesting(
        download: YamlSplashDownloader.download,
        nowMs: { time.monotonicMs },
        now: { Date(timeIntervalSince1970: Double(time.wallMs) / 1000) },
        timer: { ms, run in
            Task { @MainActor in
                // A cancelled sleep means the test's clock is gone with its process.
                guard (try? await clock.sleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000)) != nil else { return }
                run()
            }
        },
        inBackground: { [weak world] _ in world?.inBackground ?? false })
    // What the Objective-C `+load` calls at process start.
    SplashBootstrap.installFromLoad()
    if splash.countsDismissals { installOnDismissed(splash) }
    for maxWait in splash.pending {
        splash.handles.append(Digia.splash.beginAppLoading(maxWait: maxWait))
    }
    splash.pending = []
}

/// Run by `launchApp` as `initialize` is called: the scene connects, as it does
/// for a real app once `didFinishLaunching` has returned, and that decides the
/// launch splash. The real `UIScene.willConnectNotification` is posted for the
/// test's scene (the one its windows are made on), so the hook's own observer
/// decides, not a test entry.
///
/// The task is queued ahead of the campaign fetch `initialize` starts, so the
/// scene connects while the fetch is in flight: the decision reads the cache as
/// the process started with, never the splash this launch is about to select.
@MainActor
func scheduleSplashSceneConnect(_ world: YamlWorld) {
    guard world.isSplashTest else { return }
    Task { @MainActor [weak world] in
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        NotificationCenter.default.post(name: UIScene.willConnectNotification, object: scene)
        // The observer runs inside the post, so the hook has decided by now (a launch in the background
        // defers instead). The hook's other trigger, the test's window becoming visible, would decide later
        // and hide a scene-connect that does not.
        if world?.inBackground != true, SplashController.shared.phase == .armed {
            Issue.record(Comment(rawValue: "the launch splash did not decide when the scene connected"))
        }
    }
}

/// Run by `stopApp` and test teardown: the process is gone, and its splash with
/// it. The original production splash is put back as it was.
@MainActor
func restoreSplashProcess(_ world: YamlWorld) {
    guard world.isSplashTest else { return }
    SDKInstance.shared.restoreSplashProcessForTesting()
}

extension YamlWorld {
    /// What `settle` waits for: a splash cache job (selection, download), the
    /// window's first frame and the content's reveal (both come from the
    /// display link, in real time), and the fade out.
    var splashIsBusy: Bool {
        guard isSplashTest else { return false }
        let controller = SplashController.shared
        if controller.isSelecting || controller.phase == .leaving { return true }
        return controller.phase == .showing && !controller.contentRevealed
    }

    /// The splash is its own window above the app's.
    var splashWindows: [UIWindow] {
        guard isSplashTest else { return [] }
        return UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { $0.rootViewController is SplashRootMarker && !$0.isHidden }
    }
}

/// What `assertGolden` captures in a splash test: the phone host with the splash window
/// over it, as a user sees the screen. The splash draws in its own window, so a capture
/// of the host window alone would miss it.
///
/// The simulator's real screen is not the golden phone, and the splash window is made on
/// the scene, so it takes the scene's frame and the device's own safe area. Here it takes
/// the host's frame and the golden phone's insets (`GoldenScreen`), the way the host
/// window is made, so every stack captures the same surface. Called only for splash tests.
///
/// A splash video plays for real, but `CALayer.render(in:)` draws no frame of an
/// `AVPlayerLayer`, so the capture shows the poster the video sits on: frozen, whatever the
/// playback position.
@MainActor
func splashGoldenImage(_ world: YamlWorld, host: UIWindow, settled: Bool) -> UIImage {
    let windows = world.splashWindows.sorted { $0.windowLevel < $1.windowLevel }
    for window in windows {
        window.frame = host.frame
        if let root = window.rootViewController { GoldenScreen.pinSafeArea(of: root) }
        window.layoutIfNeeded()
    }
    func capture() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.preferredRange = .standard
        // 1x, as `ComponentTestHost.renderImage`: a pixel in the PNG is a point.
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: host.bounds, format: format).image { context in
            for window in [host] + windows {
                (window.layer.presentation() ?? window.layer).render(in: context.cgContext)
            }
        }
        return GoldenScreen.shadeSafeArea(of: image)
    }
    var image = capture()
    guard settled else { return image }
    var lastBytes = image.cgImage?.dataProvider?.data as Data?
    for _ in 0..<20 {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let next = capture()
        let nextBytes = next.cgImage?.dataProvider?.data as Data?
        if let lastBytes, let nextBytes, lastBytes == nextBytes { return next }
        image = next
        lastBytes = nextBytes
    }
    return image
}

/// A fake for the SDK's splash downloader: a working one that serves the Test
/// Kit's media from disk, as the image stub does for the canvas (the SDK's own
/// downloader uses a session no test URL protocol reaches).
enum YamlSplashDownloader {
    private static let rasterExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "avif"]

    @Sendable static func download(_ urlString: String) async throws -> Data {
        // Only Test Kit media is served; any other URL fails.
        guard let url = URL(string: urlString), url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "testkit.local"
        else { throw SplashDownloadError.badResponse }
        guard let workspace = FixtureLoader.workspaceURL() else { throw SplashDownloadError.network }
        let assets = workspace.appendingPathComponent("testkit/mock-server")
        let relative = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !relative.isEmpty, !relative.contains(".."),
           let data = try? Data(contentsOf: assets.appendingPathComponent(relative))
        {
            return data
        }
        // A Test Kit asset the mock server does not ship is the strawberry,
        // unless `mockMedia failMissing`.
        let isRaster = rasterExtensions.contains(url.pathExtension.lowercased())
        guard isRaster, !YamlImageStubLoader.failMissing,
              let strawberry = try? Data(contentsOf: assets.appendingPathComponent("assets/strawberry.jpg"))
        else { throw SplashDownloadError.badResponse }
        return strawberry
    }
}
