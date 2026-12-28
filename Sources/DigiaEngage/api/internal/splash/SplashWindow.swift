import SwiftUI
import UIKit

/// The splash's own window: one level above the app's, never key, attached to the scene the app is
/// launching into. It covers whatever the app shows from its first frame, and the app's window keeps
/// the key so touches go back to it the moment this one hides.
@available(iOS 17, *)
@MainActor
final class SplashWindow {
    private(set) var window: UIWindow?
    private var orientation: SplashOrientation?

    /// Shows the splash. `onFirstDraw` fires once, on the first display-link frame after the window is
    /// on screen: that is when the timers start.
    func present(
        config: SplashConfig, campaignKey: String, gate: SplashGateReporter, scene: UIWindowScene?, onFirstDraw: @escaping () -> Void
    ) {
        // insetSurface keeps the canvas inside the safe areas; the bars around it are opaque black.
        let background = config.safeAreaMode == .insetSurface
            ? UIColor.black : Self.backgroundColor(config.canvas.background, scene: scene)
        let hosting = SplashHostingController(
            rootView: SplashView(config: config, campaignKey: campaignKey, gate: gate),
            statusBarStyle: Self.statusBarStyle(for: background), onFirstDraw: onFirstDraw)
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.windowLevel = .normal + 1
        window.rootViewController = hosting
        if config.safeAreaMode == .insetSurface {
            window.backgroundColor = .black
        } else if case .solid = config.canvas.background {
            window.backgroundColor = background
        } else if case .image = config.canvas.background {
            // An image background waits in the ready gate: an opaque theme fill keeps the live app from
            // showing through while it decodes.
            window.backgroundColor = Self.imageFill(scene: scene)
        }
        self.window = window
        if let scene { orientation = SplashOrientation.lockIfPhone(scene: scene, excluding: window) }
        window.isHidden = false
    }

    /// The background's one colour: a solid's, or a gradient's first stop. Image and video backgrounds have none.
    private static func backgroundColor(_ paint: CampaignCanvasPaint, scene: UIWindowScene?) -> UIColor? {
        let color: CampaignColor?
        switch paint {
        case .solid(let value): color = value
        case .gradient(_, _, _, _, _, _, _, let stops): color = stops.first?.color
        default: color = nil
        }
        guard let color else { return nil }
        let system: ColorScheme = (scene?.traitCollection.userInterfaceStyle ?? .light) == .dark ? .dark : .light
        return UIColor(CampaignCanvasTheme.shared.color(color, isDark: CampaignCanvasTheme.shared.isDark(system)))
    }

    /// White, or black in dark: the opaque fill behind an image background.
    private static func imageFill(scene: UIWindowScene?) -> UIColor {
        let system: ColorScheme = (scene?.traitCollection.userInterfaceStyle ?? .light) == .dark ? .dark : .light
        return CampaignCanvasTheme.shared.isDark(system) ? .black : .white
    }

    /// One status bar style for the whole splash: light icons on a dark background, dark icons on a light
    /// one, and light icons when the background has no single colour.
    private static func statusBarStyle(for background: UIColor?) -> UIStatusBarStyle {
        guard let background else { return .lightContent }
        var white: CGFloat = 0
        background.getWhite(&white, alpha: nil)
        return white < 0.5 ? .lightContent : .darkContent
    }

    /// Fades out over 0.2 s, then hides the window and gives the orientation back.
    func fadeOut(completion: @escaping () -> Void) {
        guard let window else { completion(); return }
        UIView.animate(withDuration: 0.2, animations: { window.alpha = 0 }) { [weak self] _ in
            MainActor.assumeIsolated {  // trap-safe: UIView completion runs on the main thread
                self?.detach()
                completion()
            }
        }
    }

    func detach() {
        window?.isHidden = true
        (window?.rootViewController as? SplashHostingController)?.stop()
        window?.rootViewController = nil
        window = nil
        orientation?.restore()
        orientation = nil
    }
}

@available(iOS 17, *)
private final class SplashHostingController: UIHostingController<SplashView>, SplashRootMarker {
    private var link: CADisplayLink?
    private var onFirstDraw: (() -> Void)?
    private let statusBarStyle: UIStatusBarStyle

    init(rootView: SplashView, statusBarStyle: UIStatusBarStyle, onFirstDraw: @escaping () -> Void) {
        self.statusBarStyle = statusBarStyle
        self.onFirstDraw = onFirstDraw
        super.init(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let link = CADisplayLink(target: LinkTarget { [weak self] in self?.tick() }, selector: #selector(LinkTarget.fire))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func tick() {
        guard view.window != nil, let first = onFirstDraw else { return }
        onFirstDraw = nil
        link?.invalidate()
        link = nil
        first()
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    // The portrait lock is a request on the scene; this keeps the splash's own window upright.
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .portrait
    }
    override var shouldAutorotate: Bool { true }
    override var preferredStatusBarStyle: UIStatusBarStyle { statusBarStyle }
}

/// A display link holds its target strongly, so a plain closure holder keeps the view controller out of the cycle.
@MainActor
private final class LinkTarget: NSObject {
    private let body: () -> Void
    init(_ body: @escaping () -> Void) { self.body = body }
    @objc func fire() { body() }
}

/// Locks an iPhone to portrait while the splash shows and gives back exactly what the host allowed.
///
/// Phones only: an iPad, or any window with a shortest side of 600 pt or more, is never locked. The
/// restore uses the host's own supported mask, read before the lock, never a constant.
@available(iOS 17, *)
@MainActor
final class SplashOrientation {
    private let scene: UIWindowScene
    private let hostMask: UIInterfaceOrientationMask
    private weak var hostRoot: UIViewController?

    /// Test only: the bounds the large-screen check reads, so a test can show a tablet-sized host on a phone
    /// simulator. Nil is the scene's own bounds.
    nonisolated(unsafe) static var sceneBoundsForTesting: (@MainActor (UIWindowScene) -> CGRect)?
    /// Test only: told every orientation mask the splash asks the scene for (the lock, then the restore).
    nonisolated(unsafe) static var geometryRequestForTesting: (@MainActor (UIInterfaceOrientationMask) -> Void)?
    /// Test only: the orientations the app declares, in place of the test host's Info.plist. Nil reads Info.plist.
    nonisolated(unsafe) static var declaredOrientationsForTesting: (@MainActor () -> UIInterfaceOrientationMask?)?

    private init(scene: UIWindowScene, hostMask: UIInterfaceOrientationMask, hostRoot: UIViewController?) {
        self.scene = scene
        self.hostMask = hostMask
        self.hostRoot = hostRoot
    }

    /// Whether this launch is on a phone whose app cannot be portrait: its Info.plist declares orientations and
    /// none is portrait. The splash is portrait only and is never forced onto such an app (UIKit raises
    /// `UIApplicationInvalidInterfaceOrientation` for an orientation the app does not declare), so it skips.
    /// A large screen is never locked, so it is never landscape only here. False when nothing is declared.
    static func landscapeOnly(scene: UIWindowScene?) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        if let scene {
            let bounds = sceneBoundsForTesting?(scene) ?? scene.coordinateSpace.bounds
            if isLargeScreen(shortestSide: min(bounds.width, bounds.height)) { return false }
        }
        let declared = declaredOrientationsForTesting?() ?? declaredInInfoPlist()
        guard let declared, !declared.isEmpty else { return false }
        return !declared.contains(.portrait)
    }

    /// The iPhone orientations Info.plist declares (the `~iphone` list first), nil when it declares none.
    private static func declaredInInfoPlist() -> UIInterfaceOrientationMask? {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let names = (info["UISupportedInterfaceOrientations~iphone"] ?? info["UISupportedInterfaceOrientations"])
            as? [String] else { return nil }
        var mask: UIInterfaceOrientationMask = []
        for name in names {
            switch name {
            case "UIInterfaceOrientationPortrait": mask.insert(.portrait)
            case "UIInterfaceOrientationPortraitUpsideDown": mask.insert(.portraitUpsideDown)
            case "UIInterfaceOrientationLandscapeLeft": mask.insert(.landscapeLeft)
            case "UIInterfaceOrientationLandscapeRight": mask.insert(.landscapeRight)
            default: break
            }
        }
        return mask
    }

    static func lockIfPhone(scene: UIWindowScene, excluding splash: UIWindow) -> SplashOrientation? {
        let bounds = sceneBoundsForTesting?(scene) ?? scene.coordinateSpace.bounds
        guard UIDevice.current.userInterfaceIdiom == .phone,
              !isLargeScreen(shortestSide: min(bounds.width, bounds.height)) else { return nil }
        let hostWindow = scene.windows.first { $0 !== splash && !$0.isHidden }
        let root = hostWindow?.rootViewController
        var mask = UIApplication.shared.supportedInterfaceOrientations(for: hostWindow)
        if let root { mask.formIntersection(root.supportedInterfaceOrientations) }
        guard mask.contains(.portrait) else {
            DigiaLogger().i("Splash does not lock portrait — the app does not support it")
            return nil
        }
        let lock = SplashOrientation(scene: scene, hostMask: mask, hostRoot: root)
        root?.setNeedsUpdateOfSupportedInterfaceOrientations()
        geometryRequestForTesting?(.portrait)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { @Sendable _ in }
        return lock
    }

    func restore() {
        hostRoot?.setNeedsUpdateOfSupportedInterfaceOrientations()
        Self.geometryRequestForTesting?(hostMask)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: hostMask)) { @Sendable _ in }
    }
}
