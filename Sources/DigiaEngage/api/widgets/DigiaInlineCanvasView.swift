import SwiftUI
import UIKit

private struct TimerRenderIdentity: Equatable {
    let campaignID: String
    let stateID: String?
    let visible: Bool
}

/// Hosts an authored Canvas inside a `DigiaSlot`.
///
/// Thin by design: `InlineCampaignCanvasView` owns the sizing rule, and this
/// view owns what the slot owns — the campaign's variables, its analytics, and
/// what Hide means here.
@MainActor
struct DigiaInlineCanvasView: View {
    /// Test-only seam: when set, replaces `Task.sleep` in the timer tick loop.
    /// Defaults to nil (real wall-clock sleep).
    static var tickSleepForTesting: ((UInt64) async throws -> Void)? = nil

    let config: InlineCanvasConfig
    let payload: CEPTriggerPayload
    let stepGate: CarouselStepGate
    @State private var applicationActive = UIApplication.shared.applicationState == .active
    @State private var tick: UInt64 = 0
    @State private var visible = false

    var body: some View {
        let _ = tick
        let variables = buildVariableContext(
            schemas: config.variableSchemas,
            cepVars: payload.variables
        )
        let timerRuntime = config.statefulTimer
        let resolved = timerRuntime?.resolve(schemas: config.variableSchemas, cepVars: payload.variables)
        Group {
            if timerRuntime == nil {
                canvas(config.canvas, remainingSeconds: nil, variables: variables, timerContext: nil)
            } else if let resolved, let selectedCanvas = resolved.canvas {
                canvas(
                    selectedCanvas,
                    remainingSeconds: resolved.remainingSeconds,
                    variables: variables,
                    timerContext: resolved.analyticsContext,
                    timerState: resolved
                )
                .id(resolved.stateID)
            }
        }
        .task(id: TimerRenderIdentity(
            campaignID: payload.cepCampaignId,
            stateID: resolved?.stateID,
            visible: visible
        )) {
            if visible, !Task.isCancelled, let resolved, resolved.canvas != nil {
                SDKInstance.shared.inlineReporter.reportInlineTimerStateRender(
                    payload: payload,
                    config: config,
                    resolved: resolved
                )
            }
        }
        .background(SlotVisibilityReader(visible: $visible))
        .onAppear {
            applicationActive = UIApplication.shared.applicationState == .active
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            applicationActive = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            applicationActive = false
        }
        .task(id: "\(applicationActive)-\(payload.cepCampaignId)") {
            guard let runtime = config.statefulTimer, applicationActive else { return }
            while !Task.isCancelled {
                guard ShieldPoint.pass(.inline, .timer, payload) else { return }
                tick &+= 1
                let now = runtime.timeAnchor.nowMs()
                let wait = UInt64(max(1, min(1_000, 1_000 - (now % 1_000)))) // trap-safe: clamped to 1...1000; `%` divisor is the literal 1000.
                if let sleep = Self.tickSleepForTesting {
                    try? await sleep(wait * 1_000_000)
                } else {
                    try? await Task.sleep(nanoseconds: wait * 1_000_000)
                }
            }
        }
    }

    private func canvas(
        _ canvas: CampaignCanvas,
        remainingSeconds: Int64?,
        variables: VariableContext?,
        timerContext: TimerEventContext?,
        timerState: ResolvedTimerCanvas? = nil
    ) -> some View {
        InlineCampaignCanvasView(
            canvas: canvas,
            designWidth: CGFloat(config.designWidth),
            cornerRadius: CGFloat(timerState?.cornerRadius ?? config.cornerRadius),
            margin: timerState?.margin ?? config.margin,
            onAction: { request in
                guard ShieldPoint.pass(.inline, .callback, payload) else { return }
                if let timerState {
                    SDKInstance.shared.inlineReporter.reportInlineTimerStateRender(
                        payload: payload, config: config, resolved: timerState
                    )
                }
                perform(request, variables: variables, timerContext: timerContext)
            }
        )
        .environment(\.timerRemainingSeconds, remainingSeconds)
        .environment(\.digiaVariables, variables)
        .environment(\.digiaCampaignKey, payload.campaignKey)
        .environment(\.digiaVideoPosters, config.videoPosters)
        // Canvas widgets report what happened to them; this is where it becomes a campaign event.
        //
        // The widgets cannot do this themselves — a carousel has no idea which campaign it is part
        // of, and shouldn't. Mapping here means a canvas carousel emits the *same* events the media
        // carousel it replaces emits, so the two are comparable and a migration doesn't reset the
        // funnel. Indices arrive 0-based and go out 1-based, which is the wire's convention.
        .environment(\.canvasInteractions, CanvasInteractionReporter { interaction in
            switch interaction {
            case let .carouselSlideViewed(index, total, auto):
                stepGate.onStep(index: index, total: total, auto: auto)
            case let .carouselRailViewed(visible, total, auto):
                stepGate.onRailVisible(visible, total: total, auto: auto)
            case .storyOpened:
                SDKInstance.shared.storyReporter.reportStoryOpened(payload)
            case let .storyPageViewed(index, total):
                SDKInstance.shared.storyReporter.reportStoryStepViewed(
                    payload, itemIndex: index + 1, itemTotal: total
                )
            case let .storyPageDismissed(index, _, watchMs):
                SDKInstance.shared.storyReporter.reportStoryStepDismissed(
                    payload, itemIndex: index + 1, watchMs: watchMs.map(Int64.init))
            case let .storyCompleted(total, timing):
                SDKInstance.shared.storyReporter.reportStoryCompleted(
                    payload,
                    itemTotal: total,
                    timeToCompleteMs: timing.timeToCompleteMs.map(Int64.init),
                    engagedMs: timing.engagedMs.map(Int64.init)
                )
            }
        })
    }

    private func perform(
        _ request: CampaignCanvasActionRequest,
        variables: VariableContext?,
        timerContext: TimerEventContext?
    ) {
        guard SDKInstance.shared.inlineController.getCampaign(config.slotKey) == payload else { return }
        if timerContext == nil { SDKInstance.shared.inlineReporter.reportSlotFirstRender(payload) }
        guard SDKInstance.shared.inlineController.getCampaign(config.slotKey) == payload else { return }
        // A tap on a reels entry that opens reels is decided here, synchronously, and sends no generic or
        // primary click whether the open is refused or not: the reels click is the surface's (`reels_open`, once presented). Another campaign type
        // keeps its own clicks (P4r1-03).
        let reelsTap = SDKInstance.shared.reelsEntryTap(request.actions, payload: payload)
        if reelsTap == .notReels {
            SDKInstance.shared.nudgeOrchestrator.reportPrimaryCTAClick(payload: payload, elementId: request.elementId, isPrimary: request.isPrimary)
        }
        guard !request.actions.isEmpty else { return }
        // The click's action is the first that is not `Action.openReels` (P4r2-02), as in the floater window.
        let action = request.actions.first(where: { !$0.isOpenReels })?.resolved(with: variables)
        // A tap inside a slide or a page is a *step* click, matching what the legacy carousel and
        // story report; a tap on the card itself stays a canvas click.
        if reelsTap == .notReels {
            switch request.step?.kind {
            case .carouselSlide:
                SDKInstance.shared.inlineReporter.reportCarouselStepClicked(
                    payload: payload, itemIndex: (request.step?.index ?? 0) + 1, action: action
                )
            case .storyPage:
                SDKInstance.shared.storyReporter.reportStoryStepClicked(
                    payload,
                    itemIndex: (request.step?.index ?? 0) + 1,
                    ctaLabel: request.label,
                    actionType: action?.analyticsType,
                    actionUrl: action?.analyticsURL
                )
            case nil:
                SDKInstance.shared.inlineReporter.emitInlineCanvasClick(
                    payload: payload,
                    elementId: request.elementId,
                    ctaLabel: request.label,
                    actionType: action?.analyticsType,
                    actionUrl: action?.analyticsURL,
                    ctaRole: request.isPrimary ? "primary" : "secondary",
                    timerContext: timerContext
                )
            }
        }
        // Hide means something slot-specific here: clear this slot for the
        // session. That deliberately bypasses the stickiness which otherwise
        // keeps an inline campaign alive across navigation.
        let dismiss = {
            SDKInstance.shared.inlineReporter.dismissInlineCanvas(
                slotKey: config.slotKey,
                payload: payload,
                timerContext: timerContext
            )
        }
        Task {
            await SDKInstance.shared.executeActionFlow(
                request.actions,
                variables: variables,
                campaignKey: payload.campaignKey,
                localActionExecutor: LocalActionExecutor(
                    dismiss: dismiss,
                    // A primary CTA already sent its CEP `cta_primary` above.
                    openGame: {
                        SDKInstance.shared.gamification.openGame(
                            forPayload: payload, reportClick: !request.isPrimary)
                    },
                    // `Action.openReels` was decided above, synchronously.
                    openReels: { _ in }
                )
            )
        }
    }
}
