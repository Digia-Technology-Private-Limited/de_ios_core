import SwiftUI
import Combine
internal import DigiaVideoEngine

struct InlineStoryOverlayState: Equatable {
    let config: InlineStoryConfig
    let initialIndex: Int
    let payload: CEPTriggerPayload
    /// The rail card's player on its way to the viewer, when a playing card was tapped.
    var handover: StoryHandover? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.config == rhs.config && lhs.initialIndex == rhs.initialIndex && lhs.payload == rhs.payload
            && lhs.handover === rhs.handover
    }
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
    /// The classic inline story's own layer (the one `StoryLayer` every story opens in).
    private let storyLayer = StoryLayer()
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
        // `@Published` notifies *before* the value lands. When the same turn
        // already changed other observed state (a live test superseding a
        // guide, PiP or survey), SwiftUI can flush that pending transaction on
        // this notification and render the overlay with the old nil nudge,
        // then never render again: the sheet silently never appears. A second
        // notice on the next turn makes it re-read. Not sent synchronously:
        // that would flush this change's own transaction mid-call, before the
        // caller has finished setting the presentation up.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activeNudge?.id == presentation.id else { return }
            self.objectWillChange.send()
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
        // Audit P0-08/C-3: saturating — never UInt64(x) * 1e6 by hand.
        let nanoseconds = DigiaSafe.nanoseconds(ms: afterMs)
        nudgeAutoDismissTask = Task { [weak self] in
            do {
                if let sleep = Self.autoDismissSleepForTesting {
                    try await sleep(nanoseconds)
                } else {
                    try await Task.sleep(nanoseconds: nanoseconds)
                }
            } catch { return }
            guard !Task.isCancelled, self?.activeNudge?.id == nudge.id,
                ShieldPoint.pass(.nudge, .timer, nudge.payload)
            else { return }
            SDKInstance.shared.nudgeOrchestrator.markNudgeDismissed(reason: .autoTimeout)
        }
    }

    /// Opens the story viewer, answering whether it was shown.
    ///
    /// The "story open" state is recorded only once the story layer began presenting: a story that
    /// could not be shown (no screen to present from) would otherwise leave the SDK believing a story
    /// is open with nothing on screen. That failure is recorded as `story_present_failed`.
    @discardableResult
    func showStoryOverlay(
        config: InlineStoryConfig, initialIndex: Int, payload: CEPTriggerPayload, handover: StoryHandover? = nil
    ) -> Bool {
        // A story already showing gives up any handover it never used.
        activeStoryOverlay?.handover?.release()
        let state = InlineStoryOverlayState(
            config: config,
            initialIndex: initialIndex,
            payload: payload,
            handover: handover
        )
        activeStoryOverlay = state
        storyLayer.onEndedOutside = { [weak self] in self?.storyOverlayEnded() }
        let presented = storyLayer.present(fadeIn: true, onEscape: { [weak self] in self?.dismissStoryOverlay() }) {
            InlineStoryOverlayContent(state: state)
                .environment(\.digiaCampaignKey, state.payload.campaignKey)
                .environment(\.digiaVideoPosters, state.config.videoPosters)
        }
        guard presented else {
            let cause = storyLayer.refusal ?? "no screen to present from"
            storyLog.w(
                "Story not shown — \(cause)",
                campaign: payload.campaignKey,
                stage: .render,
                reason: TimelineReason.storyPresentFailed,
                extras: ["cause": cause]
            )
            state.handover?.release()
            activeStoryOverlay = nil
            return false
        }
        return true
    }

    func dismissStoryOverlay() {
        // Never left held if the viewer did not get to use it (no top controller to present on).
        activeStoryOverlay?.handover?.release()
        activeStoryOverlay = nil
        storyLayer.dismiss()
    }

    /// The story viewer was taken down outside the SDK; only the state is left to clear.
    func storyOverlayEnded() {
        activeStoryOverlay?.handover?.release()
        activeStoryOverlay = nil
    }
}

private let storyLog = DigiaLogger()
