import SwiftUI
import Combine

struct InlineStoryOverlayState: Equatable {
    let config: InlineStoryConfig
    let initialIndex: Int
    let payload: CEPTriggerPayload
}

@MainActor
final class DigiaOverlayController: ObservableObject {
    @Published private(set) var activeNudge: DigiaNudgePresentation? {
        didSet {
            nudgeAutoDismissTask?.cancel()
            nudgeAutoDismissTask = nil
            nudgeImpressed = false
            nudgeCtaDismissStarted = false
        }
    }
    private var nudgeAutoDismissTask: Task<Void, Never>?
    /// Whether this presentation already reported its impression. SwiftUI can run
    /// `onAppear` more than once for one presentation; Viewed is sent once.
    var nudgeImpressed = false
    /// Whether a CTA tap has started closing the nudge on screen. See `takeNudgeCtaTap`.
    private var nudgeCtaDismissStarted = false

    /// Takes a tap on one of the nudge's CTAs: `false` once an earlier tap has
    /// started closing the nudge.
    ///
    /// A CTA's actions start only after its tap handler returns, so their dismiss
    /// lands later, and until then the nudge is on screen and takes taps. A quick
    /// second tap must report no click and run no action, as on Android and
    /// Flutter, where the actions run inside the tap handler and a second tap
    /// finds the nudge already closing. A CTA that leaves the nudge up (a link, a
    /// copy) takes a tap every time.
    func takeNudgeCtaTap(_ actions: [EngageAction]) -> Bool {
        if nudgeCtaDismissStarted { return false }
        if activeNudge != nil, actions.contains(.dismiss) {
            nudgeCtaDismissStarted = true
        }
        return true
    }

    /// Test seam: how the auto-dismiss waits out its delay, in nanoseconds.
    /// `nil` (always, in a shipped app) sleeps on the real clock. Tests set a
    /// fake clock so they can move time and fire the timer instantly, like
    /// Flutter's `SDKInstance.waitClockForTesting`.
    static var autoDismissSleepForTesting: ((UInt64) async throws -> Void)?
    @Published private(set) var activeStoryOverlay: InlineStoryOverlayState?
    /// The open gamification game, if any. Separate from `activeNudge`: a game
    /// owns the surface through `GamePresenter`, not the nudge presentation.
    @Published private(set) var activeGame: GamePresentation?
    /// True while a game is loading out of sight, before it is `ready` and becomes `activeGame`.
    /// Mirrors `GamePresenter.loading` so views can observe it.
    @Published private(set) var gameLoading = false
    /// A game is opening or on screen, so a floating entry stays out of its way.
    var gameOpen: Bool { gameLoading || activeGame != nil }

    func setGameLoading(_ loading: Bool) {
        if gameLoading != loading { gameLoading = loading }
    }

    var onAction: ((_ actionType: String, _ url: String, _ payload: CEPTriggerPayload) -> Bool)?

    /// Sets the nudge state. Impression/dismissal analytics are emitted by
    /// ``SDKInstance`` (`reportNudgeImpression` / `markNudgeDismissed`), not here.
    func showNudge(_ presentation: DigiaNudgePresentation) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
            activeNudge = presentation
        }
    }

    func dismissNudge() {
        guard activeNudge != nil else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
            activeNudge = nil
        }
    }

    /// Clears the active nudge instantly with no animation and no event.
    /// Used when the JS bundle reloads so a stale overlay doesn't persist.
    func forceNudgeDismiss() {
        activeNudge = nil
    }

    /// Sets the game state. Impression/dismissal analytics are emitted by
    /// ``SDKInstance``, not here — same split as `showNudge`.
    func showGame(_ presentation: GamePresentation) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
            activeGame = presentation
        }
    }

    func dismissGame() {
        guard activeGame != nil else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
            activeGame = nil
        }
    }

    /// Starts on appearance and stays owned by this nudge when child views appear.
    /// Any authored auto-dismiss is honored on every surface. The dashboard
    /// authors it for full-screen nudges only; the SDK stays ready for more.
    func startNudgeAutoDismiss() {
        guard nudgeAutoDismissTask == nil, let nudge = activeNudge else { return }
        let afterMs = nudge.config.surface.autoDismissAfterMs
        guard afterMs > 0 else { return }
        let nanoseconds = UInt64(afterMs) * 1_000_000
        nudgeAutoDismissTask = Task { [weak self] in
            do {
                if let sleep = Self.autoDismissSleepForTesting {
                    try await sleep(nanoseconds)
                } else {
                    try await Task.sleep(nanoseconds: nanoseconds)
                }
            } catch { return }
            guard !Task.isCancelled, self?.activeNudge?.id == nudge.id else { return }
            SDKInstance.shared.nudgeOrchestrator.markNudgeDismissed(reason: .autoTimeout)
        }
    }

    /// Opens the story viewer, answering whether it was shown.
    ///
    /// The "story open" state is recorded only once UIKit accepted the present: a story that could not
    /// be shown (no screen to present from, one mid-transition, or a refused present) would otherwise
    /// leave the SDK believing a story is open with nothing on screen. That failure is recorded as
    /// `story_present_failed`.
    @discardableResult
    func showStoryOverlay(config: InlineStoryConfig, initialIndex: Int, payload: CEPTriggerPayload) -> Bool
    {
        let state = InlineStoryOverlayState(
            config: config,
            initialIndex: initialIndex,
            payload: payload
        )
        if let cause = DigiaStoryPresenter.shared.present(state: state) {
            storyLog.w(
                "Story not shown — \(cause)",
                campaign: payload.campaignKey,
                stage: .render,
                reason: TimelineReason.storyPresentFailed,
                extras: ["cause": cause]
            )
            // A story already open was dismissed to make room for this one, so none is open now.
            activeStoryOverlay = nil
            return false
        }
        activeStoryOverlay = state
        return true
    }

    func dismissStoryOverlay() {
        activeStoryOverlay = nil
        DigiaStoryPresenter.shared.dismiss()
    }

    /// The story viewer was taken down outside the SDK; only the state is left to clear.
    func storyOverlayEnded() {
        activeStoryOverlay = nil
    }
}

private let storyLog = DigiaLogger()
