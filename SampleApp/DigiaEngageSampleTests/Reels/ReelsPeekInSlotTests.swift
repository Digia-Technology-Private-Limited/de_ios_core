import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// The swipe hint (D23) of a REAL video loop in an `inSlot` player: the slot's own pager peeks towards the next reel and comes back to the
/// same page, the host's scroll view never moves. The real player repeats the movie by itself (put 1.5 s before its end, so the test does not
/// wait the whole 12 s), the page's playhead poll reads the wrap, and the neighbour (a parked page of the slot) has its first frame.
@Suite("Reels swipe hint in a slot", .serialized, .tags(.component, .media))
@MainActor
struct ReelsPeekInSlotTests {
    private func views<T: UIView>(_ type: T.Type, in root: UIView) -> [T] {
        var found: [T] = []
        if let match = root as? T { found.append(match) }
        for subview in root.subviews { found += views(type, in: subview) }
        return found
    }

    // Fails if the slot's loop no longer asks for the hint (`ReelsLoopWatch` reading the wrap of a real video, or the slot's `playing` /
    // `nextReady` inputs), the peek moves the host's scroll view instead of (or besides) the slot's pager, or the pager does not come back
    // to the page it was on.
    @Test("a real video loop in a slot peeks the slot's pager only and comes back to the same reel")
    func videoWrapPeeksTheSlot() async throws {
        let rig = try await ReelsInlineHostedRig(style: "inSlot", count: 3, host: .swiftUIScroll)
        _ = try rig.deliver()
        defer { rig.tearDown() }
        try await rig.wait("reel 0 plays", timeout: 10) { (rig.player(0)?.positionMs ?? 0) > 800 }
        try await rig.wait("reel 1 is held as the neighbour", timeout: 10) { rig.player(1) != nil }
        let pager = try #require(views(ReelsPagerCollectionView.self, in: rig.window).first { $0.window != nil })
        let host = try #require(
            views(UIScrollView.self, in: rig.window).first { !($0 is UICollectionView) && $0.window != nil && $0.contentSize.height > 1500 })
        let hostBefore = host.contentOffset.y
        let height = pager.bounds.height
        let player = try #require(rig.player(0))
        let length = try #require(player.durationMs)
        // 1.5 s before the end: the player wraps by itself.
        player.seek(toMillis: length - 1_500)
        var peak: CGFloat = 0
        var calm = 0
        var moves = 0
        let end = Date().addingTimeInterval(8)
        while Date() < end {
            let drawn = pager.layer.presentation()?.bounds.origin.y ?? pager.contentOffset.y
            if drawn > 2 { moves += 1 }
            peak = max(peak, drawn)
            if peak > height * 0.05, abs(drawn) < 0.5 { calm += 1 } else { calm = 0 }
            if calm >= 12 { break }
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        #expect(peak > height * 0.10 && peak < height * 0.16, "the slot's pager peeked about 13 % of its page: \(peak / max(height, 1))")
        #expect(moves >= 3, "through intermediate offsets")
        #expect(abs(pager.contentOffset.y) < 0.5, "back on reel 0")
        #expect(abs(host.contentOffset.y - hostBefore) < 0.5, "the host's scroll view never moved")
        #expect(rig.surface.player == nil, "the slot never opens a full-screen player")
    }
}
}
