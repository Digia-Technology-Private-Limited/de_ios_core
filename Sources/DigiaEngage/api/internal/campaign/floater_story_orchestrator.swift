import SwiftUI
internal import SDWebImageSwiftUI

// The story floater's showing, from routing to teardown.
//
// Deliberately much smaller than `FloaterOrchestrator`, and the reason is worth stating:
// a PiP's whole design rests on owning an `AVPlayer` that outlives its view, because the
// window grows into full screen without re-parenting the media. A story floater uses the
// same visual idea for a different payload: its story viewer is mounted inside an
// aperture that grows out of the floating canvas window, then shrinks back on close.
//
// Like the PiP's, it never takes the display lock: the window can sit on a screen for
// minutes, and blocking every other campaign for that long is not acceptable.

/// The story floater currently on screen.
struct ActiveFloaterStoryState: Equatable {
    let campaign: CampaignModel
    let payload: CEPTriggerPayload
    let token: Int64
    let startedAtMs: Int64
    /// The screen the window opened on. Leaving it ends the campaign, so the name is
    /// captured at start rather than read live. `nil` means it opened before any screen
    /// was ever set, and is therefore not screen-scoped.
    let screenName: String?

    /// Captured from `campaign` at `start()`, which returns `false` unless the
    /// config is present — see `ActiveFloaterState.config`.
    let config: FloaterStoryConfig

    /// Dashboard defaults layered with the CEP trigger's values, resolved once at start.
    /// Every `{{ token }}` in the window and in the stories reads through this.
    var variableContext: VariableContext {
        buildVariableContext(schemas: config.variableSchemas, cepVars: payload.variables)
    }
}

@MainActor
final class FloaterStoryOrchestrator: ObservableObject {
    @Published private(set) var state: ActiveFloaterStoryState?
    @Published private(set) var dragFraction: FloaterFraction?
    /// `true` while the story is open. The window stays mounted underneath, and the
    /// viewer is drawn inside a hero aperture over it, but the auto-dismiss clock stops.
    @Published private(set) var storyOpen = false
    /// `true` while the full-screen story viewer is mounted, including the collapse
    /// animation after `storyOpen` has flipped back to false.
    @Published private(set) var storyOverlayActive = false
    /// `true` once dismissal has begun but the exit animation is still running. The view
    /// keeps rendering through this so the window can animate out; every other caller
    /// should treat the campaign as gone (see `isShowing`).
    @Published private(set) var closing = false
    /// `true` from `start` until a gamification entry's own pictures are in the image cache (or
    /// `artWait` ran out), so the window draws with its art instead of empty and then pops in.
    /// Always `false` for an authored story floater, whose window is unchanged.
    @Published private(set) var awaitingArt = false
    /// The longest the window waits for its art. A slow or failed picture shows late or
    /// without, never holds the entry back for good.
    static let artWait: TimeInterval = 3
    private var artTimeoutTask: Task<Void, Never>?
    /// The window's current on-screen frame in `.global` space, kept in sync by the
    /// view — `nil` whenever nothing is showing. Same purpose as the PiP's `activeRect`:
    /// an RN/UIKit host's `hitTest` has to tell a touch on this small, draggable window
    /// apart from empty SwiftUI space elsewhere.
    @Published var activeRect: CGRect?

    /// A nudge, survey or guide covers the floater; an open story holds under it (AV-14).
    @Published private(set) var obscured = false
    private var tokenCounter: Int64 = 0
    private var moveCount = 0
    private var openCount = 0
    private var storyMs: Int64 = 0
    private var storyStartedAtMs: Int64?
    private var everOpened = false
    private var completed = false
    private var visible = false
    private(set) var storyInitialIndex = 0

    private var autoDismissTask: Task<Void, Never>?
    private var exitTask: Task<Void, Never>?
    /// Test seam: how the auto-dismiss waits out its delay, in nanoseconds.
    /// `nil` (always, in a shipped app) sleeps on the real clock. Tests set a
    /// fake clock so they can move time and fire the timer instantly, like
    /// `DigiaOverlayController.autoDismissSleepForTesting`.
    static var autoDismissSleepForTesting: ((UInt64) async throws -> Void)?
    private(set) var lastStartFailureReason: String?
    /// `true` when the last start failed only because a floater already shows.
    private(set) var lastStartFailedBusy = false

    var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }  // trap-safe: wall clock, far inside the integer range

    private let onDismissed: (ActiveFloaterStoryState, FloaterDismissReason, FloaterMetrics, Bool) -> Void
    private let onCompleted: (ActiveFloaterStoryState) -> Void
    private let onStepViewed: (ActiveFloaterStoryState) -> Void
    private let onStepDismissed: (ActiveFloaterStoryState) -> Void
    private let onVisible: (ActiveFloaterStoryState) -> Void

    init(
        onDismissed: @escaping (ActiveFloaterStoryState, FloaterDismissReason, FloaterMetrics, Bool) -> Void,
        onCompleted: @escaping (ActiveFloaterStoryState) -> Void,
        onStepViewed: @escaping (ActiveFloaterStoryState) -> Void,
        onStepDismissed: @escaping (ActiveFloaterStoryState) -> Void,
        onVisible: @escaping (ActiveFloaterStoryState) -> Void
    ) {
        self.onDismissed = onDismissed
        self.onCompleted = onCompleted
        self.onStepViewed = onStepViewed
        self.onStepDismissed = onStepDismissed
        self.onVisible = onVisible
    }

    /// Whether a story floater is live. `false` the moment dismissal starts, even though
    /// `state` lingers for the exit animation.
    var isShowing: Bool { state != nil && !closing }

    /// Starts a story floater. Returns `false` when preconditions fail or one is already
    /// showing — one at a time, like the PiP and survey.
    @discardableResult
    func start(_ campaign: CampaignModel, payload: CEPTriggerPayload, screenName: String?) -> Bool {
        lastStartFailureReason = nil
        lastStartFailedBusy = false
        guard campaign.campaignType == "floater", let storyConfig = campaign.floaterStoryConfig else {
            lastStartFailureReason = "campaign is not a parsed story floater"
            return false
        }
        // One still animating out has already ended. Cut its exit short rather than
        // refusing the new campaign — a trigger landing inside that window would
        // otherwise be dropped for a reason no one could see.
        if closing { finishDismiss() }
        guard state == nil else {
            lastStartFailureReason = "another story floater is already on screen"
            lastStartFailedBusy = true
            return false
        }

        reportMissingVariables(storyConfig.variableSchemas, payload: payload)
        tokenCounter += 1
        let active = ActiveFloaterStoryState(
            campaign: campaign,
            payload: payload,
            token: tokenCounter,
            startedAtMs: now(),
            screenName: screenName,
            config: storyConfig
        )
        state = active
        dragFraction = nil
        awaitForArt(active)
        // A start-expanded showing opens the story out of the window on its first frame. The
        // user did not tap, so `openCount` stays 0; the open is credited in `markVisible`, once
        // the window is actually on screen — as a PiP's `startExpanded` is.
        let startsExpanded = active.config.behavior.startExpanded
        storyOpen = startsExpanded
        storyOverlayActive = startsExpanded
        closing = false
        obscured = false
        visible = false
        moveCount = 0
        openCount = 0
        storyMs = 0
        storyStartedAtMs = nil
        everOpened = false
        completed = false
        storyInitialIndex = 0
        return true
    }

    /// The window painted. Idempotent — only the first call counts. `token` identifies
    /// the showing that reported it, so a callback arriving after its campaign ended
    /// cannot mark the next one visible.
    func markVisible(token: Int64) {
        guard let active = state, active.token == token, !visible else { return }
        visible = true
        if storyOpen {
            // Opened at start: the story is what the user saw, so the showing completes and
            // its engaged time runs from here.
            everOpened = true
            storyStartedAtMs = now()
        }
        restartAutoDismiss()
        onVisible(active)
    }

    /// The user dragged the window somewhere new.
    func moveTo(_ fraction: FloaterFraction) {
        guard state != nil else { return }
        dragFraction = fraction.clamped()
        moveCount += 1
    }

    /// The user tapped the window and the story is opening.
    /// Whether a nudge, survey or guide is on screen. A collapsed window can sit
    /// under one (surface rule) but must not open over it. Set by `SDKInstance`.
    var isCoveredByBlockingCampaign: () -> Bool = { false }

    func openStory(initialIndex: Int = 0) {
        guard let active = state, !closing, !storyOpen, !isCoveredByBlockingCampaign(),
              // A story-less window (a gamification entry) has nothing to open.
              active.config.story != nil,
              ShieldPoint.pass(.floaterStory, .callback, active.payload)
        else { return }
        if case .story(_, let pages, _, _, _, _, _, _, _) = active.config.story {
            storyInitialIndex = min(max(0, initialIndex), pages.count - 1)
        }
        storyOpen = true
        storyOverlayActive = true
        openCount += 1
        everOpened = true
        storyStartedAtMs = now()
        // A user watching a story is engaged; taking the campaign away underneath them
        // would be hostile. The clock restarts when they come back.
        autoDismissTask?.cancel()
        autoDismissTask = nil
        onStepViewed(active)
    }

    /// The story finished or was closed. `.dismiss` ends the whole showing here; the
    /// default returns to the window so the story can be watched again.
    func closeStory() {
        guard let active = state, storyOpen else { return }
        storyOpen = false
        accumulateStoryMs()
        if active.config.behavior.onStoryEnd == .dismiss {
            dismiss(.ctaTaken)
            return
        }
        onStepDismissed(active)
        restartAutoDismiss()
    }

    /// Keeps host hit-testing modal while the inline hero viewer is still on screen.
    func setStoryOverlayActive(_ active: Bool) {
        guard state != nil else {
            storyOverlayActive = false
            return
        }
        storyOverlayActive = active
    }

    /// Marks the window covered by a modal. The campaign lives; its timeout does not run
    /// down underneath something the user is looking at instead.
    func setObscured(_ value: Bool) {
        guard state != nil, !closing, obscured != value else { return }
        obscured = value
        if value {
            autoDismissTask?.cancel()
            autoDismissTask = nil
        } else {
            restartAutoDismiss()
        }
    }

    /// The app went to the background, or came back. The window is scoped to a screen the
    /// user is no longer looking at, so its timeout must not run down while they are
    /// elsewhere.
    func setAppForegrounded(_ foregrounded: Bool) {
        guard state != nil else { return }
        if foregrounded {
            restartAutoDismiss()
        } else {
            autoDismissTask?.cancel()
            autoDismissTask = nil
        }
    }

    /// The host reported a new current screen. Ends the showing if the campaign targets
    /// specific screens and the new screen is not in that list. Global floaters survive navigation.
    func onScreenChanged(_ screenName: String) {
        guard let active = state else { return }
        let targets = active.campaign.targetScreenNames
        if !targets.isEmpty && !targets.contains(screenName) {
            dismiss(.screenExit)
        }
    }

    /// Ends the showing, running the exit animation first when there is one. Idempotent.
    func dismiss(_ reason: FloaterDismissReason) {
        guard let active = state, !closing else { return }

        autoDismissTask?.cancel()
        autoDismissTask = nil
        // Closes out any open story span first, so `engagedMs` is whole when the snapshot
        // below reads it.
        accumulateStoryMs()

        // Watching the story is what this format asks for, so that — and only that —
        // completes a showing. Evaluated HERE and nowhere else, so a showing completes
        // exactly once, at its end, rather than retiring the campaign while its window is
        // still on screen.
        if everOpened { complete() }

        // A showing that never painted reports no Digia analytics — no Viewed or
        // Dismissed. The CEP slot is released separately so an accepted campaign
        // cannot strand the queue.
        onDismissed(active, reason, metricsSnapshot(), visible)

        let exit = active.config.window.exitAnimation
        guard exit.type != .none, !obscured, !Self.disableExitAnimationForTesting else {
            finishDismiss()
            return
        }
        closing = true
        exitTask = Task { [weak self] in
            // Audit P1-05/C-3: saturating — negatives clamp to 0, overflow to .max.
            try? await Task.sleep(nanoseconds: DigiaSafe.nanoseconds(ms: exit.durationMs))
            guard !Task.isCancelled else { return }
            self?.finishDismiss()
        }
    }

    /// Test-only: skip exit/expand/collapse animation sleeps so tests don't wait on wall-clock transitions.
    static var disableExitAnimationForTesting = false

    /// Marks the showing as having achieved its goal. At most once per showing.
    func complete() {
        guard let active = state, !closing, !completed else { return }
        completed = true
        onCompleted(active)
    }

    /// The corner the window is resting in, for the `last_position` property. Derived
    /// from the drag fraction rather than tracked separately, so the reported corner can
    /// never disagree with where the window actually is.
    func restingCorner() -> FloaterCorner {
        guard let config = state?.config else { return .bottomRight }
        guard let drag = dragFraction else { return config.window.position }
        switch (drag.y >= 0.5, drag.x >= 0.5) {
        case (true, true): return .bottomRight
        case (true, false): return .bottomLeft
        case (false, true): return .topRight
        case (false, false): return .topLeft
        }
    }

    /// Immediate, synchronous teardown for host shutdown / test reset.
    func dispose() {
        autoDismissTask?.cancel()
        exitTask?.cancel()
        autoDismissTask = nil
        exitTask = nil
        finishDismiss()
    }

    /// Holds the window back until its pictures are cached. A gamification entry only: it has
    /// no story and is drawn from its canvas pictures alone.
    private func awaitForArt(_ active: ActiveFloaterStoryState) {
        artTimeoutTask?.cancel()
        artTimeoutTask = nil
        awaitingArt = false
        guard active.config.story == nil else { return }
        // The window's own appearance, as the drawn view reads it: `UITraitCollection.current` is
        // unspecified outside a layout pass and would prefetch the light picture in dark mode.
        let system: ColorScheme =
            activeFloaterWindow?.traitCollection.userInterfaceStyle == .dark ? .dark : .light
        let urls = Self.windowImageURLs(
            active.config.canvas, context: active.variableContext,
            isDark: CampaignCanvasTheme.shared.isDark(system))
        guard !urls.isEmpty else { return }
        awaitingArt = true
        DigiaImagePipeline.configureIfNeeded()
        let token = active.token
        // Read on the main actor: the statics are main-actor isolated, the task closure is not.
        let loadOptions = MediaImage.loadOptions
        nonisolated(unsafe) let loadContext = MediaImage.loadContext
        // Each answer, a picture or a failure, counts: the window waits for all of them, not
        // for all of them to succeed.
        Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for url in urls {
                    group.addTask {
                        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                            DigiaImagePipeline.imageManager.loadImage(
                                with: url, options: loadOptions,
                                context: loadContext, progress: nil
                            ) { _, _, _, _, _, _ in done.resume() }
                        }
                    }
                }
            }
            self?.artReady(token: token)
        }
        artTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.artWait * 1_000_000_000))  // trap-safe: a constant
            guard !Task.isCancelled else { return }
            self?.artReady(token: token)
        }
    }

    /// The art is cached, or the wait ran out. `token` keeps a late answer from revealing the
    /// next showing before its own art is ready.
    private func artReady(token: Int64) {
        guard state?.token == token, awaitingArt else { return }
        artTimeoutTask?.cancel()
        artTimeoutTask = nil
        awaitingArt = false
    }

    /// The pictures the window draws first: its canvas images and its carousel slides', for the
    /// current light/dark choice. A URL still holding a `{{variable}}` after interpolation is
    /// skipped; the picture draws when it does.
    static func windowImageURLs(
        _ canvas: CampaignCanvas, context: VariableContext, isDark: Bool
    ) -> [URL] {
        var out: [URL] = []
        func visit(_ canvas: CampaignCanvas) {
            for child in canvas.children {
                guard case .widget(_, _, let widget) = child else { continue }
                switch widget {
                case .image(_, let source, _, _, _, _, _):
                    let raw = CampaignCanvasTheme.shared.mediaURL(source, isDark: isDark)
                    let resolved = interpolate(raw, context: context)
                    if !resolved.contains("{{"), let url = URL(string: resolved), !out.contains(url) {
                        out.append(url)
                    }
                case .carousel(_, let slides, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
                    slides.forEach(visit)
                default:
                    break
                }
            }
        }
        visit(canvas)
        return out
    }

    private func finishDismiss() {
        artTimeoutTask?.cancel()
        artTimeoutTask = nil
        awaitingArt = false
        exitTask?.cancel()
        exitTask = nil
        autoDismissTask?.cancel()
        autoDismissTask = nil
        state = nil
        dragFraction = nil
        activeRect = nil
        storyOpen = false
        storyOverlayActive = false
        closing = false
        obscured = false
        visible = false
        storyMs = 0
        storyStartedAtMs = nil
        everOpened = false
        completed = false
    }

    private func restartAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        guard visible, !storyOpen, !obscured,
              let afterMs = state?.config.behavior.autoDismissAfterMs
        else { return }
        autoDismissTask = Task { [weak self] in
            // Audit P0-08/C-3: saturating — never UInt64(x) * 1e6 by hand.
            do {
                if let sleep = Self.autoDismissSleepForTesting {
                    try await sleep(DigiaSafe.nanoseconds(ms: afterMs))
                } else {
                    try await Task.sleep(nanoseconds: DigiaSafe.nanoseconds(ms: afterMs))
                }
            } catch { return }
            guard !Task.isCancelled, ShieldPoint.pass(.floaterStory, .timer, self?.state?.payload) else { return }
            self?.dismiss(.autoTimeout)
        }
    }

    private func metricsSnapshot() -> FloaterMetrics {
        FloaterMetrics(
            moves: moveCount,
            // "Expanded" in the floater schema means "the campaign's own content was
            // opened" — for a PiP that is full screen, and here it is the story. One
            // schema, so the dashboard's floater analytics read both subtypes.
            expands: openCount,
            engagedMs: currentStoryMs(),
            lastPosition: restingCorner().wire
        )
    }

    private func currentStoryMs() -> Int64 {
        guard let startedAt = storyStartedAtMs else { return storyMs }
        return storyMs + (now() - startedAt)
    }

    private func accumulateStoryMs() {
        guard let startedAt = storyStartedAtMs else { return }
        storyMs += now() - startedAt
        storyStartedAtMs = nil
    }
}
