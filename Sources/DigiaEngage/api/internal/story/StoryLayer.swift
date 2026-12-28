import Combine
import SwiftUI
import UIKit
internal import DigiaVideoEngine

/// How long a story opened from a rail takes to fade in; the same on every stack.
let storyFadeInDuration: TimeInterval = 0.2

/// Test seam for where the story layer appears. The package's test bundle runs without a host app,
/// where a modal presentation never gets its view laid out; tests of a story opening set a
/// controller here and the layer is added as a full-size child of it instead. Never set in
/// production, where `nil` leaves the presentation below unchanged.
@MainActor var storyLayerContainerOverride: UIViewController?

/// The one full-screen layer every story viewer opens in: the inline rail's story (classic and
/// canvas) and the story floater's.
///
/// A layer of its own, because a rail can sit inside a nudge, and a nudge is a modal of its own:
/// a story drawn in the host's layer would open underneath it. The floater draws its
/// grow-from-window hero inside this same layer, from the window's position on screen, so both
/// surfaces open the story the same way.
///
/// Presented as an `.overFullScreen` `UIHostingController` on the app's top-most view controller,
/// and deliberately NOT in a separate `UIWindow`. A raw secondary window works in a UIKit /
/// React-Native host, but in a SwiftUI `App`/`WindowGroup` host it renders its first frame and
/// then stays inert: SwiftUI never drives its update loop (frozen progress bar) and it never joins
/// the active responder chain (dead tap zones, swipe-dismiss and CTA). A modal presentation is
/// live and interactive in BOTH lifecycles. Being a UIKit modal layered above any React-Native
/// Fabric surface, it still owns its touches outright — without competing with Fabric's
/// `RCTSurfaceTouchHandler` — mirroring the isolation Android gets from a `Dialog`.
///
/// The layer itself never animates and never dims: presenting and dismissing are both instant and
/// the background is clear, so what arrives is whatever the content draws — a fade for a rail
/// (`fadeIn`), the hero for the floater. Each surface owns one instance, so a floater's layer and
/// a rail's never replace one another.
@MainActor
final class StoryLayer {
    /// The currently-presented controller. Weak because UIKit retains a presented controller for
    /// us; we only need it to drive dismissal.
    private weak var presented: UIViewController?

    var isPresented: Bool { presented != nil }
    /// Why the last `present` returned false, for the caller's health record; nil after one that began.
    private(set) var refusal: String?
    /// Called when the layer goes away without `dismiss`: the app dismissed it (or the screen under it).
    var onEndedOutside: (() -> Void)?

    init() {}

    /// The open rail and canvas stories by campaign key, so a failed campaign's story does not
    /// stay on screen after the campaign itself is gone.
    private static var closers: [String: () -> Void] = [:]

    /// Registers this layer's story as `campaignKey`'s; `close` also clears the opener's state.
    func closeOnFailure(of campaignKey: String?, _ close: @escaping () -> Void) {
        guard let campaignKey, let presented else { return }
        Self.closers[campaignKey] = { [weak presented, weak self] in
            // A later story in this layer is not this campaign's to close.
            guard let presented, self?.presented === presented else { return }
            close()
        }
    }

    static func closeForFailure(campaignKey: String?) {
        guard let campaignKey else { return }
        closers.removeValue(forKey: campaignKey)?()
    }

    /// Presents `content`, replacing whatever this layer already shows. `onEscape` is the hardware
    /// keyboard's ESC (e.g. simulator). Returns whether presentation actually began.
    @discardableResult
    func present<Content: View>(
        fadeIn: Bool,
        onEscape: (() -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) -> Bool {
        // Tear the old one down so it doesn't collide with the incoming present.
        dismiss()

        refusal = nil
        let container = storyLayerContainerOverride
        let presenter = container == nil ? ViewControllerUtil.topViewController() : nil
        guard container != nil || presenter != nil else {
            refusal = "no screen to present from"
            return false
        }
        // UIKit defers a present from a controller still being presented or dismissed and runs it once
        // the transition ends, after this has returned: the layer would then cover the app with
        // nothing tracking it, and nothing would ever take it down.
        if let presenter, presenter.isBeingPresented || presenter.isBeingDismissed {
            refusal = "presenter_transitioning"
            return false
        }

        let cover = StoryLayerCover()
        let host = StoryLayerHostingController(
            rootView: StoryLayerRoot(fadeIn: fadeIn, cover: cover, content: content()),
            onEscape: onEscape,
            cover: cover
        )
        host.onGone = { [weak self, weak host] in
            guard let self, let host, self.presented === host else { return }
            self.presented = nil
            self.onEndedOutside?()
        }
        // Clear, so the floater's hero shows the app around it as it grows.
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .overFullScreen
        presented = host
        if let container {
            host.view.frame = container.view.bounds
            host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addChild(host)
            container.view.addSubview(host.view)
            host.didMove(toParent: container)
        } else {
            CrashShield.leaf(.callback) { presenter?.present(host, animated: false) }
            // UIKit refused it (the presenter already presents, or is on its way out): it only
            // logs, and the layer never shows, so it is not a story on screen.
            guard host.presentingViewController != nil else {
                presented = nil
                refusal = "no screen to present from"
                return false
            }
        }
        StoryLayerPresence.shared.opened(host)
        return true
    }

    func dismiss() {
        guard let presented else { return }
        self.presented = nil
        StoryLayerPresence.shared.closed(presented)
        if presented.parent != nil {
            presented.willMove(toParent: nil)
            presented.view.removeFromSuperview()
            presented.removeFromParent()
        } else {
            presented.presentingViewController?.dismiss(animated: false)
        }
    }
}

/// Fades a rail's story in; the floater passes `fadeIn: false`, because its hero is the transition.
private struct StoryLayerRoot<Content: View>: View {
    let fadeIn: Bool
    @ObservedObject var cover: StoryLayerCover
    let content: Content
    @State private var alpha: Double

    init(fadeIn: Bool, cover: StoryLayerCover, content: Content) {
        self.fadeIn = fadeIn
        self.cover = cover
        self.content = content
        _alpha = State(initialValue: fadeIn ? 0 : 1)
    }

    var body: some View {
        content
            // A video drawn inside the story is not paused by the story's own cover.
            .mediaCoverExempt(.story)
            .environment(\.storyPlaybackAllowed, cover.playbackAllowed)
            .opacity(alpha)
            .onAppear {
                guard fadeIn else { return }
                withAnimation(.easeInOut(duration: storyFadeInDuration)) { alpha = 1 }
            }
    }
}

/// Marks the screen Digia presents for its own story layer (an expanded story
/// floater), so it is not mistaken for a modal of the app's own.
protocol DigiaStoryLayerPresentation: UIViewController {}

private final class StoryLayerHostingController<Content: View>: UIHostingController<Content>,
    DigiaStoryLayerPresentation {
    private let onEscape: (() -> Void)?
    private let cover: StoryLayerCover?
    /// Watches for a presented screen going away: UIKit tells the presenter nothing when a sheet
    /// or alert it presents is dismissed.
    private var coverPoll: Timer?
    /// Told when this layer is gone for good; `StoryLayer` ignores it for a layer it dismissed itself.
    var onGone: (() -> Void)?

    init(rootView: Content, onEscape: (() -> Void)?, cover: StoryLayerCover) {
        self.onEscape = onEscape
        self.cover = cover
        super.init(rootView: rootView)
    }

    @MainActor required dynamic init?(coder aDecoder: NSCoder) {
        onEscape = nil
        cover = nil
        super.init(coder: aDecoder)
    }

    deinit {
        // Freed without a disappear that said it closed: the presence holds it weakly, and
        // re-reads once it is gone, so the story no longer counts as on screen.
        Task { @MainActor in StoryLayerPresence.shared.refresh() }
    }

    // A screen the host (or a game) presents over the story: a modal, a SwiftUI sheet, an alert.
    // Presented from this controller (it is the top one), so the story pauses at once.
    override func present(
        _ viewControllerToPresent: UIViewController, animated flag: Bool, completion: (() -> Void)? = nil
    ) {
        super.present(viewControllerToPresent, animated: flag, completion: completion)
        syncHostCover()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        syncHostCover(disappearing: true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Gone for good (dismissed, by `StoryLayer` or by anyone else): no longer a story on screen.
        if isBeingDismissed || isMovingFromParent || (presentingViewController == nil && parent == nil) {
            StoryLayerPresence.shared.closed(self)
            onGone?()
        }
    }

    private func syncHostCover(disappearing: Bool = false) {
        let covered = disappearing || isCoveredByPresentation
        cover?.setHostCovered(covered)
        if covered { startCoverPoll() }
    }

    /// Polls until the screen over this one is gone. The timer holds this controller weakly, so a
    /// layer dismissed while it polls is freed, and the timer ends with it.
    private func startCoverPoll() {
        guard coverPoll == nil else { return }
        coverPoll = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated { self.pollHostCover() }  // trap-safe: a timer scheduled from the main actor
        }
    }

    private func pollHostCover() {
        guard !isCoveredByPresentation else { return }
        coverPoll?.invalidate()
        coverPoll = nil
        // The layer itself went away (its story closed): nothing plays on in it.
        guard viewIfLoaded?.window != nil else { return }
        cover?.setHostCovered(false)
    }

    /// A screen sits over this one, including one the user is swiping down: an interactive
    /// dismissal (`isBeingDismissed`) can still be cancelled and leave the screen up, so the story
    /// plays on only once it is really gone (R-30).
    private var isCoveredByPresentation: Bool {
        presentedViewController != nil
    }

    // The interactive "back" (left-edge swipe) and swipe-down dismissals are
    // handled inside the SwiftUI DragGesture in the story content, not
    // by a UIKit gesture recognizer here — a separate UIScreenEdgePanGesture on
    // this view would be starved by SwiftUI's own pan recognizer. This
    // controller only adds hardware-keyboard ESC dismissal (e.g. simulator).
    override var canBecomeFirstResponder: Bool {
        true
    }

    override var keyCommands: [UIKeyCommand]? {
        guard onEscape != nil else { return nil }
        return [
            UIKeyCommand(
                input: UIKeyCommand.inputEscape,
                modifierFlags: [],
                action: #selector(escapePressed)
            )
        ]
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !isCoveredByPresentation { cover?.setHostCovered(false) }
        becomeFirstResponder()
    }

    @objc private func escapePressed() {
        onEscape?()
    }
}

/// The story layers on screen: every story viewer, also one a canvas opened (which keeps no state on
/// the overlay controller), covers the host's inline media (`MediaCoverKind.story`,
/// `SDKInstance.syncFloatersObscured`).
@MainActor
final class StoryLayerPresence: ObservableObject {
    static let shared = StoryLayerPresence()

    @Published private(set) var anyOpen = false
    /// Held weakly: a layer freed without a disappear UIKit reported (its presenter torn down with
    /// it) drops out on its own, and its `deinit` refreshes `anyOpen`, so it can never stay `true`.
    private let open = NSHashTable<UIViewController>.weakObjects()

    func opened(_ layer: UIViewController) {
        open.add(layer)
        refresh()
    }

    func closed(_ layer: UIViewController) {
        open.remove(layer)
        refresh()
    }

    /// Test reset: no layer is on screen.
    func reset() {
        open.removeAllObjects()
        refresh()
    }

    /// Re-reads the layers still alive: called once a layer is freed.
    func refresh() {
        let any = !open.allObjects.isEmpty
        if anyOpen != any { anyOpen = any }
    }
}

/// Whether a covering occupant blocks playback, counted only from when the story opened: one that
/// was already up when the story opened (a rail inside a nudge opens its story over that nudge)
/// does not pause it, until it has gone once. Pure, so the rule is tested without a screen.
struct StoryCoverBaseline: Equatable {
    private var ignoringOpenOccupant: Bool

    init(occupiedAtOpen: Bool) { ignoringOpenOccupant = occupiedAtOpen }

    /// Whether `occupied` now covers the story.
    mutating func covers(occupied: Bool) -> Bool {
        if !occupied { ignoringOpenOccupant = false }
        return occupied && !ignoringOpenOccupant
    }
}

/// What covers one story layer (#438, AV-14): a game opening or open, a nudge, survey or guide
/// arriving while the story is open, or a screen presented over the layer's controller. While any
/// does, the viewer in the layer holds (`storyPlaybackAllowed`) and resumes where it stopped.
@MainActor
final class StoryLayerCover: ObservableObject {
    @Published private(set) var playbackAllowed = true

    private var hostCovered = false
    private var gameBaseline: StoryCoverBaseline
    private var blockingBaseline: StoryCoverBaseline
    private var gameCovers = false
    private var blockingCovers = false
    private var watch: AnyCancellable?

    /// `occupants` reads (game open, nudge/survey/guide up); `changes` fires before either changes.
    init(
        occupants: @escaping @MainActor () -> (game: Bool, blocking: Bool) = StoryLayerCover.sdkOccupants,
        changes: AnyPublisher<Void, Never> = StoryLayerCover.sdkChanges()
    ) {
        let now = occupants()
        gameBaseline = StoryCoverBaseline(occupiedAtOpen: now.game)
        blockingBaseline = StoryCoverBaseline(occupiedAtOpen: now.blocking)
        // `objectWillChange` fires before the value lands: read on the next main-queue turn.
        watch = changes.receive(on: RunLoop.main).sink { [weak self] in
            self?.syncOccupants(occupants())
        }
    }

    func setHostCovered(_ covered: Bool) {
        hostCovered = covered
        update()
    }

    func syncOccupants(_ now: (game: Bool, blocking: Bool)) {
        gameCovers = gameBaseline.covers(occupied: now.game)
        blockingCovers = blockingBaseline.covers(occupied: now.blocking)
        update()
    }

    private func update() {
        let allowed = !hostCovered && !gameCovers && !blockingCovers
        if playbackAllowed != allowed { playbackAllowed = allowed }
    }

    static func sdkOccupants() -> (game: Bool, blocking: Bool) {
        let sdk = SDKInstance.shared
        return (
            sdk.controller.gameOpen,
            sdk.controller.activeNudge != nil || sdk.surveyOrchestrator.state != nil
                || sdk.guideOrchestrator.state != nil
        )
    }

    static func sdkChanges() -> AnyPublisher<Void, Never> {
        let sdk = SDKInstance.shared
        return sdk.controller.objectWillChange
            .merge(with: sdk.surveyOrchestrator.objectWillChange, sdk.guideOrchestrator.objectWillChange)
            .eraseToAnyPublisher()
    }
}

/// What a story viewer reads from the environment that a new hosting controller does not inherit.
///
/// The layer is a controller of its own, so the presenting view's environment does not reach it.
/// A surface captures these where it is drawn (`@Environment(\.self)`) and applies them to the
/// content it presents.
struct StoryLayerEnvironment {
    let variables: VariableContext?
    let campaignKey: String?
    var videoPosters: VideoPosters
    let interactions: CanvasInteractionReporter
    let lottieRuntime: CanvasLottieRuntime
    let mediaServices: MediaServices
    let slowNetwork: (any SlowNetworkSource)?

    init(_ values: EnvironmentValues) {
        variables = values.digiaVariables
        campaignKey = values.digiaCampaignKey
        videoPosters = values.digiaVideoPosters
        interactions = values.canvasInteractions
        lottieRuntime = values.canvasLottieRuntime
        mediaServices = values.mediaServices
        slowNetwork = values.storySlowNetwork
    }

    func apply<V: View>(to view: V) -> some View {
        view
            .environment(\.digiaVariables, variables)
            .environment(\.digiaCampaignKey, campaignKey)
            .environment(\.digiaVideoPosters, videoPosters)
            .environment(\.canvasInteractions, interactions)
            .environment(\.canvasLottieRuntime, lottieRuntime)
            .environment(\.mediaServices, mediaServices)
            .environment(\.storySlowNetwork, slowNetwork)
    }
}
