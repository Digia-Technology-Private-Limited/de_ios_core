import Foundation
import os

/// The SDK's single entry point for emitting events, and the one place every
/// emission is logged.
///
/// Facade over the two delivery channels, which carry deliberately different
/// event models: the owning presentation gets the coarse ``DigiaExperienceEvent``
/// protocol via ``toCep(_:payload:)``; Digia analytics gets the rich, campaign-grouped
/// ``EngageAnalyticsEvent`` via ``toDigia(_:payload:)``. ``toBoth(_:_:payload:)``
/// fires a dual signal (e.g. a nudge impression). Also owns the first-render
/// impression dedup, an emission concern rather than widget state. Ported from
/// Android `internal/event/EngageEventEmitter.kt`.
private let log = DigiaLogger("analytics")

@MainActor
final class EngageEventEmitter {
    /// Where an event actually goes — real delivery, or a live test's ACK
    /// redirect — decided once per call via `sink(for:)` rather than each
    /// method separately checking `isLiveTestCepId`.
    @MainActor
    private protocol EventSink {
        func toCep(_ event: DigiaExperienceEvent, payload: CEPTriggerPayload)
        func toDigia(_ event: EngageAnalyticsEvent, payload: CEPTriggerPayload)
        func onFirstImpression(payload: CEPTriggerPayload, event: EngageAnalyticsEvent)
    }

    @MainActor
    private final class RealEventSink: EventSink {
        let cep: PresentationSink
        let digia: DigiaAnalyticsSink

        init(cep: PresentationSink, digia: DigiaAnalyticsSink) {
            self.cep = cep
            self.digia = digia
        }

        func toCep(_ event: DigiaExperienceEvent, payload: CEPTriggerPayload) {
            // Deliberately unlogged: this hands the event to the coordinator, which settles
            // the owning presentation, and the plugin that owns it logs what it then did
            // with its CEP ("CEP impression marked", "In-app slot released"). One fact,
            // one line, one owner.
            cep.deliver(event, payload: payload)
        }

        func toDigia(_ event: EngageAnalyticsEvent, payload: CEPTriggerPayload) {
            log.i(
                "Event fired: \"\(event.eventName)\" (\(type(of: event))) (cepCampaignId=\(payload.cepCampaignId), properties=\(event.properties))",
                campaign: payload.campaignKey
            )
            digia.deliver(event, payload: payload)
        }

        func onFirstImpression(payload: CEPTriggerPayload, event: EngageAnalyticsEvent) {
            toDigia(event, payload: payload)
            toCep(.impressed, payload: payload)
        }
    }

    @MainActor
    private final class LiveTestEventSink: EventSink {
        let onLiveTestShown: ((String) -> Void)?
        let onLiveTestDismissed: ((String, DismissReason, Bool) -> Void)?

        init(
            onLiveTestShown: ((String) -> Void)?,
            onLiveTestDismissed: ((String, DismissReason, Bool) -> Void)?
        ) {
            self.onLiveTestShown = onLiveTestShown
            self.onLiveTestDismissed = onLiveTestDismissed
        }

        func toCep(_ event: DigiaExperienceEvent, payload: CEPTriggerPayload) {
            // A live test has no CEP to mark, so this sink exists to turn the
            // two events a person watching the dashboard actually cares about
            // — it appeared, and how it ended — into the invocation's own
            // uplink.
            switch event {
            case .impressed:
                onLiveTestShown?(payload.cepCampaignId)
            case .dismissed(let reason, let completed):
                onLiveTestDismissed?(payload.cepCampaignId, reason, completed)
            case .clicked:
                break
            }
        }

        func toDigia(_ event: EngageAnalyticsEvent, payload: CEPTriggerPayload) {
            // Suppressed entirely — a live test must never reach real analytics.
        }

        func onFirstImpression(payload: CEPTriggerPayload, event: EngageAnalyticsEvent) {
            onLiveTestShown?(payload.cepCampaignId)
        }
    }

    private let realSink: RealEventSink
    private let liveTestSink: LiveTestEventSink

    private func sink(for payload: CEPTriggerPayload) -> EventSink {
        isLiveTestCepId(payload.cepCampaignId) ? liveTestSink : realSink
    }

    /// `cepCampaignId`s that have already fired a Digia first-render impression.
    private var digiaImpressed: Set<String> = []

    private var timerImpressedStateByCampaign: [String: String] = [:]

    /// Showings that converted, until their `Experience Dismissed` says so.
    private var converted: Set<String> = []

    init(
        cep: PresentationSink,
        digia: DigiaAnalyticsSink,
        onLiveTestShown: ((String) -> Void)? = nil,
        onLiveTestDismissed: ((String, DismissReason, Bool) -> Void)? = nil
    ) {
        self.realSink = RealEventSink(cep: cep, digia: digia)
        self.liveTestSink = LiveTestEventSink(
            onLiveTestShown: onLiveTestShown,
            onLiveTestDismissed: onLiveTestDismissed
        )
    }

    /// Coarse lifecycle signal to the owning presentation only.
    func toCep(_ event: DigiaExperienceEvent, payload: CEPTriggerPayload) {
        sink(for: payload).toCep(event, payload: payload)
    }

    /// Rich analytics signal to Digia only. `isPrimary` says that a step click hit a button the author
    /// marked primary, where the event itself cannot.
    func toDigia(_ event: EngageAnalyticsEvent, payload: CEPTriggerPayload, isPrimary: Bool = false) {
        sink(for: payload).toDigia(withConversion(event, payload, isPrimary), payload: payload)
    }

    private func withConversion(
        _ event: EngageAnalyticsEvent, _ payload: CEPTriggerPayload, _ isPrimary: Bool
    ) -> EngageAnalyticsEvent {
        let properties = event.properties
        // A game opened from an entry shares the entry's delivery, but is a showing of its own.
        let isGame = event.eventName == "Digia Game Played" || properties["display_style"] as? String == GameEvent.displayStyle
        let showing = (payload.presentationId ?? payload.cepCampaignId) + (isGame ? "/game" : "")
        switch event.eventName {
        case "Digia Experience Viewed":
            converted.remove(showing)
        case "Digia Experience Clicked":
            // Starting a survey is no conversion, only finishing it is.
            if properties["cta_role"] as? String != "secondary", !(event is SurveyEvent.Clicked) { converted.insert(showing) }
        case "Digia Step Clicked":
            if isPrimary || (event as? ReelsEvent.StepClicked)?.ctaRole == "primary" { converted.insert(showing) }
        case "Digia Experience Completed", "Digia Game Played":
            // A floating video that starts at full size sends Completed on every close.
            if !(event is FloaterEvent.Completed) { converted.insert(showing) }
        case "Digia Experience Dismissed":
            return ShowingEndedEvent(event: event, converted: converted.remove(showing) != nil)
        default: break
        }
        return event
    }

    /// Fires a coarse CEP signal and its rich Digia counterpart together.
    func toBoth(_ cepEvent: DigiaExperienceEvent, _ digiaEvent: EngageAnalyticsEvent, payload: CEPTriggerPayload) {
        toCep(cepEvent, payload: payload)
        toDigia(digiaEvent, payload: payload)
    }

    /// Records `event` (a campaign "Viewed") to Digia the first time its campaign
    /// renders, deduped by `cepCampaignId`. CEP impressions share this dedup.
    func digiaImpressionOnce(payload: CEPTriggerPayload, event: EngageAnalyticsEvent) {
        guard digiaImpressed.insert(payload.cepCampaignId).inserted else { return }
        sink(for: payload).onFirstImpression(payload: payload, event: event)
    }

    func digiaTimerStateImpressionOnce(
        payload: CEPTriggerPayload,
        stateID: String,
        event: EngageAnalyticsEvent
    ) {
        guard timerImpressedStateByCampaign[payload.cepCampaignId] != stateID else { return }
        timerImpressedStateByCampaign[payload.cepCampaignId] = stateID
        if digiaImpressed.insert(payload.cepCampaignId).inserted {
            toCep(.impressed, payload: payload)
            toDigia(event, payload: payload)
        } else {
            // One showing is one view; a later state is a step of it.
            toDigia(InlineCanvasEvent.StepViewed(viewed: event), payload: payload)
        }
    }

    /// Whether this campaign has recorded its first-render impression — the
    /// surface rule's "displayed" (SR05).
    func hasImpressed(_ cepCampaignId: String) -> Bool {
        digiaImpressed.contains(cepCampaignId)
    }

    /// Claims the campaign's first impression for a caller that sends its own `Experience Viewed` through
    /// `SurfaceContext.impressed` (a reels inline entry): true once, until ``resetImpression(_:)``. It shares the mark of
    /// ``digiaImpressionOnce(payload:event:)``, so a showing is never impressed twice.
    func claimFirstImpression(_ payload: CEPTriggerPayload) -> Bool {
        digiaImpressed.insert(payload.cepCampaignId).inserted
    }

    func inlineRemoved(_ payload: CEPTriggerPayload, reason: DismissReason = .userClose) {
        resetImpression(payload.cepCampaignId)
        toCep(.dismissed(reason: reason), payload: payload)
    }

    func clicked(payload: CEPTriggerPayload, elementId: String) {
        toCep(.clicked(elementID: elementId), payload: payload)
    }

    /// Forgets the impression mark so a later re-trigger re-arms it.
    func resetImpression(_ cepCampaignId: String) {
        digiaImpressed.remove(cepCampaignId)
        timerImpressedStateByCampaign.removeValue(forKey: cepCampaignId)
    }

    /// Forgets every impression mark.
    func clearImpressions() {
        digiaImpressed.removeAll()
        timerImpressedStateByCampaign.removeAll()
    }
}
