import Foundation
import Testing

@testable import DigiaEngage

/// The part only the coordinator can get wrong.
///
/// `PresentationControllerTests` already pins what a controller enforces about
/// itself (G1, G3, G4, G5, G8); this is about routing events to the *right*
/// controller, forgetting settled ones, the two watchdogs (G7), and detach (G6).
@MainActor
@Suite("PresentationCoordinator")
struct PresentationCoordinatorTests {
    /// Watchdog timeouts default to "never" so a test that is not about them
    /// cannot be flaked by one.
    private func makeCoordinator(
        acceptance: TimeInterval = 60,
        anchor: TimeInterval = 60,
        onCancelSurface: @escaping (CEPTriggerPayload) -> Void = { _ in }
    ) -> PresentationCoordinator {
        var minted = 0
        return PresentationCoordinator(
            idGenerator: {
                minted += 1
                return "p\(minted)"
            },
            onCancelSurface: onCancelSurface,
            acceptanceTimeout: acceptance,
            anchorLayoutTimeout: anchor
        )
    }

    /// Waits (up to 5 s) for a watchdog's effect. Polls rather than sleeping a
    /// fixed time: the main actor the watchdog runs on is shared with other
    /// suites and can be busy well past a short timeout.
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func payload(_ cepCampaignId: String, key: String = "campaign") -> CEPTriggerPayload {
        CEPTriggerPayload(cepCampaignId: cepCampaignId, campaignKey: key, cepMetadata: [:])
    }

    // MARK: - Ownership

    @Test("an event reaches the presentation that owns its payload and no other")
    func routesToTheOwner() {
        let coordinator = makeCoordinator()
        let first = coordinator.open(payload("a"), owner: "clevertap")
        let second = coordinator.open(payload("b"), owner: "clevertap")
        coordinator.accept(first, kind: .modal)
        coordinator.accept(second, kind: .modal)

        coordinator.handle(.impressed, payload: first.trigger)

        #expect(first.state == .displaying)
        #expect(second.state == .pending)
    }

    @Test("two deliveries of the same cepCampaignId stay distinct handles")
    func sameCepCampaignIdDoesNotCollide() {
        let coordinator = makeCoordinator()
        let first = coordinator.open(payload("same"), owner: "clevertap")
        let second = coordinator.open(payload("same"), owner: "clevertap")
        coordinator.accept(first, kind: .modal)
        coordinator.accept(second, kind: .modal)

        #expect(first.id != second.id)
        #expect(first.trigger.presentationId != second.trigger.presentationId)

        coordinator.handle(.dismissed(reason: .userClose), payload: second.trigger)

        #expect(second.isSettled)
        #expect(!first.isSettled)
    }

    @Test("an unstamped payload is a clean no-op")
    func unstampedPayloadIsIgnored() {
        let coordinator = makeCoordinator()
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)

        // A live test's payload, or anything rendered before a plugin attached.
        coordinator.handle(.dismissed(reason: .userClose), payload: payload("a"))

        #expect(!controller.isSettled)
        #expect(coordinator.liveCount == 1)
    }

    // MARK: - Forgetting

    @Test("a settled presentation leaves the registry")
    func settledPresentationsAreForgotten() async {
        let coordinator = makeCoordinator()
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)
        #expect(coordinator.liveCount == 1)

        controller.settle(.dropped(reason: .cancelled, detail: nil))
        await Task.yield()

        #expect(coordinator.liveCount == 0)
    }

    @Test("a settle the coordinator never saw still cleans up")
    func ownerCancelCleansUp() async {
        var cancelled: [String] = []
        let coordinator = makeCoordinator(onCancelSurface: { cancelled.append($0.cepCampaignId) })
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)

        // Straight through the read face — cleanup hangs off `outcome`, not off
        // each settling path, so this reaches the registry too.
        controller.presentation.cancel()
        await Task.yield()

        #expect(cancelled == ["a"])
        #expect(coordinator.liveCount == 0)
    }

    // MARK: - PresentationKind

    @Test("modal holds the CEP to its outcome; floating hands it back at the impression")
    func kindDecidesWhenTheHoldEnds() {
        let coordinator = makeCoordinator()
        let modal = coordinator.open(payload("m"), owner: "clevertap")
        let floating = coordinator.open(payload("f"), owner: "clevertap")
        coordinator.accept(modal, kind: .modal)
        coordinator.accept(floating, kind: .floating)

        #expect(!modal.isHoldReleased, "acceptance alone must not free a modal hold")
        #expect(!floating.isHoldReleased)

        coordinator.handle(.impressed, payload: modal.trigger)
        coordinator.handle(.impressed, payload: floating.trigger)

        #expect(!modal.isHoldReleased)
        #expect(floating.isHoldReleased)
        #expect(!floating.isSettled)
    }

    @Test("inline hands the hold back at acceptance, before any impression")
    func inlineReleasesHoldAtAcceptance() {
        // The slot may never be reached, so the hold cannot wait for it.
        let coordinator = makeCoordinator()
        let inline = coordinator.open(payload("i"), owner: "clevertap")
        coordinator.accept(inline, kind: .inline)

        #expect(inline.isHoldReleased)
        #expect(!inline.isSettled)

        // The later lifecycle still works: impression then dismissal.
        coordinator.handle(.impressed, payload: inline.trigger)
        #expect(inline.state == .displaying)
        coordinator.handle(.dismissed(reason: .userClose), payload: inline.trigger)
        #expect(inline.isSettled)
    }

    @Test("a click after the hold went back is still delivered")
    func clickAfterHoldRelease() {
        let coordinator = makeCoordinator()
        let controller = coordinator.open(payload("f"), owner: "clevertap")
        coordinator.accept(controller, kind: .floating)
        var signals: [PresentationSignal] = []
        _ = controller.presentation.onSignal { signals.append($0) }

        coordinator.handle(.impressed, payload: controller.trigger)
        coordinator.handle(.clicked(elementID: "cta"), payload: controller.trigger)

        #expect(controller.isHoldReleased)
        #expect(signals == [.displayed, .clicked(elementId: "cta")])
    }

    // MARK: - G7, the acceptance watchdog

    @Test("G7 — a presentation that never displays settles dropped(timeout)")
    func acceptanceWatchdogFires() async throws {
        let coordinator = makeCoordinator(acceptance: 0.02)
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)

        // Settling forgets the presentation on a later main-actor turn.
        try await waitUntil { controller.isSettled && coordinator.liveCount == 0 }

        #expect(controller.presentation.outcome.settledValue == .dropped(reason: .timeout, detail: "never displayed within the acceptance window"))
        #expect(controller.isHoldReleased)
        #expect(coordinator.liveCount == 0)
    }

    // Fails if the restart leaves the original window armed: the grant's share of the 15 s
    // would still drop a direct game that is mid-open (G43). Fails if:
    // PresentationCoordinator.swift `entry.acceptance?.cancel()` in `armAcceptance` -> `(deleted)`.
    @Test("G43 — restarting the acceptance window replaces the window armed at accept")
    func restartAcceptanceReplacesTheWindowArmedAtAccept() async throws {
        let coordinator = makeCoordinator(acceptance: 1.6)
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)
        try await Task.sleep(nanoseconds: 800_000_000)

        coordinator.restartAcceptance(controller.trigger)
        // 2.0 s after accept: 0.4 s past the window armed at accept (1.6 s) and 0.4 s inside the
        // restarted one (ends at 2.4 s), so a slow main actor has room either way.
        try await Task.sleep(nanoseconds: 1_200_000_000)
        #expect(!controller.isSettled)

        try await waitUntil { controller.isSettled }
        #expect(controller.presentation.outcome.settledValue?.reasonValue == "timeout")
    }

    // Fails if a restart re-arms a presentation that already displayed: a late grant callback
    // would then drop a game the user is playing. Fails if:
    // PresentationCoordinator.swift `entry.acceptance != nil` in `restartAcceptance` -> `true`.
    @Test("G43 — restarting the acceptance window never re-arms a displayed presentation")
    func restartAcceptanceNeverRearmsADisplayedPresentation() async throws {
        let coordinator = makeCoordinator(acceptance: 0.05)
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)
        coordinator.handle(.impressed, payload: controller.trigger)

        coordinator.restartAcceptance(controller.trigger)
        // Ten times the window a wrongly re-armed restart would have.
        try await Task.sleep(nanoseconds: 500_000_000)

        #expect(controller.state == .displaying)
        #expect(!controller.isSettled)
    }

    @Test("G7 — a window that ends with no host on screen settles dropped(host_not_mounted)")
    func acceptanceWatchdogWithNoHost() async throws {
        let coordinator = makeCoordinator(acceptance: 0.02)
        coordinator.noHostAtTimeout = { true }
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)

        try await waitUntil { controller.isSettled && coordinator.liveCount == 0 }

        #expect(controller.presentation.outcome.settledValue == .dropped(reason: .hostNotMounted, detail: "no Digia host was on screen within the acceptance window"))
        #expect(controller.isHoldReleased)
    }

    @Test("G7 — with the app in the background a hostless window stays a timeout")
    func acceptanceWatchdogBackgroundedStaysTimeout() async throws {
        let coordinator = makeCoordinator(acceptance: 0.02)
        coordinator.noHostAtTimeout = { true }
        coordinator.noteAppLeftForeground()
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)

        try await waitUntil { controller.isSettled }

        #expect(controller.presentation.outcome.settledValue?.reasonValue == "timeout")
    }

    @Test("SR60 — the acceptance watchdog settles first, then clears that delivery's surface")
    func acceptanceWatchdogClearsSurface() async throws {
        var cancelled: [CEPTriggerPayload] = []
        var settledBeforeTeardown = false
        var controller: PresentationController?
        let coordinator = makeCoordinator(
            acceptance: 0.02,
            onCancelSurface: { payload in
                settledBeforeTeardown = controller?.isSettled == true
                cancelled.append(payload)
            })
        controller = coordinator.open(payload("a"), owner: "clevertap")
        let c = try #require(controller)
        coordinator.accept(c, kind: .modal, surfaceKind: "nudge")

        try await waitUntil { !cancelled.isEmpty }

        #expect(settledBeforeTeardown)
        #expect(cancelled.map(\.presentationId) == [c.id])
        #expect(c.dropExtras == ["surface_kind": "nudge"])
    }

    @Test("SR60 — the window counts from the due time")
    func acceptanceWindowAddsDueDelay() async throws {
        let coordinator = makeCoordinator(acceptance: 0.02)
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal, dueDelay: 0.5)

        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(!controller.isSettled)

        try await waitUntil { controller.isSettled }
        #expect(controller.presentation.outcome.settledValue?.reasonValue == "timeout")
    }

    @Test("G7 — a timely impression disarms the acceptance watchdog")
    func acceptanceWatchdogDisarms() async throws {
        let coordinator = makeCoordinator(acceptance: 0.02)
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)
        coordinator.handle(.impressed, payload: controller.trigger)

        try await Task.sleep(nanoseconds: 120_000_000)

        #expect(!controller.isSettled)
    }

    @Test("G7 — inline arms no acceptance watchdog")
    func inlineIsNeverTimedOut() async throws {
        let coordinator = makeCoordinator(acceptance: 0.02)
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .inline)

        try await Task.sleep(nanoseconds: 120_000_000)

        // Legitimately pending until the user scrolls to its slot — possibly
        // never. Its hold still went back at acceptance.
        #expect(!controller.isSettled)
    }

    @Test("G7 — a watchdog never outlives its presentation")
    func watchdogDoesNotOutliveTheOutcome() async throws {
        let coordinator = makeCoordinator(acceptance: 0.02)
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)
        controller.markDisplaying()
        controller.settle(.dismissed(reason: .userClose, completed: false))

        try await Task.sleep(nanoseconds: 120_000_000)

        #expect(controller.presentation.outcome.settledValue?.reasonValue == "user_close")
    }

    // MARK: - G7, the anchor watchdog

    @Test("G7 — a displaying experience whose anchor never lays out settles dismissed(auto_timeout)")
    func anchorWatchdogFiresWhileDisplaying() async throws {
        var cancelled: [String] = []
        let coordinator = makeCoordinator(
            anchor: 0.02, onCancelSurface: { cancelled.append($0.cepCampaignId) })
        let controller = coordinator.open(payload("g"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)
        coordinator.awaitAnchor(controller.trigger)
        controller.markDisplaying()

        try await waitUntil { controller.isSettled }

        #expect(controller.presentation.outcome.settledValue
            == .dismissed(reason: .autoTimeout, completed: false))
        // It settles first and tears the surface down second, so the teardown's
        // own `dismissed` cannot overwrite the watchdog's reason.
        #expect(cancelled == ["g"])
    }

    @Test("G7 — an anchor that never lays out and never displayed drops anchor_not_registered")
    func anchorWatchdogFiresWhilePending() async throws {
        let coordinator = makeCoordinator(anchor: 0.02)
        let controller = coordinator.open(payload("g"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)
        coordinator.awaitAnchor(controller.trigger)

        try await waitUntil { controller.isSettled }

        #expect(controller.presentation.outcome.settledValue?.reasonValue
            == DropReason.anchorNotRegistered.value)
        #expect(controller.isHoldReleased)
    }

    @Test("G7 — anchorResolved disarms the anchor watchdog")
    func anchorWatchdogDisarms() async throws {
        let coordinator = makeCoordinator(anchor: 0.02)
        let controller = coordinator.open(payload("g"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)
        coordinator.awaitAnchor(controller.trigger)

        coordinator.anchorResolved(controller.trigger)
        try await Task.sleep(nanoseconds: 120_000_000)

        #expect(!controller.isSettled)
    }

    @Test("G7 — an experience that owes no anchor arms no anchor watchdog")
    func anchorWatchdogNotArmedByDefault() async throws {
        let coordinator = makeCoordinator(anchor: 0.02)
        let controller = coordinator.open(payload("n"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)

        try await Task.sleep(nanoseconds: 120_000_000)

        #expect(!controller.isSettled)
    }

    // MARK: - Normalisation

    @Test("a click before the impression promotes rather than raising")
    func clickBeforeImpressionPromotes() {
        let coordinator = makeCoordinator()
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)
        var signals: [PresentationSignal] = []
        _ = controller.presentation.onSignal { signals.append($0) }

        // Reached from a gesture handler, on the host app's frame: asserting
        // here would break someone else's app for a stats blip.
        coordinator.handle(.clicked(elementID: "cta"), payload: controller.trigger)

        #expect(controller.state == .displaying)
        #expect(signals == [.displayed, .clicked(elementId: "cta")])
    }

    @Test("a dismissal before the impression settles dropped, not dismissed")
    func dismissBeforeImpressionDrops() {
        let coordinator = makeCoordinator()
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)

        coordinator.handle(.dismissed(reason: .userClose), payload: controller.trigger)

        // `dismissed` would tell the CEP an impression happened that never did.
        #expect(controller.presentation.outcome.settledValue?.kind == "dropped")
        #expect(controller.presentation.outcome.settledValue?.reasonValue
            == DropReason.cancelled.value)
    }

    @Test("a supersede before the impression keeps its own reason")
    func supersedeBeforeImpressionStaysSuperseded() {
        let coordinator = makeCoordinator()
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)

        coordinator.handle(.dismissed(reason: .superseded), payload: controller.trigger)

        #expect(controller.presentation.outcome.settledValue?.reasonValue
            == DropReason.superseded.value)
    }

    @Test("drop carries a reason the lifecycle channel has no word for")
    func dropCarriesItsOwnReason() {
        let coordinator = makeCoordinator()
        let controller = coordinator.open(payload("g"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)

        coordinator.drop(controller.trigger, reason: .anchorNotRegistered, detail: "no anchor")

        #expect(controller.presentation.outcome.settledValue
            == .dropped(reason: .anchorNotRegistered, detail: "no anchor"))
    }

    // MARK: - Plugin detach (G6)

    /// G4 and G6 together: the plugin's experience leaves the screen first, and only then does
    /// its outcome resolve. The surface is told why it is going, so a nudge can report the same
    /// reason to Digia that the CEP gets.
    @Test("detach takes a shown presentation off the screen before it settles dismissed")
    func detachTearsDownBeforeSettling() {
        var coordinator: PresentationCoordinator!
        var settledAtTeardown: Bool?
        var reasonAtTeardown: DismissReason?
        var cancelled: [String] = []
        coordinator = makeCoordinator(onCancelSurface: { payload in
            cancelled.append(payload.cepCampaignId)
            settledAtTeardown = coordinator.ownerOf(payload)?.isSettled
            reasonAtTeardown = coordinator.endReason(of: payload)
            // The surface closes the way a cancelled nudge does, and reports what it was told.
            coordinator.handle(
                .dismissed(reason: reasonAtTeardown ?? .cancelled), payload: payload)
        })
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)
        coordinator.handle(.impressed, payload: controller.trigger)

        coordinator.detach(owner: "clevertap")

        #expect(cancelled == ["a"])
        #expect(settledAtTeardown == false)
        #expect(reasonAtTeardown == .pluginDetached)
        #expect(controller.presentation.outcome.settledValue
            == .dismissed(reason: .pluginDetached, completed: false))
    }

    /// A presentation that never displayed is a drop, whatever the teardown says it ended as.
    @Test("detach drops a presentation that never displayed even if its teardown reports a dismissal")
    func detachDropsAnUndisplayedPresentation() {
        var coordinator: PresentationCoordinator!
        coordinator = makeCoordinator(onCancelSurface: { payload in
            coordinator.handle(.dismissed(reason: .cancelled), payload: payload)
        })
        let controller = coordinator.open(payload("a"), owner: "clevertap")
        coordinator.accept(controller, kind: .modal)

        coordinator.detach(owner: "clevertap")

        #expect(controller.presentation.outcome.settledValue
            == .dropped(reason: .pluginDetached, detail: nil))
    }

    @Test("detach leaves another owner's presentation alone")
    func detachLeavesOtherOwnersAlone() {
        var cancelled: [String] = []
        let coordinator = makeCoordinator(onCancelSurface: { cancelled.append($0.cepCampaignId) })
        let mine = coordinator.open(payload("mine"), owner: "clevertap")
        let other = coordinator.open(payload("other"), owner: "digia")
        coordinator.accept(mine, kind: .modal)
        coordinator.accept(other, kind: .modal)

        coordinator.detach(owner: "clevertap")

        #expect(cancelled == ["mine"])
        #expect(mine.isSettled)
        #expect(!other.isSettled)
    }
}
