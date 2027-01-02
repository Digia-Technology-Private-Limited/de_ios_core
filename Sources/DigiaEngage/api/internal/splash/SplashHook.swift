import UIKit

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

/// Starts the splash on its own, with no call from the app.
///
/// It listens for the first window to become visible, or the first scene to connect, and hands that
/// trigger to the controller before the app's first frame. The first trigger decides, once; the
/// listeners are removed at that point, so a hot start never shows it (iOS has no warm start).
/// Installing is cheap and idempotent: it only adds three observers.
@MainActor
final class SplashHook {
    /// The process's hook. Only `SDKInstance.newSplashProcessForTesting` replaces it.
    static var shared = SplashHook()

    /// Whether the process started with no UI to show. The production check unless a test answers for a launch
    /// in the background.
    private let isInBackground: @MainActor (UIWindowScene?) -> Bool

    init(inBackground: (@MainActor (UIWindowScene?) -> Bool)? = nil) {
        isInBackground = inBackground ?? { SplashHook.inBackground($0) }
    }

    private var installed = false
    private var gate = SplashLaunchGate()
    private var observers: [NSObjectProtocol] = []

    /// From the Objective-C `+load`, at process start. UIKit is not up yet, so nothing here may read
    /// `UIApplication`: the app cannot have UI yet.
    func installFromLoad() {
        install()
    }

    /// The fallback, as the first statement of `initialize`. If the app's first screen is already up,
    /// the splash is skipped with `late_init` instead of arming.
    func installFromInitialize() {
        guard #available(iOS 17, *), !installed else { return }
        if Self.appUIVisible() {
            installed = true
            SplashController.shared.arm()
            SplashController.shared.skip("late_init")
            return
        }
        install()
        // A scene that connected before this ran fires no connect trigger, and the first window may
        // already be visible: decide from its state now. A background scene still defers.
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let scene = scenes.first(where: { $0.activationState != .background }) ?? scenes.first {
            sceneWillConnect(scene)
        }
    }

    private func install() {
        guard #available(iOS 17, *), !installed else { return }
        installed = true
        SplashController.shared.arm()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: .main) { [weak self] note in
            let scene = note.object as? UIWindowScene
            MainActor.assumeIsolated { self?.sceneWillConnect(scene) }  // trap-safe: observer on queue .main
        })
        observers.append(center.addObserver(forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: .main) { [weak self] note in
            let window = note.object as? UIWindow
            MainActor.assumeIsolated { self?.windowBecameVisible(window) }  // trap-safe: observer on queue .main
        })
        // A deferred launch decides at the first of these. `willEnterForeground` comes first, and the
        // SDK sends `app_opened` from it, so the decision must land before that: see `willEnterForeground()`.
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willEnterForeground() }  // trap-safe: observer on queue .main
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameActive() }  // trap-safe: observer on queue .main
        })
    }

    private func sceneWillConnect(_ scene: UIWindowScene?) {
        handle(gate.sceneWillConnect(inBackground: isInBackground(scene)), scene: scene)
    }

    private func windowBecameVisible(_ window: UIWindow?) {
        guard let window else { return }
        let outcome = gate.windowBecameVisible(
            isOwn: window.rootViewController is SplashRootMarker,
            isPlainWindow: type(of: window) == UIWindow.self,
            inBackground: isInBackground(window.windowScene))
        handle(outcome, scene: window.windowScene)
    }

    /// The app is coming to the foreground after a background launch: decide now, before the SDK sends
    /// `app_opened` and resumes its campaigns. `SDKInstance.appWillEnterForeground()` calls this first
    /// as well, so the order holds whichever observer runs first. The scene is `.foregroundInactive`
    /// here, which can already host the splash window. Idempotent: the gate decides once.
    func willEnterForeground() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState != .background }
        handle(gate.becameForeground(), scene: scene)
    }

    private func becameActive() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        handle(gate.becameForeground(), scene: scene)
    }

    private func handle(_ outcome: SplashLaunchGate.Outcome, scene: UIWindowScene?) {
        switch outcome {
        case .ignore:
            return
        case .deferToForeground:
            SplashController.shared.deferLaunch()
        case .decide:
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers = []
            SplashController.shared.launch(scene: scene)
        }
    }

    /// The process was started with no UI to show. For a scene, its own state says so: at a normal cold
    /// start `UIApplication.applicationState` still reads `.background` until the scene activates, so
    /// it cannot be used there. Only an app with no scenes falls back on it.
    private static func inBackground(_ scene: UIWindowScene?) -> Bool {
        let state = UIApplication.shared.applicationState
        let result = scene.map { $0.activationState == .background } ?? (state == .background)
        log.d("Splash trigger (sceneState=\(scene?.activationState.rawValue ?? -1), appState=\(state.rawValue), background=\(result))")
        return result
    }

    /// The app already has something on screen: a connected scene in the foreground with a visible
    /// window, or, in an app with no scenes, an active app with a visible window.
    private static func appUIVisible() -> Bool {
        let app = UIApplication.shared
        let sceneUp = app.connectedScenes.contains { scene in
            guard let windowScene = scene as? UIWindowScene else { return false }
            return windowScene.activationState == .foregroundActive && windowScene.windows.contains { !$0.isHidden }
        }
        let windowUp = app.connectedScenes.isEmpty && app.applicationState == .active
            && app.windows.contains { !$0.isHidden }
        return sceneUp || windowUp
    }
}

/// Marks the splash's own root view controller, so its window never counts as a trigger.
protocol SplashRootMarker {}
