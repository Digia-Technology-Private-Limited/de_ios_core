import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// The authored seek bar (`digia/seekBar`, D21 / R21-I1b) in a real full-screen reels player: where it is drawn, where it takes
/// touches, and that the bar of a campaign without the element is today's 28 pt strip.
@Suite("Reels authored seek bar", .serialized, .tags(.component, .media))
@MainActor
struct AuthoredSeekBarTests {
    private static let magenta = (r: 255, g: 0, b: 255)

    /// A 4-unit magenta line, thumb off, in the rect `x 0.05, y 0.8, width 0.9, height 0.05` (35 pt tall on a 393 pt screen:
    /// the touch box grows to 44).
    private static var moved: CampaignCanvasSeekBar {
        var bar = CampaignCanvasSeekBar()
        bar.rect = ChromeFractions(x: 0.05, y: 0.8, width: 0.9, height: 0.05)
        bar.barHeight = 4
        bar.trackColor = .literal("#FF00FF")
        bar.thumbSize = 0
        return bar
    }

    private func rig(seekBar: CampaignCanvasSeekBar?, showSeekBar: Bool = true) throws -> ReelsHostedRig {
        var config = ReelsPlayerConfig()
        config.showSeekBar = showSeekBar
        config.seekBar = seekBar
        return try ReelsHostedRig(config: config)
    }

    private func barFrame(_ rig: ReelsHostedRig) -> CGRect? {
        rig.accessibleElements().first { $0.accessibilityLabel == "Video progress" }
            .map { rig.window.convert($0.accessibilityFrame, from: rig.window.screen.coordinateSpace) }
    }

    // Fails if the authored bar is not placed by the resolver's rule (`ReelsVideoPage.authoredSeekBar`): left and length from x
    // and width, bottom edge anchored to the safe box's bottom by `(1 - y - height)` of the canvas, touch box at least 44 pt tall,
    // grown upward; or if the line is not at the bottom of the box (`ReelsSeekBar.authoredBar`'s bottom alignment).
    @Test("an authored bar is drawn and hit at its rect: the touch box is 44 pt tall and the line is at the bottom of it")
    func movedBarPlacedAtItsRect() async throws {
        let rig = try rig(seekBar: Self.moved)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let frame = try #require(barFrame(rig))
        let inset = rig.insets, size = rig.size
        let box = CGSize(width: size.width - inset.left - inset.right, height: size.height - inset.top - inset.bottom)
        let scale = box.width / 360
        let wantBottom = inset.top + box.height - (1 - 0.8 - 0.05) * 640 * scale
        #expect(abs(frame.minX - (inset.left + 0.05 * box.width)) < 1.5 && abs(frame.width - 0.9 * box.width) < 1.5, "left and length: \(frame)")
        #expect(abs(frame.maxY - wantBottom) < 1.5, "the bottom edge: \(frame.maxY) vs \(wantBottom)")
        #expect(abs(frame.height - 44) < 1.5, "the rect is 35 pt: the target grew to 44: \(frame.height)")

        let image = rig.snapshot()
        let x = frame.midX
        let line = ReelsPageLayoutTests.pixel(image, at: CGPoint(x: x, y: frame.maxY - 1.5))
        let above = ReelsPageLayoutTests.pixel(image, at: CGPoint(x: x, y: frame.maxY - 4 * scale - 6))
        #expect((line.r, line.g, line.b) == Self.magenta, "the line sits at the bottom of the box: \(line)")
        #expect((above.r, above.g, above.b) != Self.magenta, "and nothing of it above its thickness: \(above)")
    }

    // Fails if the line is drawn at the bottom of the shifted touch box instead of the bottom of the RECT (rule 4, the table's
    // `bar-top-edge`: rect y 0..10 pt, touch 0..44): the line would be 34 pt too low (`ReelsSeekBar.authoredLift`).
    @Test("a bar at the top edge keeps its line at the bottom of the rect, not of the 44 pt touch box")
    func topEdgeLineStaysAtTheRect() async throws {
        // A canvas taller than the box (as on a tablet) puts the rect past the top edge: the resolver shifts it in, to y 0..10 pt.
        let scale = UIScreen.main.bounds.width / 360
        var bar = Self.moved
        bar.canvasSize = CGSize(width: 360, height: 1_600)
        bar.rect = ChromeFractions(x: 0.05, y: 0, width: 0.9, height: 10 / (1_600 * scale))
        let rig = try rig(seekBar: bar)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let frame = try #require(barFrame(rig))
        #expect(abs(frame.minY - rig.insets.top) < 1.5 && abs(frame.height - 44) < 1.5, "the touch box is shifted down to the top: \(frame)")
        let image = rig.snapshot()
        let line = ReelsPageLayoutTests.pixel(image, at: CGPoint(x: frame.midX, y: frame.minY + 8))
        let low = ReelsPageLayoutTests.pixel(image, at: CGPoint(x: frame.midX, y: frame.maxY - 1.5))
        #expect((line.r, line.g, line.b) == Self.magenta, "the line is in the rect's 6..10 pt: \(line)")
        #expect((low.r, low.g, low.b) != Self.magenta, "and not at the bottom of the touch box: \(low)")
    }

    // Fails if a chrome with no `digia/seekBar` stops drawing today's strip: 28 pt tall, full width, on the bottom safe edge
    // (`ReelsVideoPage.seekBar`'s legacy branch).
    @Test("without the element the bar is the legacy 28 pt strip on the bottom safe edge")
    func absentElementIsTheLegacyStrip() async throws {
        let rig = try rig(seekBar: nil)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let frame = try #require(barFrame(rig))
        #expect(abs(frame.height - reelsSeekBarTouchHeight) < 1 && reelsSeekBarTouchHeight == 28)
        #expect(abs(frame.maxY - (rig.size.height - rig.insets.bottom)) < 1.5 && abs(frame.width - rig.size.width) < 1.5, "\(frame)")
    }

    // Fails if `showSeekBar: false` stops hiding an authored bar (`seekBarVisible`'s campaign term applying to the authored branch).
    @Test("showSeekBar false draws no bar even when the element is there")
    func campaignOffHidesTheAuthoredBar() async throws {
        let rig = try rig(seekBar: Self.moved, showSeekBar: false)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        await rig.pause(0.5)
        #expect(barFrame(rig) == nil)
    }

    // Fails if the authored bar's touch box is not grown upward (a finger 5 pt above the 35 pt rect's top still drags it), or the
    // drag does not seek, hold the reel and keep the pager still (the bar consumes the whole gesture, like the legacy one).
    @Test("a drag that starts above the line, inside the 44 pt target, seeks and never moves the pager")
    func dragOnTheAuthoredBarSeeks() async throws {
        let rig = try rig(seekBar: Self.moved)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())
        let duration = try #require(player.durationMs)
        let frame = try #require(barFrame(rig))
        let y = frame.minY + 4 // 40 pt above the line, 5 pt above the 35 pt rect: only the grown target holds it

        let finger = try TouchSynthesizer.Finger(window: rig.window, start: CGPoint(x: frame.minX + frame.width * 0.2, y: y))
        for step in 1 ... 8 {
            try finger.move(to: CGPoint(x: frame.minX + frame.width * (0.2 + 0.05 * CGFloat(step)), y: y - CGFloat(step) * 25))
            await rig.pause(0.12)
        }
        #expect(!player.isPlaying, "the reel is held while the finger drags")
        let expected = Double(duration) * 0.6
        #expect(abs(Double(player.positionMs) - expected) < Double(duration) * 0.08, "the playhead follows the finger: \(player.positionMs)/\(duration)")
        try finger.release()
        #expect(await rig.wait { player.isPlaying }, "it plays again after the drag")
        #expect(rig.pagerOffset == 0, "and the pager never moved")
    }
}
}
