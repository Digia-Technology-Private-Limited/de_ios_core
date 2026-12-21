import SwiftUI
import Testing

@testable import DigiaEngage

/// The shared chrome button (floater, PiP, reels; D21 / R21-I0): the size rule every disc obeys, and the guard that keeps the
/// story viewers on their own look.
@Suite("Chrome button", .tags(.unit, .floater))
struct ChromeButtonTests {
    // Fails if `chromeDiscRatio` (the floater pill's 0.3 padding each side: disc = 1.6 x glyph) or the 10 pt floor changes:
    // reels buttons would stop matching the floater's.
    @Test("the glyph is the disc over 1.6, never below 10 pt, and a bad disc reads as the minimum", arguments: [
        (CGFloat(32), CGFloat(20)), (CGFloat(56), CGFloat(35)), (CGFloat(8), CGFloat(10)),
        (CGFloat.nan, CGFloat(10)), (CGFloat.infinity, CGFloat(10)),
    ])
    func glyphSize(disc: CGFloat, glyph: CGFloat) {
        #expect(chromeGlyphSize(disc: disc) == glyph)
    }

    // Fails if the viewer state starts drawing the shared button by default: every story would change its look.
    @Test("a story viewer's state draws the story button; only the reels player opts in")
    func storyKeepsItsLook() {
        #expect(CanvasStoryViewerState().sharedChromeButtons == false)
    }

    // Fails if the shared canvas close/mute stops dividing its 48 pt touch by the stage scale: on a 320 pt box (scale 0.889) the
    // target would be 42.7 pt on the screen.
    @Test("the canvas button's touch side is 48 pt on the screen at any stage scale, and 48 for a scale that is no number", arguments: [
        (CGFloat(1), CGFloat(48)), (CGFloat(0.5), CGFloat(96)), (CGFloat(2), CGFloat(24)),
        (CGFloat(0), CGFloat(48)), (CGFloat.nan, CGFloat(48)), (CGFloat(-1), CGFloat(48)),
    ])
    func touchSide(scale: CGFloat, side: CGFloat) {
        #expect(CanvasStoryChromeButton.touchSide(stageScale: scale) == side)
    }
}
