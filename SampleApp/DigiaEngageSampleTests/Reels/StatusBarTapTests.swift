import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// A tap on the status bar must not move the reels player (D24-5): UIKit answers it with a scroll to the top of the one scroll view
/// that allows it (`scrollsToTop`), which for the pager is a jump to reel 1 that no swipe settled. And whatever else moves the
/// pager's offset by itself must land on the page it shows and play it, as a swipe does.
@Suite("Pager status bar tap", .serialized, .tags(.component, .media))
@MainActor
struct StatusBarTapTests {
    private func scrollViews(in view: UIView) -> [UIScrollView] {
        ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews(in:))
    }

    private func pageOnScreen(_ rig: ReelsHostedRig) -> Int? {
        guard let pager = rig.pager, pager.bounds.height > 0 else { return nil }
        return Int((pager.contentOffset.y / pager.bounds.height).rounded())
    }

    /// The tap on the status bar as UIKit makes it: it asks the scroll view's delegate, then scrolls the view to its top.
    private func tapStatusBar(_ rig: ReelsHostedRig) throws {
        let pager = try #require(rig.pager)
        guard pager.scrollsToTop, pager.delegate?.scrollViewShouldScrollToTop?(pager) ?? true else { return }
        pager.setContentOffset(CGPoint(x: 0, y: -pager.adjustedContentInset.top), animated: true)
    }

    // Fails if the pager (a scroll view of the player, in a slot's too) lets the status bar scroll it (`scrollsToTop` true is
    // UIKit's default), or the delegate agrees to it: the page would jump to reel 1 with nothing settling it. A scroll view that
    // allows it also takes the status bar tap from the host's own scroll view, which would no longer scroll to its top.
    @Test("no scroll view of the player answers a status bar tap, and the pager's delegate refuses it")
    func nothingScrollsToTop() async throws {
        let rig = try ReelsHostedRig(count: 3)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let all = scrollViews(in: rig.window)
        try #require(!all.isEmpty, "the pager is a scroll view")
        for scrollView in all {
            #expect(!scrollView.scrollsToTop, "\(type(of: scrollView)) must not scroll to top on a status bar tap")
        }
        let pager = try #require(rig.pager)
        #expect(pager.delegate?.scrollViewShouldScrollToTop?(pager) == false)

        // A scroll view a page builds later (a strip in an overlay) is turned off at the pager's next layout, parked page or not.
        let nested = UIScrollView()
        pager.superview?.addSubview(nested)
        pager.superview?.setNeedsLayout()
        pager.superview?.layoutIfNeeded()
        #expect(!nested.scrollsToTop, "a scroll view inside the player is not the status bar's either")
    }

    // Fails if a status bar tap in the middle of the reels moves the page (the pager scrolling to the first reel), or stops the reel
    // that was playing.
    @Test("a status bar tap on the last reel leaves the page and its playback alone")
    func statusBarTapChangesNothing() async throws {
        let rig = try ReelsHostedRig(count: 3, startIndex: 2)
        defer { rig.tearDown() }
        try #require(await rig.wait { (rig.player(2)?.isPlaying ?? false) && (rig.player(2)?.positionMs ?? 0) > 300 }, "reel 3 plays")
        try tapStatusBar(rig)
        await rig.pause(1.5)
        #expect(pageOnScreen(rig) == 2, "the pager stays on the reel it was on: \(String(describing: pageOnScreen(rig)))")
        #expect(rig.sessionPage == 2)
        #expect(rig.player(2)?.isPlaying == true, "and it plays on")
    }

    // Fails if a jump of the offset that no swipe made (a host or UIKit scrolling the pager to the first reel, animated or not) lands
    // on a reel that never settles: the session would stay on the reel it left, with the reel on screen neither playing nor
    // anything on it saying why. The landing page comes from the offset, and the same settle as a swipe runs.
    @Test("an animated or an instant jump of the offset settles the page it lands on and plays it")
    func programmaticJumpSettles() async throws {
        let rig = try ReelsHostedRig(count: 3, startIndex: 2)
        defer { rig.tearDown() }
        try #require(await rig.wait { (rig.player(2)?.isPlaying ?? false) && (rig.player(2)?.positionMs ?? 0) > 300 }, "reel 3 plays")
        let pager = try #require(rig.pager)

        pager.setContentOffset(.zero, animated: true)
        try #require(await rig.wait(6) { rig.sessionPage == 0 }, "the animated jump settled on reel 1")
        try #require(await rig.wait(8) { (rig.player(0)?.isPlaying ?? false) && (rig.player(0)?.positionMs ?? 0) > 300 }, "and reel 1 plays")

        pager.setContentOffset(CGPoint(x: 0, y: pager.bounds.height * 2), animated: false)
        try #require(await rig.wait(6) { rig.sessionPage == 2 }, "the instant jump settled on reel 3")
        try #require(await rig.wait(8) { (rig.player(2)?.isPlaying ?? false) && (rig.player(2)?.positionMs ?? 0) > 300 }, "and reel 3 plays")
    }
}
}
