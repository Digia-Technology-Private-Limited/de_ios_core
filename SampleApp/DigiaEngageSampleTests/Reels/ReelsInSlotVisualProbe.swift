import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

extension HostedUITests {
/// A MEASUREMENT HARNESS for the `inSlot` reels player (reels plan R41, manual visual check), not a regression test: skipped
/// unless `DIGIA_REELS_INSLOT_OUT=<folder>` is in the test runner's environment
/// (`TEST_RUNNER_DIGIA_REELS_INSLOT_OUT=... xcodebuild test -only-testing:DigiaEngageSampleTests/HostedUITests/ReelsInSlotVisualProbe ...`).
/// It shows the slot (with posters and an overlay) in a SwiftUI `ScrollView` on the visible simulator, and writes PNGs of the
/// screen after each step: the slot playing, a swipe up in the slot (reel 2), a tap (the sound indicator), the page scrolled
/// past the slot at the last reel, and the page scrolled back at the first reel.
@Suite("Reels inSlot visual probe", .serialized, .tags(.component, .media))
@MainActor
struct ReelsInSlotVisualProbe {
    private nonisolated static let out = ProcessInfo.processInfo.environment["DIGIA_REELS_INSLOT_OUT"]

    @Test("the inSlot player in a scrolling page", .enabled(if: ReelsInSlotVisualProbe.out != nil))
    func probe() async throws {
        let folder = try #require(Self.out)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let rig = try await ReelsInlineHostedRig(
            style: "inSlot", poster: true, host: .swiftUIScroll, overlay: try ReelsHostedRig.overlayWithDismissButton())
        defer { rig.tearDown() }
        _ = try rig.deliver()
        try await rig.wait("reel 1 plays", timeout: 15) { (rig.player(0)?.positionMs ?? 0) > 1_500 }
        func shot(_ name: String) {
            TouchSynthesizer.drainRunLoop(for: 0.4)
            rig.snapshot(to: folder + "/inslot-\(name).png")
        }
        func views<T: UIView>(_ type: T.Type, in root: UIView) -> [T] {
            var found: [T] = []
            if let match = root as? T { found.append(match) }
            for subview in root.subviews { found += views(type, in: subview) }
            return found
        }
        let pager = try #require(views(ReelsPagerCollectionView.self, in: rig.window).first)
        let scroll = try #require(views(UIScrollView.self, in: rig.window).first { !($0 is UICollectionView) && $0.contentSize.height > 1500 })
        func centre() -> CGPoint {
            let frame = pager.convert(pager.bounds, to: rig.window)
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        func drag(_ dy: CGFloat) throws {
            try TouchSynthesizer.drag(from: centre(), by: CGVector(dx: 0, dy: dy), in: rig.window, duration: 0.3, hold: 0.25)
        }
        // Bring the whole slot into view: its overlay and seek bar are at its bottom.
        scroll.setContentOffset(CGPoint(x: 0, y: 330), animated: false)
        try await rig.harness.settle(0.6)
        shot("1-playing-reel1")
        try drag(-300)
        try await rig.wait("reel 2 plays", timeout: 10) { (rig.player(1)?.positionMs ?? 0) > 800 }
        shot("2-swiped-to-reel2")
        try TouchSynthesizer.tap(at: centre(), in: rig.window)
        shot("3-tap-sound-on")
        try drag(-300)
        try await rig.wait("reel 3 rests", timeout: 10) { abs(pager.contentOffset.y - (pager.contentSize.height - pager.bounds.height)) < 1 }
        shot("4-last-reel")
        try drag(-250)
        shot("5-page-scrolled-past-at-last-reel")
        scroll.setContentOffset(CGPoint(x: 0, y: 330), animated: false)
        try await rig.harness.settle(0.5)
        try drag(300)
        try drag(300)
        try await rig.wait("reel 1 rests", timeout: 10) { pager.contentOffset.y < 1 }
        try drag(250)
        shot("6-page-scrolled-back-at-first-reel")
        print("[REELS-INSLOT] done; host offset \(scroll.contentOffset.y); player open: \(rig.surface.player != nil)")
    }
}
}
