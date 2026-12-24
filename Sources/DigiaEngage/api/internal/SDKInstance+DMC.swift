import Foundation
import UIKit

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

// Digia-decided campaigns. A campaign carrying a `rule` belongs to Digia: the
// engine evaluates it on each signal and routes the winner through the same
// gates a CEP-triggered campaign passes. A campaign with no rule belongs to
// the CEP, which calls in through `deliver` when it decides.

/// What the ``DecisionEngine`` reads from the SDK when it decides.
@MainActor
private final class EngineFacts: DecisionFacts {
    private unowned let sdk: SDKInstance

    init(_ sdk: SDKInstance) { self.sdk = sdk }

    var ready: Bool { sdk.sdkState == .ready && sdk.services != nil }

    func listeningTo(_ signal: RuleSignal) -> [CampaignModel] {
        sdk.campaignStore.listeningTo(signal)
    }

    func find(_ campaignKey: String) -> CampaignModel? { sdk.campaignStore.find(campaignKey) }

    var attributes: [String: Any] { sdk.services?.userContextManager.resolvedValues ?? [:] }

    var device: [String: Any] { sdk.deviceSnapshot() }

    func inAudience(_ campaign: CampaignModel) -> Bool {
        campaign.allowsUser(sdk.services?.userContextManager.eligibleCampaigns ?? [])
    }

    func capped(_ campaign: CampaignModel) -> Bool {
        sdk.services?.frequencyManager.blockReason(
            campaignKey: campaign.campaignKey, policy: campaign.frequency) != nil
    }

    var currentScreen: String { sdk.currentScreenForAnchorless ?? "" }

    func slotCampaignKey(_ slot: String) -> String? {
        sdk.inlineController.getCampaign(slot)?.campaignKey
    }

    func awaitsEvaluation(_ campaign: CampaignModel) -> Bool {
        campaign.audienceGated && sdk.services?.userContextManager.eligibility.awaits(campaign.campaignKey) == true
    }

    var audienceContext: String { sdk.services?.userContextManager.contextState ?? "missing" }
}

/// The prefix that marks a `cepCampaignId` as built by the SDK for a campaign
/// it fired itself, never by a real CEP plugin.
let selfTriggeredCepIdPrefix = "digia_trigger:"

/// The synthetic `cepCampaignId` for one firing of `campaignId`.
///
/// Distinct per firing, not per campaign, because a CEP's own id is: the whole
/// lifecycle downstream — impression dedup, dwell tracking, dismissal — keys
/// off this id, so reusing one across firings would make the second showing of
/// a campaign report no impression at all.
func selfTriggeredCepId(_ campaignId: String, firing: Int) -> String {
    "\(selfTriggeredCepIdPrefix)\(campaignId)#\(firing)"
}

extension SDKInstance {
    func makeDecisionEngine() -> DecisionEngine {
        DecisionEngine(
            facts: EngineFacts(self),
            route: { [weak self] campaign, firedBy, signal in
                self?.routeSelfTriggered(campaign, firedBy: firedBy, signal: signal)
                    ?? .dropped(reason: .notInitialized, detail: "The SDK was released")
            },
            nowMs: { [weak self] in self?.waitClock() ?? MonotonicClock.nowMs() }
        )
    }

    // MARK: Routing

    /// Routes one campaign the SDK fired itself, standing in for the payload a
    /// CEP would otherwise have supplied. It never touches a CEP plugin: the
    /// coordinator owner is `digia`, so its lifecycle events settle the
    /// presentation and reach no plugin.
    ///
    /// `signal` is the signal that fired the campaign — the event that matched
    /// an OR trigger, or the event a wait started from. Its properties feed the
    /// campaign's `{{ event.<key> }}` tokens; a non-event signal leaves the
    /// event scope empty, so those tokens use their fallback.
    private func routeSelfTriggered(
        _ campaign: CampaignModel, firedBy: String, signal: RuleSignal
    ) -> RoutingVerdict {
        // No CEP hands us per-firing values, so the campaign interpolates what
        // is known about this user — imported attributes and whatever the app
        // set — over its dashboard defaults, plus the `user.` / `event.`
        // context variables it declares. Only DMC campaigns declare any.
        let driver = DigiaDriver()
        let userAttributes = services?.userContextManager.resolvedAttributes ?? [:]
        var eventProperties: [String: Any] = [:]
        if case .event(_, let properties) = signal { eventProperties = properties }
        selfTriggerCount += 1
        let payload = CEPTriggerPayload(
            cepCampaignId: selfTriggeredCepId(campaign.id, firing: selfTriggerCount),
            campaignKey: campaign.campaignKey,
            cepMetadata: [:],
            variables: firingVariables(
                campaign, userAttributes: userAttributes, eventProperties: eventProperties)
        )
        let controller = coordinator.open(payload, owner: driver.owner)
        observeDelivery(controller, firedBy: firedBy)
        return routeOrDrop(controller, driver: driver)
    }

    /// The `device` values rules read. `os_version` is the bare version, or nil.
    func deviceSnapshot() -> [String: Any] {
        let context = services?.staticContext ?? [:]
        var snapshot: [String: Any] = [:]
        snapshot["platform"] = context["device_platform"]
        if let os = context["os_version"] as? String,
           let range = os.range(of: #"^(?:Android|iOS|Version) (\d+(?:\.\d+)*)"#, options: .regularExpression)
        {
            snapshot["os_version"] = os[range].split(separator: " ", maxSplits: 1).last.map(String.init)
        }
        snapshot["app_version"] = context["app_version"]
        snapshot["sdk_version"] = DigiaSdkVersion.value
        snapshot["locale"] = Locale.preferredLanguages.first
        snapshot["app_opens"] = appOpens.value
        // Read at each evaluation, so a login or logout counts at once.
        snapshot["identified"] = services?.identityManager.userId != nil
        if let pinned = deviceFactsForTesting { snapshot.merge(pinned) { $1 } }
        return snapshot
    }

    // MARK: Startup

    /// Reads whether the process launched in the background, then notes the open.
    func beginAppOpen() {
        if launchedInBackground() {
            inBackground = true
            engine.pause()
            dwellTracker.pause()
        }
        noteAppOpened()
    }

    /// `app_opened` fires at once in the foreground, or on the first return to it.
    func noteAppOpened() {
        if inBackground {
            appOpenedDue = true
        } else {
            sendAppOpened()
        }
    }

    /// Counted first, so the signal's own evaluation sees this open.
    private func sendAppOpened() {
        appOpens.countOpen()
        engine.send(.appOpened)
    }

    /// Lets held signals through, then loads the user context: ready never
    /// waits for it, only a campaign gated on the audience does.
    func openDecisionEngine(generation: Int) async {
        guard let services, initGeneration == generation else { return }
        let manager = services.userContextManager
        manager.configure(
            restoredUserId: services.identityManager.userId,
            restoredUserHash: services.identityManager.userHash
        )
        manager.onFetchStarted = { [weak self] in
            self?.holdGatedCampaigns(services, generation: generation) ?? {}
        }
        let launchContextEnded = holdGatedCampaigns(services, generation: generation)
        engine.ready()
        await manager.refresh()
        launchContextEnded()
    }

    /// Starts a wait for the user context: gated campaigns are held. The
    /// closure returned ends it, and releases them only if it is still the
    /// latest wait of the current SDK instance.
    private func holdGatedCampaigns(_ services: SDKServices, generation: Int) -> () -> Void {
        contextWaitId &+= 1
        let id = contextWaitId
        engine.holdForContext()
        return { [weak self] in
            guard let self, self.services === services, self.initGeneration == generation,
                self.contextWaitId == id
            else { return }
            self.engine.contextSettled()
        }
    }

    // MARK: Lifecycle

    func appDidEnterBackground() {
        engine.pause()
        inBackground = true
        // Nothing is dropped: a signal held for the campaigns or for the user context
        // outlives the background and is decided when its hold settles (#211).
    }

    func appWillEnterForeground() {
        // A background launch decides its splash first: a show holds the campaigns
        // again and a skip releases them, so app_opened below never draws under it.
        SplashHook.shared.willEnterForeground()
        // The session observes the notification itself, but don't rely on its observer
        // running first. Rotate here, so a session that timed out ends the waits before
        // this return's app_foregrounded starts its own.
        services?.sessionManager.touch()
        // A return to the foreground also sends pending survey submissions (D7).
        if let queue = services?.submissionReporter.queue { Task { await queue.drain() } }
        // Waits keep counting in the background but end only on screen. The
        // clock keeps counting through sleep, so the return reads it directly.
        let wasBackground = inBackground
        inBackground = false
        engine.resume()
        guard wasBackground else { return }
        if appOpenedDue {
            appOpenedDue = false
            sendAppOpened()
        } else {
            engine.send(.appForegrounded)
        }
        // Always ask: the manager skips the call unless the context expired or
        // the user's attributes changed since the last send.
        if let manager = services?.userContextManager {
            Task { @MainActor in await manager.refresh(holdsCampaigns: false) }
        }
    }

    /// A new session starts clean: no wait carries over.
    func sessionDidRotate() {
        // Rotation can fire from any thread; the engine lives on the main actor.
        if Thread.isMainThread {
            MainActor.assumeIsolated { endSession() }
        } else {
            Task { @MainActor [weak self] in self?.endSession() }
        }
    }

    private func endSession() {
        engine.reset()
    }

    // MARK: Identity

    /// The one path a user change takes, buffered or not. `nil` clears.
    /// Identity owns the change and the hash.
    func applyUserId(
        _ services: SDKServices,
        _ userId: String?,
        userHash: String? = nil,
        refreshContext: Bool = true
    ) {
        let identity = services.identityManager
        var trimmed = userId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed?.isEmpty == true { return }
        if let id = trimmed, !IdentityManager.isUsable(id) {
            // Every request carries the ID, so this one would make them all fail. Keeping the
            // previous user would credit their actions to someone else.
            log.e("setUserId() refused — the ID is longer than 1024 bytes or has control characters; the user is signed out")
            trimmed = nil
        }
        services.userContextManager.dropPreviousUser(trimmed)
        if trimmed != identity.userId { clearDigiaInlineContent() }
        if let trimmed {
            identity.setUserId(trimmed, userHash: userHash)
        } else {
            identity.clearUserId()
        }
        guard refreshContext else { return }
        let current = identity.userId
        // A set that identity refused leaves nothing to tell the context.
        if trimmed != nil, current == nil { return }
        let manager = services.userContextManager
        let currentHash = identity.userHash
        // The wait opens now, before this returns, so a trigger sent in the
        // same tick is held rather than judged against the previous user.
        // A clear takes no hold, so it must not release one: that would end
        // another call's wait.
        let held = current != nil
        if held { manager.holdForRefresh() }
        Task { @MainActor in
            defer { if held { manager.releaseUnusedHold() } }
            await manager.onUserIdChanged(current, userHash: currentHash)
        }
    }

    /// Clears the inline content Digia decided for the user who is leaving, so
    /// it does not stay for the next one. A CEP's inline content is left alone.
    private func clearDigiaInlineContent() {
        for (slot, payload) in inlineController.slotOccupants
        where payload.cepCampaignId.hasPrefix(selfTriggeredCepIdPrefix) {
            inlineController.dismissCampaign(slot, reason: .cancelled)
        }
    }

    // MARK: Host API

    /// Supplies attributes about the current user, for campaigns to interpolate.
    /// Calls merge. Requires `setUserId`; attributes describe an identified user.
    func setUserAttributes(_ attributes: [String: Any]) async {
        guard let services else {
            log.e("setUserAttributes() ignored — called before initialize()")
            return
        }
        await services.userContextManager.setUserAttributes(attributes)
    }

    /// ``setUserAttributes(_:)`` without waiting for the sync: the attributes
    /// are merged before this returns, so an event sent right after sees them.
    func setUserAttributesNow(_ attributes: [String: Any]) {
        guard let manager = services?.userContextManager else {
            log.e("setUserAttributes() ignored — called before initialize()")
            return
        }
        if manager.mergeAttributes(attributes) { syncAttributes(manager) }
    }

    /// Removes one attribute of the current user.
    func removeUserAttribute(_ name: String) {
        guard let manager = services?.userContextManager else {
            log.e("removeUserAttribute() ignored — called before initialize()")
            return
        }
        manager.removeAttribute(name)
        syncAttributes(manager)
    }

    private func syncAttributes(_ manager: UserContextManager) {
        // Open now, so an event sent in the same tick is held.
        manager.holdForRefresh()
        Task {
            defer { manager.releaseUnusedHold() }
            await manager.refresh()
        }
    }

    /// Records an event the app performed, such as a purchase.
    ///
    /// Queued and sent in batches alongside campaign analytics; never blocks.
    /// The name and `properties` are also evaluated against Digia-owned rules.
    func trackEvent(_ eventName: String, properties: [String: Any] = [:]) {
        guard let services else {
            log.e("trackEvent() ignored — called before initialize()")
            return
        }
        log.d("trackEvent (name=\(eventName), properties=\(properties.keys.sorted().joined(separator: ",")))")
        // An invalid call is not a signal: nothing is queued and no rule is
        // evaluated. Names are trimmed, as the server does, so both validate
        // the same name.
        let name = eventName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidAppEventName(name, limits: appEventLimits) else {
            log.w(
                "trackEvent dropped — invalid app event name",
                stage: .session,
                reason: TimelineReason.appEventInvalid,
                extras: ["event_name": String(name.prefix(appEventLimits.nameMaxLength))]
            )
            return
        }
        let cleaned = cleanAppEventProperties(properties, limits: appEventLimits)
        if !cleaned.dropped.isEmpty {
            // The event is kept; only the values the backend can't store go.
            log.w(
                "trackEvent(\(name)) dropped values that are not a string, "
                    + "number, boolean or list of those: \(cleaned.dropped.joined(separator: ", "))",
                stage: .session,
                reason: TimelineReason.appEventInvalid,
                extras: ["event_name": name]
            )
        }
        let signal = RuleSignal.event(name, cleaned.properties)
        // Before the enqueue, so a wait cannot end while this event is in
        // flight, even when the bus queues the signal behind one being handled.
        engine.cancelWaits(signal)
        // Queued first, so the event precedes anything a rule emits.
        var queued: (entry: [String: Any], occurredAt: Date)?
        services.appEventsService?.onQueued = { queued = ($0, $1) }
        services.appEventsService?.track(name, properties: cleaned.properties)
        engine.send(signal)
        // After its own trigger, which is decided with what was known before it.
        if let queued {
            services.userContextManager.eligibility.record(queued.entry, occurredAt: queued.occurredAt, isAppEvent: true)
        }
    }

    /// Resets what DMC keeps, for tests.
    func resetDecisionStateForTesting() {
        engine.close()
        engine.reset()
        engine.resume()
        inBackground = false
        appOpenedDue = false
        appOpens = AppOpensCounter()
        selfTriggerCount = 0
    }
}
