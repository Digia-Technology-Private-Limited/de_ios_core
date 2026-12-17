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
        let started = Date()

        var top = try #require(rig.window.rootViewController)
        while let next = top.presentedViewController { top = next }
        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        top.present(cover, animated: false)
        try await rig.harness.settle(1.0)
        cover.dismiss(animated: false)
        try await rig.wait("the reel plays again") { rig.player(0)?.isPlaying == true }
        try await rig.harness.settle(1.0)

        let slot = try #require(rig.harness.element(id: "ReelsInSlotPlayer"))
        let next = try #require(slot.accessibilityCustomActions?.first { $0.name == "Next reel" })
        _ = next.actionHandler?(next)
        try await rig.wait("reel 1 plays") { (rig.player(1)?.positionMs ?? 0) > 300 }
        let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        rig.sdk.inlineController.dismissCampaign(ReelsInlineHostedRig.slotKey)

        let viewed = try await wire(rig, "Digia Step Viewed").map { int($0, "item_index") }
        let dismissed = try await wire(rig, "Digia Step Dismissed")
        #expect(viewed == [1, 2], "one Step Viewed per reel: \(viewed)")
        #expect(dismissed.map { int($0, "item_index") } == [1, 2], "one Step Dismissed per reel")
        let first = try #require(dismissed.first.flatMap { int($0, "watch_ms") })
        #expect(first < elapsedMs - 600, "the 1 s under the cover is no watch time: \(first) of \(elapsedMs)")
    }
}
}
