import AVFoundation
import Foundation
import UIKit
@testable import DigiaEngage

/// What the launch splash does to its host's screen while it shows, and what it gives back: the orientation
/// lock, the status bar icons, the audio session, and the windows and scenes that come and go around it.
let yamlSplashChromeHandlers: [String: YamlHandler] = [
    "assertOrientation": assertOrientation,
    "assertStatusBar": assertStatusBar,
    "setHostStatusBar": setHostStatusBar,
    "setAudioSession": setAudioSession,
    "assertAudioSession": assertAudioSession,
    "openWindow": openWindow,
]

// MARK: The host's root

/// The host window's root, for a splash test that gives its host an app-level setting: the orientations the app
/// declares (`launchApp hostOrientations`) and the status bar icons it sets (`setHostStatusBar`). It holds the
/// ordinary host root as its only child, so the screen is the same. Used only when one of the two is given.
final class YamlSplashHostRoot: UIViewController {
    var style: UIStatusBarStyle
    let orientations: UIInterfaceOrientationMask?
    private let content: UIViewController

    init(content: UIViewController, orientations: UIInterfaceOrientationMask?, style: UIStatusBarStyle) {
        self.content = content
        self.orientations = orientations
        self.style = style
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(content)
        content.view.frame = view.bounds
        content.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(content.view)
        content.didMove(toParent: self)
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        orientations ?? content.supportedInterfaceOrientations
    }
    override var shouldAutorotate: Bool { true }
    override var preferredStatusBarStyle: UIStatusBarStyle { style }
}

private func orientationMask(_ names: [String]) -> UIInterfaceOrientationMask {
    var mask: UIInterfaceOrientationMask = []
    for name in names {
        switch name {
        case "portrait": mask.insert(.portrait)
        case "landscapeLeft": mask.insert(.landscapeLeft)
        case "landscapeRight": mask.insert(.landscapeRight)
        default: break
        }
    }
    return mask
}

private func statusBarStyle(_ icons: String?) -> UIStatusBarStyle {
    switch icons {
    case "light": return .lightContent
    case "dark": return .darkContent
    default: return .default
    }
}

/// The root a splash test mounts in its host window: the host's own, or, when the test gave its host an
/// app-level setting, that root inside a wrapper that carries it.
@MainActor
func splashHostRoot(_ world: YamlWorld, _ root: UIViewController) -> UIViewController {
    guard world.isSplashTest else { return root }
    let splash = world.splash
    guard splash.hostOrientations != nil || splash.hostStatusBar != nil else { return root }
    return YamlSplashHostRoot(
        content: root, orientations: splash.hostOrientations.map(orientationMask),
        style: statusBarStyle(splash.hostStatusBar))
}

// MARK: Orientation

/// What the splash does to the host's orientation, now. The lock is the orientation the splash last asked the
/// scene for (portrait); the restore is the host's own declared set asked for again, exactly.
@MainActor private func assertOrientation(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "assertOrientation")
    await world.settle()
    let requests = world.splash.orientationRequests
    let locked = requests.last == .portrait
    func describe(_ mask: UIInterfaceOrientationMask) -> String {
        var out: [String] = []
        if mask.contains(.portrait) { out.append("portrait") }
        if mask.contains(.landscapeLeft) { out.append("landscapeLeft") }
        if mask.contains(.landscapeRight) { out.append("landscapeRight") }
        if mask.contains(.portraitUpsideDown) { out.append("portraitUpsideDown") }
        return "[" + out.joined(separator: ", ") + "]"
    }
    guard let want = args["locked"] as? Bool else {
        throw YamlTestFailure("assertOrientation: needs locked", expected: "locked: true | false", line: world.step.line)
    }
    if locked != want {
        throw YamlTestFailure(
            "the splash's orientation lock", expected: want ? "held in portrait" : "not held",
            actual: "scene asked for \(requests.map(describe))", line: world.step.line)
    }
    if want {
        guard args["to"] as? String == "portrait" else {
            throw YamlTestFailure("assertOrientation: locked true needs to: portrait", line: world.step.line)
        }
        // The splash's own window supports portrait only.
        guard let root = world.splashWindows.first?.rootViewController,
              root.supportedInterfaceOrientations == .portrait
        else {
            throw YamlTestFailure(
                "the splash window's orientation", expected: "portrait only", line: world.step.line)
        }
        return
    }
    if let restored = args["restored"] as? [Any] {
        let expected = orientationMask(restored.compactMap { $0 as? String })
        // What the host reports: the app's set (Info.plist) cut down by its root's own.
        guard let window = world.window, let root = window.rootViewController else {
            throw YamlTestFailure("assertOrientation: no host is up", line: world.step.line)
        }
        var host = UIApplication.shared.supportedInterfaceOrientations(for: window)
        host.formIntersection(root.supportedInterfaceOrientations)
        if host != expected {
            throw YamlTestFailure(
                "the host's orientations", expected: describe(expected), actual: describe(host), line: world.step.line)
        }
        // When the splash locked the scene, it asked for the declared set again, not an empty list or a default.
        if let last = requests.last, last != expected {
            throw YamlTestFailure(
                "the orientations the splash gave back", expected: describe(expected), actual: describe(last),
                line: world.step.line)
        }
    }
}

// MARK: Status bar

/// The icons the topmost visible window's root controller asks for: the splash's own window while it shows
/// (and fades), else the host's.
@MainActor private func assertStatusBar(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "assertStatusBar")
    await world.settle()
    let want = args["icons"] as? String ?? ""
    guard want == "light" || want == "dark" else {
        throw YamlTestFailure("assertStatusBar: icons", expected: "light or dark", actual: want, line: world.step.line)
    }
    let top = world.splashWindows.max { $0.windowLevel < $1.windowLevel } ?? world.window
    guard let style = top?.rootViewController?.preferredStatusBarStyle else {
        throw YamlTestFailure("assertStatusBar: no window is up", line: world.step.line)
    }
    let actual = style == .lightContent ? "light" : style == .darkContent ? "dark" : "default"
    if actual != want {
        throw YamlTestFailure("status bar icons", expected: want, actual: actual, line: world.step.line)
    }
}

/// The host sets its own icon style. Queued before a launch (as a host does in its start-up code); while the
/// splash shows it is a change the splash must not overwrite.
@MainActor private func setHostStatusBar(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "setHostStatusBar")
    let icons = args["icons"] as? String ?? ""
    guard icons == "light" || icons == "dark" else {
        throw YamlTestFailure("setHostStatusBar: icons", expected: "light or dark", actual: icons, line: world.step.line)
    }
    world.splash.hostStatusBar = icons
    guard world.launched else { return }
    guard let root = world.window?.rootViewController as? YamlSplashHostRoot else {
        throw YamlTestFailure(
            "setHostStatusBar: the host has no root of its own",
            expected: "setHostStatusBar before launchApp, so the host mounts one", line: world.step.line)
    }
    root.style = statusBarStyle(icons)
    root.setNeedsStatusBarAppearanceUpdate()
}

// MARK: Audio session

private let audioCategories: [String: AVAudioSession.Category] = [
    "soloAmbient": .soloAmbient, "ambient": .ambient, "playback": .playback,
]

func applyAudioSession(_ name: String) {
    guard let category = audioCategories[name] else { return }
    try? AVAudioSession.sharedInstance().setCategory(category)
}

@MainActor private func setAudioSession(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "setAudioSession")
    let category = args["category"] as? String ?? ""
    guard audioCategories[category] != nil else {
        throw YamlTestFailure(
            "setAudioSession: category", expected: "soloAmbient, ambient or playback", actual: category,
            line: world.step.line)
    }
    if world.launched { applyAudioSession(category) } else { world.splash.pendingAudioSession = category }
}

@MainActor private func assertAudioSession(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "assertAudioSession")
    await world.settle()
    let want = args["category"] as? String ?? ""
    let current = AVAudioSession.sharedInstance().category
    let actual = audioCategories.first { $0.value == current }?.key ?? current.rawValue
    if actual != want {
        throw YamlTestFailure("audio session category", expected: want, actual: actual, line: world.step.line)
    }
}

// MARK: Windows and scenes

/// A window that is not a plain `UIWindow`, as an alert or a keyboard window is.
private final class YamlAlertLikeWindow: UIWindow {}

@MainActor private func openWindow(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "openWindow")
    let kind = args["kind"] as? String ?? ""
    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
        throw YamlTestFailure("openWindow: no scene is up", line: world.step.line)
    }
    switch kind {
    case "plain", "alert":
        let window = kind == "plain" ? UIWindow(windowScene: scene) : YamlAlertLikeWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        world.splash.openedWindows.append(window)
    case "scene":
        NotificationCenter.default.post(name: UIScene.willConnectNotification, object: scene)
    default:
        throw YamlTestFailure(
            "openWindow: kind", expected: "plain, alert or scene", actual: kind, line: world.step.line)
    }
}
