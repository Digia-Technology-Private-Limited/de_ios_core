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
    var recordsShowing = false
    var dismissed = 0
    /// What `isSplashShowing` read inside the handler, at each call (`setOnDismissed { recordShowing }`).
    var sawShowing: [Bool] = []
    /// True while `Digia.splash.onDismissed` is still executing (the driver sets it around the call).
    var registering = false
    /// The handler ran while `registering` was true (`assertOnDismissed { duringRegistration }`).
    var calledDuringRegistration = false
    var handles: [AppLoading] = []

    /// `beginAppLoading` calls (their `maxWait` in seconds) made while the app
    /// was not running.
    var pending: [TimeInterval] = []

    /// What `mockMedia` set and what the downloader was asked for.
    let media = YamlSplashMedia()

    /// A media widget added to the splash's ready gate (`launchApp: { holdSplashMedia }`), every time counted
    /// from the launch on the test clock.
    struct HeldMedia {
        /// When it registers with the gate (0: at once, before the first draw).
        var registerAfterMs = 0
        /// When it reports ready; nil never does.
        var readyAfterMs: Int?
        /// How many times it reports ready, in a row.
        var times = 1
    }

    /// `launchApp: { holdSplashMedia }` for this launch.
    var heldMedia: HeldMedia?

    /// `holdFirstDrawForever` for a first draw that never comes.
    static let neverDrawn = Int.max

    /// `launchApp: { suppressSplashDraw }` for this launch: nil, `neverDrawn`, or the ms the first draw is
    /// withheld on the test clock.
    var suppressDrawMs: Int?

    /// The display's own first-draw signal reached the splash's gate this launch (it is then held, delivered
    /// later or never). A settle waits for it so the timer a withheld draw sets is on the test clock first.
    var drawSignalSeen = false

    /// `launchApp: { lateInitialize: true }`: `initialize` runs after the app's first screen is up.
    var lateInit = false

    /// `launchApp: { deferInitialize: true }`: the splash decides, draws and leaves before `initialize`, which
    /// runs at `initializeSdk`.
    var deferInitialize = false
    /// What `initializeSdk` runs: the rest of the launch that `deferInitialize` held back.
    var deferredInitialize: (@MainActor () async throws -> Void)?

    /// `launchApp: { osUnsupported: true }`: the OS floor reads unsupported.
    var osUnsupported = false

    /// `launchApp: { splashInstall: initialize }`: the Objective-C loader is not linked, so the hook installs from
    /// `initialize`.
    var installFromInitialize = false
    /// The scene reads as not up yet while `initialize` runs (the fallback path's decision waits for a window).
    var sceneDown = false

    /// `launchApp: { hostOrientations }` for this launch: the app's declared set, or nil for the default.
    var hostOrientations: [String]?
    /// The host's own status bar icons (`light` or `dark`), set by `setHostStatusBar`; nil when it set none.
    var hostStatusBar: String?
    /// An audio session category `setAudioSession` queued for the next launch.
    var pendingAudioSession: String?
    /// Every orientation the splash asked the scene for this launch, in order.
    var orientationRequests: [UIInterfaceOrientationMask] = []
    /// Windows `openWindow` made.
    var openedWindows: [UIWindow] = []
    /// Windows hidden so the splash sees only the test's own host, shown again when the process ends.
    var hiddenWindows: [UIWindow] = []
    /// Every splash video player view seen this launch (kept, so a view that has gone is still counted).
    var seenVideos: [SplashPlayerView] = []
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
    "setOnDismissed": { world, args in
        if args["throws"] as? Bool == true, world.isSplashTest {
            throw YamlTestFailure(
                "setOnDismissed: throws is not available on iOS",
                expected: "a test that skips iOS: a Swift closure cannot throw", line: world.step.line)
        }
        if args["recordShowing"] != nil { try requireSplashTest(world, "setOnDismissed recordShowing") }
        world.splash.countsDismissals = true
        world.splash.recordsShowing = args["recordShowing"] as? Bool ?? false
        // A new handler replaces the last one: a new spy, counting from 0.
        if world.launched {
            world.splash.dismissed = 0
            world.splash.sawShowing = []
            world.splash.calledDuringRegistration = false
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
        if let want = args["sawShowing"] as? Bool {
            try requireSplashTest(world, "assertOnDismissed sawShowing")
            let saw = world.splash.sawShowing
            guard world.splash.recordsShowing, !saw.isEmpty, saw.allSatisfy({ $0 == want }) else {
                throw YamlTestFailure(
                    "isSplashShowing inside the onDismissed handler", expected: "\(want) in every call",
                    actual: saw.isEmpty ? "no call recorded (setOnDismissed { recordShowing: true } first)" : "\(saw)",
                    line: world.step.line)
            }
        }
        if let want = args["duringRegistration"] as? Bool {
            try requireSplashTest(world, "assertOnDismissed duringRegistration")
            let actual = world.splash.calledDuringRegistration
            if actual != want {
                throw YamlTestFailure(
                    "onDismissed handler ran inside the setOnDismissed call", expected: "\(want)",
                    actual: "\(actual)", line: world.step.line)
            }
        }
    },
    "assertSplash": { world, args in
        guard args["visible"] != nil || args["revealed"] != nil || args["campaign"] != nil else {
            throw YamlTestFailure(
                "assertSplash: nothing to check", expected: "visible, revealed or campaign",
                line: world.step.line)
        }
        let controller = SplashController.shared
        // Up is the splash that has not decided to leave: once its timers say leave it is gone as far as its
        // timeline goes, and the fade out (a real animation) is waited for by `waitForAnimationToEnd`.
        let visible = controller.phase == .showing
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
    "corruptSplashCache": corruptSplashCache,
    "persistUserId": persistUserId,
    "recreateHost": { world, _ in
        throw YamlTestFailure(
            "recreateHost: iOS never shows the splash again for a recreated host",
            expected: "a test that skips iOS: the splash decides once per process, at the first scene connect",
            line: world.step.line)
    },
    "destroyHost": destroyHost,
    "initializeSdk": initializeSdk,
    "redrawSplash": redrawSplash,
    "runOn": runOn,
]

// MARK: Launch arguments

/// Run by `launchApp` before it boots: the splash-only launch arguments, for this launch only (a `launchApp`
/// without them puts each back to its default).
@MainActor
func noteSplashLaunchArgs(_ world: YamlWorld, _ args: [String: Any]) throws {
    guard world.isSplashTest else {
        let splashOnly = [
            "holdSplashMedia", "suppressSplashDraw", "lateInitialize", "deferInitialize", "osUnsupported",
            "restoredHost", "hostOrientations", "orientationQueryDelay", "splashInstall",
        ]
        if let key = splashOnly.first(where: { args[$0] != nil }) {
            throw YamlTestFailure(
                "launchApp \(key) is for splash tests only", expected: "the test file in a folder named splash",
                line: world.step.line)
        }
        return
    }
    let splash = world.splash
    func fail(_ message: String, _ expected: String, _ actual: Any?) -> YamlTestFailure {
        YamlTestFailure(message, expected: expected, actual: "\(actual ?? "nil")", line: world.step.line)
    }
    // Held media: nothing, `true` (never ready), a duration (ready that long after the launch), or a map.
    let hold = args["holdSplashMedia"]
    if hold == nil || hold is NSNull || hold as? Bool == false {
        splash.heldMedia = nil
    } else if hold as? Bool == true {
        splash.heldMedia = YamlSplash.HeldMedia()
    } else if let ms = splashDurationMs(hold) {
        splash.heldMedia = YamlSplash.HeldMedia(readyAfterMs: ms)
    } else if let map = hold as? [String: Any] {
        if let unknown = map.keys.first(where: { !["readyAfter", "registerAfter", "times"].contains($0) }) {
            throw fail("launchApp: holdSplashMedia has an unknown key \"\(unknown)\"", "readyAfter, registerAfter, times", unknown)
        }
        var held = YamlSplash.HeldMedia()
        if let value = map["readyAfter"] {
            guard let ms = splashDurationMs(value) else { throw fail("launchApp: holdSplashMedia readyAfter", "a duration", value) }
            held.readyAfterMs = ms
        }
        if let value = map["registerAfter"] {
            guard let ms = splashDurationMs(value) else { throw fail("launchApp: holdSplashMedia registerAfter", "a duration", value) }
            held.registerAfterMs = ms
        }
        if let value = map["times"] {
            guard let times = value as? Int, times >= 1 else { throw fail("launchApp: holdSplashMedia times", "a count of 1 or more", value) }
            held.times = times
        }
        splash.heldMedia = held
    } else {
        throw fail("launchApp: holdSplashMedia is not true, a duration or a map", "true, a duration like 800ms or { readyAfter, registerAfter, times }", hold)
    }
    // A withheld first draw: `true` (never), or a duration on the test clock.
    let suppress = args["suppressSplashDraw"]
    if suppress == nil || suppress is NSNull || suppress as? Bool == false {
        splash.suppressDrawMs = nil
    } else if suppress as? Bool == true {
        splash.suppressDrawMs = YamlSplash.neverDrawn
    } else if let ms = splashDurationMs(suppress) {
        splash.suppressDrawMs = ms
    } else {
        throw fail("launchApp: suppressSplashDraw is not true or a duration", "true or a duration like 5s", suppress)
    }
    splash.lateInit = args["lateInitialize"] as? Bool ?? false
    splash.deferInitialize = args["deferInitialize"] as? Bool ?? false
    splash.osUnsupported = args["osUnsupported"] as? Bool ?? false
    if let install = args["splashInstall"] {
        guard install as? String == "initialize" else {
            throw fail("launchApp: splashInstall", "initialize", install)
        }
    }
    splash.installFromInitialize = args["splashInstall"] as? String == "initialize"
    // `orientationQueryDelay` slows the platform channel Flutter reads its declared orientations through; iOS reads
    // them at once, so it has nothing to delay and the argument changes nothing.
    if args["restoredHost"] != nil {
        throw fail(
            "launchApp: restoredHost is not available on iOS",
            "a runOn section that leaves iOS out", args["restoredHost"])
    }
    if splash.deferInitialize && splash.lateInit {
        throw fail("launchApp: deferInitialize and lateInitialize are different orders", "one of them", "both")
    }
    // The app's declared orientations, for this launch.
    if let declared = args["hostOrientations"] {
        let names = ["portrait", "landscapeLeft", "landscapeRight"]
        guard let list = declared as? [Any], !list.isEmpty,
              list.allSatisfy({ ($0 as? String).map(names.contains) ?? false })
        else {
            throw fail("launchApp: hostOrientations", "a list of portrait, landscapeLeft, landscapeRight", declared)
        }
        splash.hostOrientations = list.compactMap { $0 as? String }
    } else {
        splash.hostOrientations = nil
    }
    // In a splash test `host` applies to every launch that names it, not only the first.
    if let host = args["host"] as? String {
        world.phoneHost = host == "phone" || host == "phoneLandscape"
        world.sidewaysHost = host == "phoneLandscape"
        world.tabletHost = host == "tablet"
    }
}

/// A duration in milliseconds: a number (ms), a `YamlDuration`, or text like `800ms`, `2s`, `1m`, `1h`, `2d`.
func splashDurationMs(_ value: Any?) -> Int? {
    if let duration = value as? YamlDuration { return Int(duration.milliseconds) }
    if let ms = value as? Int { return ms }
    guard let text = value as? String else { return nil }
    let units: [(suffix: String, ms: Int)] = [("ms", 1), ("s", 1_000), ("m", 60_000), ("h", 3_600_000), ("d", 86_400_000)]
    for (suffix, ms) in units where text.hasSuffix(suffix) {
        if let number = Int(text.dropLast(suffix.count)) { return number * ms }
    }
    return nil
}

/// Run by `launchApp` before `initialize`: whether the app's first screen is drawn first, so the host window is
/// up when the splash decides or `initialize` looks for it. A late `initialize` is one; so is a host that
/// declares orientations (the lock reads the host window's own set), a tablet (the lock reads its size), and a
/// launch that defers `initialize` (the splash has decided before it).
@MainActor
func splashDrawsScreenBeforeInitialize(_ world: YamlWorld) -> Bool {
    guard world.isSplashTest, !world.splash.installFromInitialize else { return false }
    return world.splash.lateInit || world.splash.hostOrientations != nil || world.tabletHost
        || world.splash.deferInitialize
}

// MARK: Gates shared by every splash command

@MainActor func requireSplashTest(_ world: YamlWorld, _ command: String) throws {
    guard world.isSplashTest else {
        throw YamlTestFailure(
            "\(command) is for splash tests only", expected: "the test file in a folder named splash",
            line: world.step.line)
    }
}

@MainActor func requireStopped(_ world: YamlWorld, _ command: String) throws {
    guard !world.launched else {
        throw YamlTestFailure(
            "\(command) works only while the app is not running",
            expected: "before launchApp or after stopApp", line: world.step.line)
    }
}

// MARK: Commands that change what the next launch finds, or what the host does

/// Damages the cache the next launch reads, in the files and preferences as the cache keeps them. `config`: the
/// slot's config file becomes valid JSON whose campaign is empty, which reads as a cache entry but does not parse
/// as a splash; the slot's pointer and media files stay. `file`: one media file of the slot is deleted.
/// `manifest`: the slot's stored pointer is replaced by `value`. `root`: the cache folder is replaced by a plain
/// file, so nothing in it can be reached; it is back with the next `clearState` launch.
@MainActor private func corruptSplashCache(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "corruptSplashCache")
    try requireStopped(world, "corruptSplashCache")
    let part = args["part"] as? String ?? ""
    guard let root = SplashStore.defaultRoot else {
        throw YamlTestFailure("corruptSplashCache: the splash cache folder is unknown", line: world.step.line)
    }
    if part == "root" {
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: root.path, contents: Data("not a folder".utf8)) else {
            throw YamlTestFailure("corruptSplashCache: could not replace the cache folder", line: world.step.line)
        }
        return
    }
    let slotName = args["slot"] as? String ?? ""
    guard let slot = SplashStore.Slot(rawValue: slotName) else {
        throw YamlTestFailure(
            "corruptSplashCache: unknown slot", expected: "test or chosen", actual: slotName, line: world.step.line)
    }
    guard let entry = SplashController.shared.store.entry(slot) else {
        throw YamlTestFailure(
            "corruptSplashCache: the \(slotName) slot holds nothing",
            expected: "a cached splash in the \(slotName) slot", line: world.step.line)
    }
    func cachedFile(_ folder: String, _ name: String) throws -> URL {
        let url = root.appendingPathComponent(folder).appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw YamlTestFailure(
                "corruptSplashCache: the cache has no such file", expected: "\(name) in \(folder)",
                line: world.step.line)
        }
        return url
    }
    switch part {
    case "config":
        try Data(#"{"campaign":{}}"#.utf8).write(to: cachedFile("configs", entry.configFile), options: .atomic)
    case "file":
        guard let name = entry.assets.values.sorted().first else {
            throw YamlTestFailure(
                "corruptSplashCache: the \(slotName) slot has no media file", expected: "a splash with media",
                line: world.step.line)
        }
        try FileManager.default.removeItem(at: cachedFile("assets", name))
    case "manifest":
        guard let value = args["value"] as? String else {
            throw YamlTestFailure(
                "corruptSplashCache: part manifest needs a value", expected: "value: <text>", line: world.step.line)
        }
        UserDefaultsLocalStorage().scoped("splash").set(value, forKey: slot.rawValue)
    default:
        throw YamlTestFailure(
            "corruptSplashCache: unknown part", expected: "config, file, manifest or root", actual: part,
            line: world.step.line)
    }
}

/// Writes the saved user id as a previous session left it: no session rotation, no cache drop, no change handler.
/// The user hash the SDK keeps beside it stays as it was: only a saved user reads it.
@MainActor private func persistUserId(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "persistUserId")
    try requireStopped(world, "persistUserId")
    let userId = args["userId"]
    guard userId == nil || userId is NSNull || userId is String else {
        throw YamlTestFailure(
            "persistUserId: userId has the wrong type", expected: "a string or null", actual: "\(userId ?? "nil")",
            line: world.step.line)
    }
    let identity = UserDefaultsLocalStorage().scoped("identity")
    if let userId = userId as? String {
        identity.set(userId, forKey: IdentityManager.keyUserId)
    } else {
        identity.remove(forKey: IdentityManager.keyUserId)
    }
}

/// The host goes away for good under the splash: the scene disconnects, as the system does when it discards a
/// scene, and the splash's own observer abandons it. The app's window is the test's, so nothing else changes.
@MainActor private func destroyHost(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "destroyHost")
    guard world.launched,
          let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
    else {
        throw YamlTestFailure(
            "destroyHost: no host is up", expected: "a launched app with a scene", line: world.step.line)
    }
    NotificationCenter.default.post(name: UIScene.didDisconnectNotification, object: scene)
}

/// Runs the `initialize` that `launchApp { deferInitialize }` held back, as the host's late start-up does.
@MainActor private func initializeSdk(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "initializeSdk")
    guard let run = world.splash.deferredInitialize else {
        throw YamlTestFailure(
            "initializeSdk: no initialize is waiting", expected: "launchApp { deferInitialize: true } before it",
            line: world.step.line)
    }
    world.splash.deferredInitialize = nil
    try await run()
}

/// The splash surface is shown again so its first-draw signal reaches the splash a second time, as when its
/// view moves to another window: the window goes off the screen and back, then the first-draw signal arrives.
/// iOS reports the first draw once per window, so the signal is delivered through the splash's own hook for it.
@MainActor private func redrawSplash(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "redrawSplash")
    let controller = SplashController.shared
    guard controller.phase == .showing else {
        throw YamlTestFailure(
            "redrawSplash: no splash is showing", expected: "a splash on screen", line: world.step.line)
    }
    for window in world.splashWindows {
        window.isHidden = true
        window.isHidden = false
    }
    controller.redrawForTesting()
}

extension YamlWorld {
    /// The test file sits in `tests/splash/`.
    var isSplashTest: Bool { yamlDir.lastPathComponent == "splash" }
}

@MainActor private func installOnDismissed(_ splash: YamlSplash) {
    splash.registering = true
    Digia.splash.onDismissed {
        splash.dismissed += 1
        if splash.registering { splash.calledDuringRegistration = true }
        if splash.recordsShowing { splash.sawShowing.append(SplashController.shared.isSplashShowing) }
    }
    splash.registering = false
}

// MARK: runOn

/// Runs `steps` on a listed stack and skips them elsewhere, reported with the reason. Every step is checked
/// against the contract first, whichever stacks run it.
@MainActor private func runOn(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "runOn")
    let outer: YamlStep = world.step
    let known: Set<String> = ["flutter", "android", "ios"]
    guard let rawStacks = args["stacks"] as? [Any], !rawStacks.isEmpty,
          rawStacks.allSatisfy({ ($0 as? String).map(known.contains) ?? false })
    else {
        throw YamlTestFailure(
            "runOn: stacks", expected: "a non-empty list of flutter, android, ios", actual: "\(args["stacks"] ?? "nil")",
            line: outer.line)
    }
    let stacks = rawStacks.compactMap { $0 as? String }
    guard let reason = args["reason"] as? String, !reason.trimmingCharacters(in: .whitespaces).isEmpty else {
        throw YamlTestFailure("runOn: needs a reason", expected: "reason: <why only these stacks>", line: outer.line)
    }
    guard let rawSteps = args["steps"] as? [Any], !rawSteps.isEmpty else {
        throw YamlTestFailure("runOn: needs steps", expected: "a non-empty list of steps", line: outer.line)
    }
    guard let contract = world.contract else {
        throw YamlTestFailure("runOn: no contract is loaded", line: outer.line)
    }
    var steps: [(step: YamlStep, args: [String: Any])] = []
    for raw in rawSteps {
        let step: YamlStep
        if let name = raw as? String {
            step = YamlStep(name: name, rawArg: nil, line: outer.line, written: "- \(name)")
        } else if let map = raw as? [String: Any], map.count == 1, let (name, value) = map.first {
            step = YamlStep(
                name: name, rawArg: value is NSNull ? nil : value, line: outer.line,
                written: "- \(name): \(YamlMatch.json(value))")
        } else {
            throw YamlTestFailure(
                "runOn: malformed step", expected: "a bare command name or a map with exactly one command key",
                actual: "\(raw)", line: outer.line)
        }
        do {
            steps.append((step, try contract.bind(step)))
        } catch let failure as YamlTestFailure {
            throw YamlTestFailure(
                "runOn step \(step.name): \(failure.message)", expected: failure.expected, actual: failure.actual,
                line: outer.line)
        }
    }
    guard stacks.contains("ios") else {
        print("runOn skipped on ios: \(reason)")
        return
    }
    defer { world.step = outer }
    for (step, bound) in steps {
        world.step = step
        guard let handler = world.handlers[step.name] else {
            throw YamlTestFailure("runOn: no handler registered for \"\(step.name)\"", line: outer.line)
        }
        do {
            try await handler(world, bound)
            await world.settle()
        } catch let failure as YamlTestFailure {
            throw YamlTestFailure(
                "runOn step \(step.name): \(failure.message)", expected: failure.expected, actual: failure.actual,
                line: outer.line)
        }
    }
}

// MARK: The splash process

/// Run by `launchApp` before `initialize`: a new process for the splash, which
/// reads its cache again, with these test doubles in place of its production
/// dependencies:
/// - `download`, a fake or the real downloader over loopback: serves the Test
///   Kit media and fails as the real downloader does (`YamlSplashMedia`);
/// - `nowMs` and `now`, fake clocks: the test's, so `advanceTime` and `setTime`
///   move them;
/// - `timer`, a fake: sleeps on the test's clock;
/// - `inBackground`, a stub: whether the test launched the app in the background;
/// - `osSupported`, the OS floor; `firstDrawGate` and `heldMedia`, the launch's timing arguments.
///
/// Then the hook is installed as the loader's `+load` installs it at process
/// start (unless the test says the loader is not linked), and the host app's own
/// start-up calls are made, before `initialize` as an app makes them first in
/// `didFinishLaunching`: its `onDismissed` handler and the `beginAppLoading` calls the test made while the app
/// was not running. The launch decision comes later, with the scene (`scheduleSplashSceneConnect`).
@MainActor
func prepareSplashLaunch(_ world: YamlWorld) {
    guard world.isSplashTest else { return }
    let splash = world.splash
    splash.dismissed = 0
    splash.sawShowing = []
    splash.calledDuringRegistration = false
    splash.handles = []
    splash.media.startLaunch()
    splash.drawSignalSeen = false
    splash.orientationRequests = []
    splash.seenVideos = []
    let time = world.time
    let clock = world.clock
    let timer: (Int, @escaping @MainActor () -> Void) -> Void = { ms, run in
        Task { @MainActor in
            // A cancelled sleep means the test's clock is gone with its process.
            guard (try? await clock.sleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000)) != nil else { return }
            run()
        }
    }
    let media = splash.media
    // The splash's clocks step with the test clock: `advanceTime` moves the wall and monotonic time whole, then the
    // timers wake one due time at a time, and a timer must read the time it was due at, not the end of the step.
    let startMonotonicMs = 1_000_000_000
    let steppedMonotonicMs: @Sendable () -> Int = { MainActor.assumeIsolated { startMonotonicMs + Int((clock.nowSeconds * 1000).rounded()) } }
    SDKInstance.shared.newSplashProcessForTesting(
        download: { url in try await media.download(url) },
        nowMs: steppedMonotonicMs,
        now: { Date(timeIntervalSince1970: Double(time.wallMs - Int64(time.monotonicMs - steppedMonotonicMs())) / 1000) },
        timer: timer,
        inBackground: { [weak world] _ in (world?.inBackground ?? false) || (world?.splash.sceneDown ?? false) },
        osSupported: !splash.osUnsupported,
        // The display's own first-draw signal reaches the gate; the draw is delivered at once, later on the test
        // clock, or never.
        firstDrawGate: splash.suppressDrawMs.map { ms in
            { [weak splash] deliver in
                splash?.drawSignalSeen = true
                if ms != YamlSplash.neverDrawn { timer(ms, deliver) }
            }
        },
        // One more media widget in the ready gate: it registers and reports ready on the test clock, or never.
        heldMedia: splash.heldMedia.map { held in
            { register, ready in
                if held.registerAfterMs == 0 { register() } else { timer(held.registerAfterMs, register) }
                if let ms = held.readyAfterMs {
                    timer(ms) { for _ in 0..<held.times { ready() } }
                }
            }
        })
    // What the orientation lock reads and does: the test host's size (a tablet host on a phone simulator), and
    // every orientation it asks the scene for.
    SplashOrientation.sceneBoundsForTesting = { [weak world] scene in
        guard let world else { return scene.coordinateSpace.bounds }
        if world.tabletHost { return CGRect(x: 0, y: 0, width: 1024, height: 768) }
        return world.window?.bounds ?? scene.coordinateSpace.bounds
    }
    SplashOrientation.geometryRequestForTesting = { [weak splash] mask in splash?.orientationRequests.append(mask) }
    // The app's declared orientations (Info.plist) are the launch's `hostOrientations`; none named reads the test
    // host's own Info.plist.
    SplashOrientation.declaredOrientationsForTesting = splash.hostOrientations.map { names in { orientationMask(names) } }
    // What `setAudioSession` queued: the host's category, set before the splash attaches.
    if let category = splash.pendingAudioSession {
        splash.pendingAudioSession = nil
        applyAudioSession(category)
    }
    // What the loader's `+load` calls at process start. A late initialize is an app whose loader never ran:
    // `initialize` itself finds the app's screen already up. The fallback path installs from `initialize`.
    if !splash.lateInit && !splash.installFromInitialize { SplashBootstrap.installFromLoad() }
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
    guard world.isSplashTest, !world.splash.lateInit, !world.splash.installFromInitialize,
          !world.splash.deferInitialize
    else { return }
    Task { @MainActor [weak world] in
        postSplashSceneConnect(world)
    }
}

/// Posts the real scene-connect notification for the test's scene, which the hook decides on.
@MainActor
func postSplashSceneConnect(_ world: YamlWorld?) {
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

/// Run by `stopApp` and test teardown: the process is gone, and its splash with
/// it. The original production splash is put back as it was, and what the test did to the host's screen
/// (windows it opened or hid, the orientation hooks) goes with the process.
@MainActor
func restoreSplashProcess(_ world: YamlWorld) {
    guard world.isSplashTest else { return }
    SDKInstance.shared.restoreSplashProcessForTesting()
    SplashOrientation.sceneBoundsForTesting = nil
    SplashOrientation.geometryRequestForTesting = nil
    SplashOrientation.declaredOrientationsForTesting = nil
    let splash = world.splash
    for window in splash.openedWindows { window.isHidden = true }
    splash.openedWindows = []
    for window in splash.hiddenWindows { window.isHidden = false }
    splash.hiddenWindows = []
    splash.deferredInitialize = nil
    splash.sceneDown = false
    // A host that declared only landscape (`hostOrientations`) rotated the real scene; the process is gone,
    // so the scene goes back to portrait. Left sideways, the next test's 390x844 window is taller than the
    // screen and every touch below its height lands off-screen. UIKit ignores touches until the rotation's
    // transition ends, which needs the main actor this teardown holds, so `settle` waits for that part.
    for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
    where scene.interfaceOrientation != .portrait {
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
        let until = Date().addingTimeInterval(2)
        while scene.interfaceOrientation != .portrait && Date() < until {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }
}

/// Hides every window that is not the test's own, so the splash (and the app UI check of the fallback install)
/// sees only the host the test mounts. Shown again when the process ends.
@MainActor
func hideForeignWindows(_ world: YamlWorld) {
    for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
        for window in scene.windows where !window.isHidden && window !== world.window {
            window.isHidden = true
            world.splash.hiddenWindows.append(window)
        }
    }
}

/// Run by test teardown, after the process is gone: the cache the test left is dropped. The sample app is the
/// test host, and its own splash hook reads that cache when the app starts, so a cache left behind would show
/// a splash over the first tests of the next run. Splash tests only.
@MainActor
func clearSplashCache(_ world: YamlWorld) {
    guard world.isSplashTest else { return }
    clearSplashFiles()
    for slot in SplashStore.Slot.allCases { SplashController.shared.store.dropPointer(slot) }
    world.splash.media.reset()
}

/// A fresh install: the cache folder holds nothing (and is a folder again if a test made it a plain file).
@MainActor
func clearSplashFiles() {
    guard let root = SplashStore.defaultRoot else { return }
    try? FileManager.default.removeItem(at: root)
}

extension YamlWorld {
    /// What `settle` waits for: a splash cache job (selection, download, the sweep after a show), the
    /// window's first frame and the content's reveal (both come from the display link, in real time), and
    /// the fade out. A download a `mockMedia` rule holds is not waited for.
    var splashIsBusy: Bool {
        guard isSplashTest else { return false }
        let controller = SplashController.shared
        if controller.isSweeping { return true }
        if controller.isSelecting && splash.media.heldCount == 0 { return true }
        guard controller.phase == .showing else { return false }
        if splash.suppressDrawMs != nil {
            // A first draw that is held back is delivered on the test clock, which does not move while the
            // driver waits. Only the display's own signal is waited for: it sets the timer on that clock.
            if !splash.drawSignalSeen { return true }
            if !controller.hasDrawn { return false }
        }
        // Held media reveals on the test clock too: only the display's first frame is waited for.
        if splash.heldMedia != nil && !controller.contentRevealed { return !controller.hasDrawn }
        return !controller.contentRevealed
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

