import Foundation

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

/// What the ``DecisionEngine`` reads from the SDK when it decides.
@MainActor
protocol DecisionFacts: AnyObject {
    /// The SDK is ready and its campaigns are loaded.
    var ready: Bool { get }
    func listeningTo(_ signal: RuleSignal) -> [CampaignModel]
    func find(_ campaignKey: String) -> CampaignModel?
    var attributes: [String: Any] { get }
    var device: [String: Any] { get }
    func inAudience(_ campaign: CampaignModel) -> Bool
    func capped(_ campaign: CampaignModel) -> Bool
    /// The screen now, or empty.
    var currentScreen: String { get }
    /// The key of the campaign in `slot`, if any.
    func slotCampaignKey(_ slot: String) -> String?
    /// The audience state, for the `not_in_audience` log.
    var audienceContext: String { get }
    /// Whether the campaign's eligibility is being evaluated again.
    func awaitsEligibility(_ campaign: CampaignModel) -> Bool
}

extension DecisionFacts {
    func awaitsEligibility(_ campaign: CampaignModel) -> Bool { false }
}

/// Shows a campaign the SDK fired itself; `firedBy` names the cause in logs.
/// Returns what routing decided: taken, or dropped with its reason.
typealias RouteCampaign = (CampaignModel, String, RuleSignal) throws -> RoutingVerdict

/// Decides which Digia-owned campaign a signal shows: holds signals until
/// `ready`, evaluates them one at a time, runs waits, and hands each winner to
/// the injected router.
@MainActor
final class DecisionEngine {
    private let facts: DecisionFacts
    private let route: RouteCampaign
    private let nowMs: () -> Int
    lazy var waits = Waits(
        onElapsed: { [weak self] due in self?.onWaitsElapsed(due) }, nowMs: nowMs)
    private lazy var gate: SignalGate = {
        let bus = SignalBus { [weak self] signal, ageMs in
            try self?.evaluate(signal, ageMs: ageMs)
        }
        return SignalGate(
            send: { signal, ageMs in bus.send(signal, ageMs: ageMs) }, nowMs: nowMs,
            onExpired: { [weak self] signal in self?.reportExpired(signal) })
    }()

    /// In front of everything else: closed while the launch splash is armed or showing, so no signal,
    /// the app open included, reaches a campaign until the splash has left. Open the rest of the time.
    /// Time under the splash does not count toward the hold limit, so a held app open is not dropped
    /// as stale however long the splash stays.
    private lazy var splashClock = SplashHoldClock(base: nowMs)
    private lazy var splashGate: SignalGate = {
        let gate = SignalGate(
            send: { [weak self] signal, _ in self?.gate.send(signal) }, nowMs: { [splashClock] in splashClock.now() },
            onExpired: { [weak self] signal in self?.reportExpired(signal) })
        gate.open()
        return gate
    }()

    /// Closed while a user-context fetch is in flight: only `audienceGated`
    /// campaigns wait for it, so only their signals are held here.
    private lazy var contextGate: SignalGate = {
        let bus = SignalBus { [weak self] signal, ageMs in
            try self?.evaluateGated(signal, ageMs: ageMs)
        }
        let gate = SignalGate(
            send: { signal, ageMs in bus.send(signal, ageMs: ageMs) }, nowMs: nowMs,
            onExpired: { [weak self] signal in self?.reportExpired(signal) })
        gate.open()
        return gate
    }()

    /// The longest a trigger waits for an eligibility evaluation, from the trigger.
    static let maxEvaluationWaitMs = 5_000

    /// Triggers that wait for one, and the campaigns that wait. The rest were decided at once.
    /// One that waited too long is dropped by the next ``eligibilitySettled(pending:)``.
    private typealias HeldTrigger = (signal: RuleSignal, atMs: Int, campaignKeys: Set<String>)
    private var evaluationHeld: [HeldTrigger] = []
    /// Ended waits whose campaigns' eligibility is checked again, under the same limit.
    private var elapsedHeld: [(due: [PendingWait], atMs: Int)] = []

    /// Reports each unusable rule once per session, not on every signal.
    private var reportedRuleFailures: Set<String> = []
    private var reportedDefaultPriority: Set<String> = []

    init(facts: DecisionFacts, route: @escaping RouteCampaign, nowMs: @escaping () -> Int) {
        self.facts = facts
        self.route = route
        self.nowMs = nowMs
    }

    /// Held until ``ready()``, then evaluated.
    func send(_ signal: RuleSignal) {
        splashGate.send(signal)
    }

    /// The launch splash is up or about to be: signals wait, in arrival order.
    func holdForSplash() {
        guard splashGate.isOpen else { return }
        splashClock.pause()
        splashGate.close()
        waits.splashHeld = true
    }

    /// The splash is gone: replays what waited, oldest first.
    func releaseSplash() {
        splashClock.resume()
        splashGate.open()
        waits.splashHeld = false
    }

    /// A new process for the splash, for tests: what the old splash held back died with it, so it is dropped,
    /// not replayed.
    func dropSplashHoldForTesting() {
        splashClock.resume()
        splashGate.close()
        splashGate.open()
        waits.splashHeld = false
    }

    var isReady: Bool { gate.isOpen }

    /// A user-context fetch is in flight (see ``holdForContext()``). Read by
    /// the YAML driver to await a `setUserId`; behaviour is unchanged.
    var isAwaitingContext: Bool { !contextGate.isOpen }

    /// The campaigns are loaded: replays the held signals. The user context is
    /// not waited for; see ``holdForContext()``.
    func ready() {
        gate.open()
    }

    /// Loading failed or the SDK was reset: drops what was held and holds again.
    func close() {
        gate.close()
        evaluationHeld = []
        elapsedHeld = []
        contextGate.dropHeld()
        contextGate.open()
    }

    /// A user-context fetch starts: an `audienceGated` campaign waits for it,
    /// every other campaign is decided at once. A second fetch while one is in
    /// flight keeps what is already held.
    func holdForContext() {
        if contextGate.isOpen { contextGate.close() }
    }

    /// The fetch ended, or failed: replays the signals held for gated
    /// campaigns against the context now held.
    func contextSettled() {
        contextGate.open()
    }

    /// The app left the screen: waits keep counting but do not fire.
    func pause() {
        waits.pause()
    }

    /// The app is back: fires every wait that ended meanwhile.
    func resume() {
        waits.resume()
    }

    /// Evaluates the Digia-owned rules that listen for `signal` and routes the
    /// eligible campaign with the highest priority.
    private func evaluate(_ signal: RuleSignal, ageMs: Int) throws {
        guard facts.ready, gate.isOpen else { return }
        // Cancels first, so the signal that starts a wait cannot also end it.
        cancelWaits(signal)
        var candidates = facts.listeningTo(signal)
        if !contextGate.isOpen {
            // Gated campaigns decide when the context arrives; the rest do not wait.
            if candidates.contains(where: \.audienceGated) { contextGate.send(signal) }
            candidates = candidates.filter { !$0.audienceGated }
        }
        try decideOrWait(signal, ageMs: ageMs, candidates: candidates)
    }

    /// A signal held for the user context, now that it is here: decides the
    /// gated campaigns only. The others were decided when it arrived.
    private func evaluateGated(_ signal: RuleSignal, ageMs: Int) throws {
        guard facts.ready, gate.isOpen else { return }
        try decideOrWait(signal, ageMs: ageMs, candidates: facts.listeningTo(signal).filter(\.audienceGated))
    }

    /// Decides `candidates` now, except those whose eligibility is being evaluated again.
    private func decideOrWait(_ signal: RuleSignal, ageMs: Int, candidates: [CampaignModel]) throws {
        let waiting = Set(candidates.filter { facts.awaitsEligibility($0) }.map(\.campaignKey))
        if !waiting.isEmpty, ageMs < Self.maxEvaluationWaitMs {
            if evaluationHeld.count == SignalGate.maxHeld { evaluationHeld.removeFirst() }
            evaluationHeld.append((signal, nowMs() - ageMs, waiting))
        }
        try decide(signal, ageMs: ageMs, candidates: candidates.filter { !waiting.contains($0.campaignKey) })
    }

    /// A second event during the request may require a follow-up before a campaign can decide.
    func eligibilitySettled(pending: Set<String>) {
        let triggers = evaluationHeld
        let elapsed = elapsedHeld
        evaluationHeld.removeAll()
        elapsedHeld.removeAll()
        guard facts.ready, gate.isOpen else { return }
        for held in triggers where nowMs() - held.atMs < Self.maxEvaluationWaitMs {
            let remaining = held.campaignKeys.intersection(pending)
            if !remaining.isEmpty { evaluationHeld.append((held.signal, held.atMs, remaining)) }
            let resolved = held.campaignKeys.subtracting(pending)
            guard !resolved.isEmpty else { continue }
            do {
                // The campaign delay starts only after the eligibility decision.
                try decide(held.signal, ageMs: 0, candidates: facts.listeningTo(held.signal).filter {
                    resolved.contains($0.campaignKey)
                })
            } catch {
                log.e("Signal dropped — rule handling threw", error: error)
            }
        }
        for held in elapsed where nowMs() - held.atMs < Self.maxEvaluationWaitMs {
            let unsure = held.due.filter { pending.contains($0.campaignKey) }
            if !unsure.isEmpty { elapsedHeld.append((unsure, held.atMs)) }
            showFirst(held.due.filter { !pending.contains($0.campaignKey) })
        }
    }

    private func decide(_ signal: RuleSignal, ageMs: Int, candidates: [CampaignModel]) throws {
        let decision = pickCampaign(
            candidates,
            signal: signal,
            attributes: facts.attributes,
            device: facts.device,
            currentScreen: facts.currentScreen,
            isWaiting: { self.waits.isWaiting($0) },
            inAudience: facts.inAudience,
            capped: facts.capped
        )
        for skip in decision.skipped {
            switch skip {
            case .alreadyWaiting(let campaign):
                logAlreadyWaiting(campaign.campaignKey)
            case .ineligible(let campaign, let reason, let detail):
                reportIneligible(campaign, reason: reason, detail: detail)
            }
        }
        try routeInlineWinners(decision.inlineWinners, signal: signal)
        try routeWinner(decision, signal: signal)
        // After the winner: a wait that already ended, as for a held signal,
        // fires at once and must not take the surface ahead of it.
        startRuleWaits(decision.waiting, signal: signal, ageMs: ageMs)
    }

    private func routeWinner(_ decision: RuleDecision, signal: RuleSignal) throws {
        guard let winner = decision.winner, let winnerRule = decision.winnerRule else { return }
        for campaign in [winner] + decision.heldBack {
            reportDefaultedPriority(campaign)
        }
        for loser in decision.heldBack {
            let loserPriority = loser.rule?.priority
            let why =
                loserPriority == winnerRule.priority
                ? "wins the tie by campaign key"
                : "has a higher priority"
            let priorityText = formatPriority(loserPriority)
            log.d(
                "Not shown — \(winner.campaignKey) \(why) "
                    + "(priority \(formatPriority(winnerRule.priority)) vs \(priorityText))",
                campaign: loser.campaignKey,
                stage: .gating,
                reason: TimelineReason.lowerPriority,
                extras: [
                    "verdict": "eligible",
                    "outcome": "held_back",
                    "lost_to": winner.campaignKey,
                ]
            )
        }
        _ = try route(winner, signal.name, signal)
    }

    /// Routes each slot's winner as its own presentation, at once: an inline
    /// campaign's wait is ignored. A winner already in its slot is skipped, so a
    /// frequent trigger neither drops it `surface_busy` nor replaces it.
    private func routeInlineWinners(_ winners: [SlotWinner], signal: RuleSignal) throws {
        for slotWinner in winners {
            let campaign = slotWinner.campaign
            let inSlot = facts.slotCampaignKey(slotWinner.slot) == campaign.campaignKey
            if inSlot {
                log.d(
                    "Skipped — already in slot \(slotWinner.slot)",
                    campaign: campaign.campaignKey,
                    stage: .gating,
                    extras: ["outcome": "already_in_slot"])
            } else {
                for candidate in [campaign] + slotWinner.heldBack {
                    reportDefaultedPriority(candidate)
                }
            }
            // The others lose to this winner whether or not it routes again.
            for loser in slotWinner.heldBack {
                log.d(
                    "Not shown — \(campaign.campaignKey) wins slot \(slotWinner.slot)",
                    campaign: loser.campaignKey,
                    stage: .gating,
                    reason: TimelineReason.lowerPriority,
                    extras: [
                        "verdict": "eligible",
                        "outcome": "held_back",
                        "lost_to": campaign.campaignKey,
                    ]
                )
            }
            if case .valid(let rule)? = campaign.rule, rule.wait != nil {
                log.d(
                    "Wait ignored — an inline campaign shows at once",
                    campaign: campaign.campaignKey)
            }
            guard !inSlot else { continue }
            _ = try route(campaign, signal.name, signal)
        }
    }

    private func startRuleWaits(
        _ waiting: [(CampaignModel, ValidRule)],
        signal: RuleSignal,
        ageMs: Int
    ) {
        guard !waiting.isEmpty else { return }
        for (campaign, rule) in waiting {
            guard let wait = rule.wait else { continue }
            // A signal held before the SDK was ready has already used part of it.
            let remaining = min(max(wait.ms - ageMs, 0), wait.ms)
            log.d(
                "Waiting \(remaining) ms before the campaign shows",
                campaign: campaign.campaignKey,
                stage: .gating,
                reason: TimelineReason.waitStarted,
                extras: ["ms": String(wait.ms), "remaining_ms": String(remaining)]
            )
        }
        waits.start(
            waiting.compactMap { campaign, rule in
                guard let wait = rule.wait else { return nil }
                return (campaign.campaignKey, rule.priority, wait)
            },
            trigger: signal,
            screen: facts.currentScreen,
            elapsedMs: ageMs
        )
    }

    /// Ends the waits `signal` cancels, before it is queued, so a wait cannot
    /// end while the signal is in flight.
    func cancelWaits(_ signal: RuleSignal) {
        for (pending, cause) in waits.cancelMatching(signal) {
            logWaitCancelled(pending, cause: cause)
        }
    }

    /// A held signal outlived the hold limit and was dropped; reported to Digia
    /// as a health event.
    private func reportExpired(_ signal: RuleSignal) {
        log.w(
            "Dropped — held longer than \(SignalGate.maxHoldMs) ms",
            stage: .gating,
            reason: TimelineReason.gatedTriggerExpired,
            extras: ["signal": signal.indexKey])
    }

    private func logAlreadyWaiting(_ campaignKey: String) {
        log.d(
            "Ignored — the campaign already waits",
            campaign: campaignKey,
            stage: .gating,
            reason: TimelineReason.waitInProgress)
    }

    private func logWaitCancelled(_ pending: PendingWait, cause: WaitCancelCause) {
        log.d(
            "Wait cancelled — \(cause.wire)",
            campaign: pending.campaignKey,
            stage: .gating,
            reason: TimelineReason.waitCancelled,
            extras: ["cause": cause.wire]
        )
    }

    /// The session ended: drops held signals except the app open, and ends every wait.
    func reset() {
        reportedRuleFailures.removeAll()
        reportedDefaultPriority.removeAll()
        gate.dropHeldExcept { if case .appOpened = $0 { true } else { false } }
        contextGate.dropHeld()
        evaluationHeld = []
        elapsedHeld = []
        for pending in waits.cancelAll() {
            logWaitCancelled(pending, cause: .sessionEnded)
        }
    }

    /// An answer can expire during a rule's wait, so a campaign whose eligibility is in doubt is checked again first.
    private func onWaitsElapsed(_ due: [PendingWait]) {
        let unsure = Set(due.map(\.campaignKey).filter { facts.find($0).map(facts.awaitsEligibility) == true })
        if !unsure.isEmpty { elapsedHeld.append((due.filter { unsure.contains($0.campaignKey) }, nowMs())) }
        showFirst(due.filter { !unsure.contains($0.campaignKey) })
    }

    /// Waits that ended at the same moment, highest priority first (D4): each
    /// that is no longer eligible, or that the router drops, logs its own reason
    /// and the next one gets its turn. The first the router takes is the only
    /// one that shows; the rest lost on priority.
    private func showFirst(_ due: [PendingWait]) {
        var lead: PendingWait?
        for pending in due {
            guard let lead else {
                if onWaitElapsed(pending)?.isAccepted == true { lead = pending }
                continue
            }
            let why =
                pending.priority == lead.priority
                ? "wins the tie by campaign key"
                : "has a higher priority"
            log.d(
                "Not shown — \(lead.campaignKey) \(why) "
                    + "(priority \(formatPriority(lead.priority)) vs \(formatPriority(pending.priority)))",
                campaign: pending.campaignKey,
                stage: .gating,
                reason: TimelineReason.lowerPriority,
                extras: [
                    "verdict": "eligible",
                    "outcome": "held_back",
                    "lost_to": lead.campaignKey,
                ]
            )
        }
    }

    /// A wait ran its full time: check the campaign again with the trigger's
    /// properties and current user values, then route it. Returns the router's
    /// verdict, or nil when the campaign did not reach the router. Never throws.
    private func onWaitElapsed(_ pending: PendingWait) -> RoutingVerdict? {
        let key = pending.campaignKey
        let campaign = facts.ready ? facts.find(key) : nil
        guard let campaign else {
            logWaitEnded(key, outcome: "gone")
            return nil
        }
        // Checked again, here: leaving the screen and coming back in time is fine.
        if case .valid(let validRule)? = campaign.rule, let screens = validRule.screens,
           !screens.contains(facts.currentScreen)
        {
            logWaitCancelled(pending, cause: .notOnTargetScreen)
            return nil
        }
        let verdict = evaluateOne(
            campaign, trigger: pending.trigger,
            attributes: facts.attributes, device: facts.device)
        guard let verdict else {
            logWaitEnded(key, outcome: "gone")
            return nil
        }
        if verdict.kind == .notTriggered {
            logWaitEnded(key, outcome: "rule_changed")
            return nil
        }
        // The time that passed, which a sleeping phone or a held signal makes
        // differ from the configured length.
        let elapsedMs = nowMs() - pending.startedAtMs
        log.d(
            "Wait ended after \(elapsedMs) ms",
            campaign: key,
            stage: .gating,
            reason: TimelineReason.waitEnded,
            extras: ["outcome": "checked", "ms": String(pending.wait.ms), "elapsed_ms": String(elapsedMs)]
        )
        if let reason = ineligibility(
            campaign, verdict: verdict, inAudience: facts.inAudience, capped: facts.capped)
        {
            reportIneligible(campaign, reason: reason, detail: verdict.detail)
            return nil
        }
        // On a timer, routing must cost at most this campaign, never the app.
        do {
            return try route(campaign, "\(pending.trigger.name) after wait", pending.trigger)
        } catch {
            log.e(
                "Dropped — routing threw after the wait",
                campaign: key,
                error: error,
                stage: .gating,
                reason: TimelineReason.internalError,
                extras: ["exception_class": String(describing: type(of: error))]
            )
            return nil
        }
    }

    private func logWaitEnded(_ campaignKey: String, outcome: String) {
        let message =
            outcome == "gone"
            ? "Wait ended — the campaign is no longer live"
            : "Wait ended — the rule changed and no longer matches"
        log.d(
            message,
            campaign: campaignKey,
            stage: .gating,
            reason: TimelineReason.waitEnded,
            extras: ["outcome": outcome]
        )
    }

    /// Bad server data; logged once per campaign per session.
    private func reportDefaultedPriority(_ campaign: CampaignModel) {
        guard case .valid(let rule)? = campaign.rule, rule.priorityDefaulted else { return }
        guard reportedDefaultPriority.insert(campaign.campaignKey).inserted else { return }
        log.w(
            "Missing or invalid priority — counted as \(formatPriority(defaultPriority))",
            campaign: campaign.campaignKey,
            stage: .gating
        )
    }

    private func reportIneligible(
        _ campaign: CampaignModel,
        reason: TimelineReason,
        detail: String?
    ) {
        var broken: [String: String]?
        switch reason {
        case .unsupportedFeature:
            broken = ["feature": detail ?? ""]
        case .malformedRule:
            let isParse: Bool
            if case .invalid? = campaign.rule { isParse = true } else { isParse = false }
            broken = ["exception_class": isParse ? "parse" : (detail ?? "")]
        default:
            broken = nil
        }
        if let broken {
            // Bad server data; logged once per campaign per session.
            guard reportedRuleFailures.insert(campaign.campaignKey).inserted else { return }
            log.w(
                "Ineligible — \(reason.wire): \(detail ?? "")",
                campaign: campaign.campaignKey,
                stage: .gating,
                reason: reason,
                extras: ["verdict": "ineligible"].merging(broken) { $1 }
            )
            return
        }
        var extras = ["verdict": "ineligible"]
        if reason == .conditionFailed { extras["condition"] = detail ?? "" }
        if reason == .notOnTargetScreen { extras["screen"] = detail ?? "" }
        if reason == .notInAudience { extras["context"] = facts.audienceContext }
        log.d(
            "Ineligible — \(reason.wire)",
            campaign: campaign.campaignKey,
            stage: .gating,
            reason: reason,
            extras: extras
        )
    }

    private func formatPriority(_ value: Double?) -> String {
        guard let value else { return "?" }
        // `Int(_:)` traps outside the Int range, and priority is any finite server number.
        return value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }
}
