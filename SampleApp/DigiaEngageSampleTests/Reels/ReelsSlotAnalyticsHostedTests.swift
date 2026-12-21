import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// What an in-slot reels showing puts on the wire when its slot is real (reels plan I9, O48, O50): the `time_to_complete_ms`
/// clock starts when the slot is active, not when it is composed, and a host screen over the slot is idle, not the end of
/// a visit.
@Suite("Reels in-slot analytics", .serialized, .tags(.component, .media))
@MainActor
struct ReelsSlotAnalyticsHostedTests {
    private func wire(_ rig: ReelsInlineHostedRig, _ name: String) async throws -> [[String: Any]] {
        try await rig.harness.events().filter { $0["event_name"] as? String == name }
    }

    private func props(_ event: [String: Any]) -> [String: Any] { event["properties"] as? [String: Any] ?? [:] }

    private func int(_ event: [String: Any], _ key: String) -> Int? {
        let value = props(event)[key]
        return (value as? Int) ?? (value as? Int64).map(Int.init) ?? (value as? NSNumber)?.intValue
    }

    private func slotCentre(_ rig: ReelsInlineHostedRig) throws -> CGPoint {
        func find(_ view: UIView) -> ReelsPagerCollectionView? {
            if let match = view as? ReelsPagerCollectionView { return match }
            return view.subviews.lazy.compactMap(find).first
        }
        let pager = try #require(find(rig.window), "the slot's pager")
        let frame = pager.convert(pager.bounds, to: rig.window)
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    // Fails if a slot that waits for a tap (a metered link shows the poster alone) starts the `time_to_complete_ms` clock at its
    // composition (`slotShown`) or its impression instead of its first activation (`slotActive`, called by the player when the
    // slot is active): the 3 s the poster waited would be in the number. One reel, so the first frame completes the showing.
    @Test("a slot that waits for a tap starts the completion clock at the tap, not at its appearance")
    func clockStartsWhenTheSlotIsActive() async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", count: 1, metered: true)
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.harness.settle(3.0)
        try #require(try await wire(rig, "Digia Experience Completed").isEmpty, "nothing played before the tap")

        try TouchSynthesizer.tap(at: slotCentre(rig), in: rig.window)
        try await rig.wait("the reel plays") { (rig.player(0)?.positionMs ?? 0) > 300 }
        let completed = try #require(try await wire(rig, "Digia Experience Completed").first)
        let ms = try #require(int(completed, "time_to_complete_ms"))
        #expect(ms < 2_000, "from the tap, not from the 3 s before it: \(ms)")
    }

    // Fails if a host screen over the slot ends the slot's visit (the player's disappearance closing it) and its reappearance
    // starts another: the same reel plays on from its playhead, so the wire must carry ONE Step Viewed and ONE Step Dismissed
    // per reel, and the time under the cover is no watch time.
    @Test("a host screen over the slot is idle: one Step Viewed and one Step Dismissed per reel")
    func coverOverTheSlotKeepsTheVisit() async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", count: 3, host: .plain)
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.wait("reel 0 plays") { (rig.player(0)?.positionMs ?? 0) > 1_000 }

        var top = try #require(rig.window.rootViewController)
        while let next = top.presentedViewController { top = next }
        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        top.present(cover, animated: false)
        try await rig.harness.settle(3.0)
        cover.dismiss(animated: false)
        try await rig.wait("the reel plays again") { rig.player(0)?.isPlaying == true }
        try await rig.harness.settle(1.0)

        let slot = try #require(rig.harness.element(id: "ReelsInSlotPlayer"))
        let next = try #require(slot.accessibilityCustomActions?.first { $0.name == "Next reel" })
        let playheadMs = Int(rig.player(0)?.positionMs ?? 0)
        _ = next.actionHandler?(next)
        try await rig.wait("reel 1 plays") { (rig.player(1)?.positionMs ?? 0) > 300 }
        rig.sdk.inlineController.dismissCampaign(ReelsInlineHostedRig.slotKey)

        let viewed = try await wire(rig, "Digia Step Viewed").map { int($0, "item_index") }
        let dismissed = try await wire(rig, "Digia Step Dismissed")
        #expect(viewed == [1, 2], "one Step Viewed per reel: \(viewed)")
        #expect(dismissed.map { int($0, "item_index") } == [1, 2], "one Step Dismissed per reel")
        let first = try #require(dismissed.first.flatMap { int($0, "watch_ms") })
        // The reel resumed at its playhead after the cover: its watch time is about the playhead (the start-up is the difference,
        // ~0.5 s), and a counted cover would add 3 000 ms.
        #expect(abs(first - playheadMs) < 1_500, "the 3 s under the cover is no watch time: \(first) for a playhead of \(playheadMs)")
    }

    // Fails if a host that really tears the slot down (the player's state released) does not end the slot's visit
    // (`ReelsSlotState`'s teardown calling `slotTornDown`): the Step Dismissed would wait for the entry's end, and the slot's
    // return (a new player, the same reel) would be swallowed into the old visit, without a second Step Viewed.
    @Test("a slot the host removes ends its visit, and the slot back starts a new one")
    func removedSlotEndsItsVisit() async throws {
        let toggle = ReelsSlotToggle()
        let rig = try await ReelsInlineHostedRig(style: "inSlot", count: 3, host: .toggled(toggle))
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.wait("reel 0 plays") { (rig.player(0)?.positionMs ?? 0) > 1_000 }

        toggle.present = false
        try await rig.harness.settle(1.0)
        let atRemoval = try await wire(rig, "Digia Step Dismissed")
        #expect(atRemoval.count == 1, "the Step Dismissed arrives with the removal, within 1 s: \(atRemoval.count)")
        toggle.present = true
        try await rig.wait("reel 0 plays again in the new player") { (rig.player(0)?.positionMs ?? 0) > 1_000 }
        try await rig.harness.settle(0.5)
        rig.sdk.inlineController.dismissCampaign(ReelsInlineHostedRig.slotKey)

        let viewed = try await wire(rig, "Digia Step Viewed").map { int($0, "item_index") }
        let dismissed = try await wire(rig, "Digia Step Dismissed").map { int($0, "item_index") }
        #expect(viewed == [1, 1], "the same reel's second visit is a new visit: \(viewed)")
        #expect(dismissed == [1, 1], "one Step Dismissed per visit: \(dismissed)")
    }

    // Fails if the slot scrolled in does not start the completion clock at its first activation (`ReelsPlayer` keying the clock on
    // `started` instead of `active`): a non-metered slot below the fold has started since its composition, and the 3 s it
    // waited would be in the number. (Metered or not decides nothing here: `ReelsInSlotPlayer` sets `metered` after the player
    // has appeared, which would hide the break in the metered test.)
    @Test("a non-metered slot below the fold starts its completion clock when it scrolls in")
    func belowTheFoldClockStartsWhenItScrollsIn() async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", count: 1, host: .belowTheFold(2_000), metered: false)
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.harness.settle(3.0)
        try #require(try await wire(rig, "Digia Experience Completed").isEmpty, "nothing plays below the fold")

        let scroll = try #require(Self.scrollView(in: rig.window), "the host's scroll view")
        scroll.setContentOffset(CGPoint(x: 0, y: 2_000 - 200), animated: false)
        try await rig.wait("the reel plays") { (rig.player(0)?.positionMs ?? 0) > 300 }
        let completed = try #require(try await wire(rig, "Digia Experience Completed").first)
        let ms = try #require(int(completed, "time_to_complete_ms"))
        #expect(ms < 2_000, "from the scroll-in, not from the 3 s before it: \(ms)")
    }

    // The empty image link fails during composition, before the slot can play. The same settled page
    // must count when it becomes visible, without drawing a frame or counting again on a second exposure.
    @Test("a failed single reel completes only when its slot scrolls into view")
    func failedReelCompletesOnExposure() async throws {
        let rig = try await ReelsInlineHostedRig(
            style: "inSlot", count: 1, host: .belowTheFold(2_000), metered: false, imageAt: [0], imageUrl: "")
        defer { rig.tearDown() }
        let otherSlot = ReelsSlotState()
        otherSlot.exposed = true
        _ = try rig.deliver()
        try await rig.wait("the below-fold image failed") {
            rig.harness.records.contains {
                $0.campaignKey == ReelsInlineHostedRig.campaignKey
                    && $0.extras["media_kind"] == "image" && $0.extras["cause"] == "invalid_url"
            }
        }
        let scroll = try #require(Self.scrollView(in: rig.window))
        #expect(try slotCentre(rig).y > rig.window.bounds.maxY, "the composed pager is below the viewport")
        #expect(try await wire(rig, "Digia Experience Completed").isEmpty, "a below-fold failure has not been landed on")

        let exposed = CGPoint(x: 0, y: 2_000 - 200)
        scroll.setContentOffset(exposed, animated: false)
        try await rig.wait("the failed page is visible") { rig.harness.element(id: "ReelFailure") != nil }
        try await rig.harness.settle(0.5)
        #expect(otherSlot.active, "viewing the failure did not need the playback turn")
        #expect(try await wire(rig, "Digia Experience Completed").count == 1)
        #expect(try await wire(rig, "Digia Step Viewed").isEmpty)

        scroll.setContentOffset(.zero, animated: false)
        try await rig.harness.settle(0.5)
        scroll.setContentOffset(exposed, animated: false)
        try await rig.harness.settle(0.5)
        #expect(try await wire(rig, "Digia Experience Completed").count == 1)
        #expect(try await wire(rig, "Digia Step Viewed").isEmpty)
    }

    private static func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, scroll.contentSize.height > 1_000 { return scroll }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }
}
}
