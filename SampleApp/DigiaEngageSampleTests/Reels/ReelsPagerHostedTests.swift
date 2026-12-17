import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// The pager under real swipes (reels plan I5, S2 / P0-06, review P3i-r1-01, reviewer test R-1): the pages for the settled
/// reel and its neighbours exist BEFORE a drag, so a swipe opens nothing and rebuilds nothing while the pager moves, and
/// the page that comes in keeps the very `AVPlayerLayer` it had at rest.
@Suite("Reels pager swipes", .serialized, .tags(.component, .media))
@MainActor
struct ReelsPagerHostedTests {
    private func swipe(_ rig: ReelsHostedRig, up: Bool) throws {
        try TouchSynthesizer.drag(
            from: CGPoint(x: rig.size.width / 2, y: rig.size.height * (up ? 0.7 : 0.3)),
            by: CGVector(dx: 0, dy: (up ? -1 : 1) * rig.size.height * 0.5), in: rig.window, duration: 0.3)
    }

    // Fails if a neighbour's page is built only when the finger first drags it into view: its video would then open, attach
    // its layer and draw its first frame while the pager moves (the first forward swipe onto every new reel), or the layer it
    // had at rest would be another object after the swipe.
    @Test("every reel's page and layer exist before the swipe to it, and no first frame fires while the pager moves")
    func pagesExistBeforeTheDrag() async throws {
        let rig = try ReelsHostedRig(count: 6, recordsPage: true)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let h = rig.size.height

        for page in 1 ... 4 {
            // The neighbour holds its player once the reel on screen has drawn: its page must be up with a layer by now.
            let ready = await rig.wait { rig.layer(of: page) != nil }
            try #require(ready, "reel \(page)'s page exists before the drag toward it")
            // The S2 protocol: the neighbour has had the time to draw, and the plan has settled, before the next swipe.
            try #require(await rig.wait { rig.pageEvents.contains { $0.page == page && $0.shown } }, "reel \(page) drew at rest")
            await rig.pause(0.8)
            let before = try #require(rig.layer(of: page))
            let eventsBefore = rig.pageEvents.count

            try swipe(rig, up: true)
            try #require(await rig.wait { rig.pagerOffset.map { abs($0 - CGFloat(page) * h) < 1 } ?? false }, "rests on reel \(page)")
            #expect(rig.layer(of: page) === before, "reel \(page) kept its layer through the swipe")
            let moved = rig.pageEvents[eventsBefore...].filter(\.moving)
            #expect(moved.isEmpty, "no first frame fired while the pager moved to \(page): \(moved)")
            try #require(await rig.wait { rig.pageEvents.contains { $0.page == page && $0.shown } }, "reel \(page) drew")
        }

        // Back through the pages already visited: the same layers, and nothing fires while moving either.
        for page in stride(from: 3, through: 0, by: -1) {
            await rig.pause(0.8)
            let before = rig.layer(of: page)
            let eventsBefore = rig.pageEvents.count
            try swipe(rig, up: false)
            try #require(await rig.wait { rig.pagerOffset.map { abs($0 - CGFloat(page) * h) < 1 } ?? false }, "rests on reel \(page)")
            let kept = try #require(before, "reel \(page)'s layer exists before the swipe back")
            #expect(rig.layer(of: page) === kept, "reel \(page) kept its layer on the way back")
            #expect(rig.pageEvents[eventsBefore...].filter(\.moving).isEmpty, "no first frame while moving back to \(page)")
        }
    }

    // Fails if a parked neighbour's overlay is reachable by VoiceOver: it sits under the collection view at the frame of the
    // page on screen, so a double-tap there would run the next reel's actions (P3i-r2-01).
    @Test("at rest only the reel on screen has accessible overlay elements, and activating it acts for that reel")
    func parkedPagesAreHiddenFromAccessibility() async throws {
        let rig = try ReelsHostedRig(count: 3, overlay: try ReelsHostedRig.overlayWithDismissButton(), recordsPage: true, overlayOnEveryReel: true)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        try #require(await rig.wait { rig.layer(of: 1) != nil }, "reel 1 is parked")
        await rig.pause(0.8)

        // The call to action fills the bottom of the screen; the mute and close buttons of the chrome are above it.
        let buttons = rig.accessibleElements().filter {
            $0.accessibilityTraits.contains(.button) && $0.accessibilityFrame.minY > rig.size.height * 0.8
        }
        try #require(buttons.count == 1, "one button reachable at the overlay's frame, got \(buttons.count)")
        buttons[0].accessibilityActivate()
        #expect(rig.actions == [0], "activation ran reel 0's action only")
    }
}
}
