import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// The `inSlot` player's height (D17) as a real host lays it out: the campaign's `canvasHeight` over `designWidth` times the
/// slot's width in a scrolling host, the host's own height when it fixes a smaller one, the old 9:16 when the campaign sets none.
@Suite("Reels inSlot height", .serialized, .tags(.component, .media))
@MainActor
struct ReelsSlotHeightTests {
    private func slotPager(_ rig: ReelsInlineHostedRig) -> ReelsPagerCollectionView? {
        func find(_ view: UIView) -> ReelsPagerCollectionView? {
            if let match = view as? ReelsPagerCollectionView, match.window != nil { return match }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(rig.window)
    }

    /// The slot's laid-out frame in the window, once the player is on screen.
    private func slotFrame(_ rig: ReelsInlineHostedRig) async throws -> CGRect {
        try await rig.wait("the slot's player is on screen") { slotPager(rig) != nil }
        try await rig.harness.settle(0.6)
        let pager = try #require(slotPager(rig))
        return pager.convert(pager.bounds, to: rig.window)
    }

    private func start(
        _ host: ReelsInlineHostedRig.Host, entry: [String: Any] = [:], metered: Bool? = false
    ) async throws -> ReelsInlineHostedRig {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", host: host, metered: metered, slotEntry: entry)
        _ = try rig.deliver()
        return rig
    }

    // Fails if the height set in the editor is not the slot's (the old 9:16 stays), or the width is not what it is scaled by.
    @Test("a slot in a scrolling host is its width times canvasHeight over designWidth",
          arguments: [(480.0, 360.0, 480.0 / 360.0), (960.0, 720.0, 960.0 / 720.0), (200.0, 360.0, 200.0 / 360.0)])
    func campaignHeight(canvasHeight: Double, designWidth: Double, ratio: Double) async throws {
        let rig = try await start(.swiftUIScroll, entry: ["canvasHeight": canvasHeight, "designWidth": designWidth])
        defer { rig.tearDown() }
        let frame = try await slotFrame(rig)
        #expect(abs(frame.height / frame.width - ratio) < 0.01, "\(frame.size): wanted \(ratio)")
    }

    // Fails if the rule with no height set changes: full width at 9:16.
    @Test("with no height set the slot keeps full width at 9:16, and a string height sets none")
    func noHeightKeepsTheOldRule() async throws {
        for entry in [[:], ["canvasHeight": "480"]] as [[String: Any]] {
            let rig = try await start(.swiftUIScroll, entry: entry)
            defer { rig.tearDown() }
            let frame = try await slotFrame(rig)
            #expect(abs(frame.height / frame.width - 16.0 / 9.0) < 0.01, "\(entry): \(frame.size)")
        }
    }

    // Fails if the campaign's height overflows a host that fixes a smaller one (Android's A11-r1-03): the seek bar and the
    // overlay would be cut off by the host's clip, and the SDK's mute would sit outside it.
    @Test("a host that fixes a smaller height caps the campaign's, and the player's own chrome stays inside it")
    func boundedHostCaps() async throws {
        // `twoSlots` fixes each slot at 300 pt; the campaign wants 800 at 360 wide: about 2.2 times the width.
        let rig = try await start(.twoSlots, entry: ["canvasHeight": 800, "designWidth": 360])
        defer { rig.tearDown() }
        let frame = try await slotFrame(rig)
        #expect(abs(frame.height - 300) < 1, "capped at the host's 300 pt: \(frame.size)")
        try await rig.wait("the SDK's mute shows") { rig.harness.element(text: "Unmute reels") != nil }
        let mute = try #require(rig.harness.element(text: "Unmute reels"))
        let muteFrame = rig.window.convert(mute.accessibilityFrame, from: rig.window.screen.coordinateSpace)
        #expect(frame.insetBy(dx: -1, dy: -1).contains(muteFrame), "the SDK's mute is inside the clamped slot")
    }

    // Fails if the old 9:16 cap survives a set height: a short host cap is lifted by a taller campaign height only up to what
    // is offered, but a scrolling host (nothing offered) would still stop at 9:16.
    @Test("a campaign taller than 9:16 is taller than 9:16 in a scrolling host")
    func tallerThanTheOldCap() async throws {
        let rig = try await start(.swiftUIScroll, entry: ["canvasHeight": 800, "designWidth": 360])
        defer { rig.tearDown() }
        let frame = try await slotFrame(rig)
        #expect(frame.height / frame.width > 2.0, "800 over 360 is 2.22 times the width: \(frame.size)")
    }
    // The way React Native's `DigiaSlotUIView` measures a slot (rn/core/ios/DigiaSlotViewManager.swift): a hosting controller with
    // `sizingOptions = .intrinsicContentSize`, pinned at the leading, trailing and top edges with no bottom, whose intrinsic height
    // is reported to JS. The host offers no height, so the slot must report the campaign's, at the width the RN view has.
    @Test("a slot measured the React Native way reports the campaign's height at the host's width")
    func reactNativeMeasure() async throws {
        guard #available(iOS 16, *) else { return }
        let rig = try await start(.swiftUIScroll, entry: ["canvasHeight": 480, "designWidth": 360])
        defer { rig.tearDown() }
        _ = try await slotFrame(rig)
        let controller = UIHostingController(rootView: DigiaSlot(ReelsInlineHostedRig.slotKey))
        controller.sizingOptions = .intrinsicContentSize
        if #available(iOS 16.4, *) { controller.safeAreaRegions = [] }
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 330, height: 10))
        let root = try #require(rig.window.rootViewController)
        root.addChild(controller)
        container.addSubview(controller.view)
        root.view.addSubview(container)
        controller.didMove(toParent: root)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            controller.view.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        container.layoutIfNeeded()
        try await rig.harness.settle(0.6)
        controller.view.layoutIfNeeded()
        let intrinsic = controller.view.intrinsicContentSize.height
        defer { container.removeFromSuperview() }
        // 330 wide: 330 * 480 / 360 = 440. The default width of 360 would report 480.
        #expect(abs(intrinsic - 440) < 1, "reported \(intrinsic) for a 330 pt wide slot")
    }
}
}
