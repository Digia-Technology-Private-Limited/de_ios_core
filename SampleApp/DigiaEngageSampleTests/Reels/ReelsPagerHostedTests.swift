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

    // Fails if the reel a drag started on keeps playing until the pager rests (its play gate follows the settled page only):
    // a person would hear a reel that is no longer on screen (R47, found on Android on a real phone).
    @Test("past half a page the reel the drag started on goes quiet at once, and the new reel plays only once the pager rests")
    func startingReelPausesWhenItLeavesTheScreen() async throws {
        let rig = try ReelsHostedRig(count: 3, recordsPage: true)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        try #require(await rig.wait { rig.player(1) != nil }, "reel 1's player is held as the neighbour")
        let h = rig.size.height

        let finger = try TouchSynthesizer.Finger(window: rig.window, start: CGPoint(x: rig.size.width / 2, y: h * 0.8))
        for step in 1 ... 10 { try finger.move(to: CGPoint(x: rig.size.width / 2, y: h * (0.8 - 0.07 * CGFloat(step)))) }
        // The finger is down at 0.7 of a page: the pager is moving and reel 1 is the page nearest the centre.
        try #require(rig.pagerIsMoving && (rig.pagerOffset ?? 0) > h * 0.6, "the pager is past half, finger still down")
        #expect(await rig.wait(2) { rig.player(0)?.isPlaying == false }, "reel 0 is no longer on screen: it must not play")
        #expect(rig.player(1)?.isPlaying != true, "reel 1 plays only once the pager settles on it")

        try finger.release()
        try #require(await rig.wait { rig.pagerOffset.map { abs($0 - h) < 1 } ?? false }, "rests on reel 1")
        #expect(await rig.wait { rig.player(1)?.isPlaying == true }, "reel 1 plays after the settle")
        #expect(rig.player(0)?.isPlaying != true, "reel 0 stays quiet")
    }

    // Fails if a drag that springs back stops the reel: the page nearest the centre only changes past half.
    @Test("a drag of less than half a page that springs back never stops the reel")
    func smallDragKeepsPlaying() async throws {
        let rig = try ReelsHostedRig(count: 3, recordsPage: true)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let h = rig.size.height

        let finger = try TouchSynthesizer.Finger(window: rig.window, start: CGPoint(x: rig.size.width / 2, y: h * 0.8))
        // Slow moves: the release has no velocity, or a flick would page on a small drag.
        for step in 1 ... 6 {
            try finger.move(to: CGPoint(x: rig.size.width / 2, y: h * (0.8 - 0.05 * CGFloat(step))))
            await rig.pause(0.12)
        }
        try #require(rig.pagerIsMoving && (rig.pagerOffset ?? 0) > h * 0.2 && (rig.pagerOffset ?? 0) < h * 0.4, "a third of a page")
        await rig.pause(0.3)
        #expect(rig.player(0)?.isPlaying == true, "reel 0 still plays under a small drag")
        try finger.release()
        try #require(await rig.wait { rig.pagerOffset.map { abs($0) < 1 } ?? false }, "springs back to reel 0 (offset \(rig.pagerOffset ?? -1), h \(h))")
        await rig.pause(0.3)
        #expect(rig.player(0)?.isPlaying == true, "reel 0 plays on after the spring back")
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

    // Fails if the anchor flips at exactly half a page (`ReelsPagerViewController.anchor`, no hysteresis): a finger resting near
    // the middle would make the reel play and pause at the frame rate, and a person would hear it stutter (D16i-r2-02).
    @Test("a finger hovering around the middle of a page does not start and stop the reel; a clear crossing silences it")
    func midpointHoverDoesNotChatter() async throws {
        let rig = try ReelsHostedRig(count: 3, recordsPage: true)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        try #require(await rig.wait { rig.player(1) != nil }, "reel 1's player is held as the neighbour")
        let h = rig.size.height
        let player = try #require(rig.player(0))
        var rateChanges = 0
        let observation = player.avPlayer.observe(\.rate, options: [.new]) { _, _ in rateChanges += 1 }
        defer { observation.invalidate() }

        let x = rig.size.width / 2
        let finger = try TouchSynthesizer.Finger(window: rig.window, start: CGPoint(x: x, y: h * 0.9))
        // Up to 0.45 of a page, then back and forth across the middle by 0.03 of a page either way.
        for step in 1 ... 9 { try finger.move(to: CGPoint(x: x, y: h * (0.9 - 0.05 * CGFloat(step)))) }
        await rig.pause(0.3)
        rateChanges = 0
        for round in 0 ..< 20 {
            try finger.move(to: CGPoint(x: x, y: h * (0.9 - (round.isMultiple(of: 2) ? 0.53 : 0.47))))
            await rig.pause(0.03)
        }
        try #require((rig.pagerOffset ?? 0) > h * 0.4 && (rig.pagerOffset ?? 0) < h * 0.6, "the finger is around half a page")
        #expect(rateChanges == 0, "the reel did not play and pause \(rateChanges) times around the middle")
        #expect(player.isPlaying, "reel 0 plays on under the hovering finger")

        for step in 1 ... 5 { try finger.move(to: CGPoint(x: x, y: h * (0.9 - 0.53 - 0.04 * CGFloat(step)))) }
        try #require((rig.pagerOffset ?? 0) > h * 0.65, "clearly past half")
        #expect(await rig.wait(2) { player.isPlaying == false }, "reel 0 goes quiet once the pager is clearly past half")
        try finger.release()
    }
}
}
