import SwiftUI
@testable import DigiaEngage
import Testing

@Suite("Inline card cap and story floater placement on large screens")
struct TabletInlineAndFloaterLayoutTests {
    // MARK: - inlineCanvasMaxWidth (pins large_screen.swift inlineCanvasMaxWidth)

    // Fails if `guard largeScreen` is dropped: phones would get a finite cap and stop filling their slot.
    @Test("a phone slot is never capped")
    func phoneInlineCardIsUnbounded() {
        #expect(inlineCanvasMaxWidth(designFrame: 360, horizontalMargin: 16, largeScreen: false) == .infinity)
    }

    // Fails if `isWideWindow` goes back to the shortest side: a landscape phone (844 x 390) would
    // stay uncapped and its inline card would scale to the slot's full width.
    @Test("the cap starts at 600pt on the window's width, in either orientation")
    func inlineCapStartsAtWidthBreakpoint() {
        func cap(_ size: CGSize) -> CGFloat {
            inlineCanvasMaxWidth(
                designFrame: 360, horizontalMargin: 0, largeScreen: isWideWindow(windowSize: size))
        }
        #expect(cap(CGSize(width: 599, height: 1200)) == .infinity)
        #expect(abs(cap(CGSize(width: 600, height: 1200)) - 414) < 0.001)
        #expect(abs(cap(CGSize(width: 844, height: 390)) - 414) < 0.001)
        #expect(cap(CGSize(width: 390, height: 844)) == .infinity)
    }

    // Fails if the margin is not added back: the scaled card would shrink by the margin on a tablet.
    @Test("the margin is added to the 1.15x design frame, and a negative one is ignored")
    func inlineCapAddsMargin() {
        #expect(abs(inlineCanvasMaxWidth(designFrame: 360, horizontalMargin: 20, largeScreen: true) - 434) < 0.001)
        #expect(abs(inlineCanvasMaxWidth(designFrame: 360, horizontalMargin: -20, largeScreen: true) - 414) < 0.001)
    }

    // Fails if the `designFrame > 0` / `isFinite` guard is removed: the card would be capped at 0 or NaN
    // and vanish instead of filling its slot.
    @Test("a missing, non-positive or non-finite design frame stays unbounded")
    func inlineCapIgnoresBadDesignFrame() {
        for frame: CGFloat in [0, -360, .nan, .infinity] {
            #expect(inlineCanvasMaxWidth(designFrame: frame, horizontalMargin: 16, largeScreen: true) == .infinity)
        }
    }

    // MARK: - floaterStoryWindowWidth (pins large_screen.swift floaterStoryWindowWidth)

    // Fails if `guard largeScreen` is dropped or the large-screen branch leaks into the phone: phones change.
    @Test("a phone keeps the authored fraction of its shortest side")
    func phoneFloaterWidthUnchanged() {
        let width = floaterStoryWindowWidth(
            screenWidth: 390, screenHeight: 844, widthFraction: 0.5, designWidth: 360, largeScreen: false)
        #expect(abs(width - 195) < 0.001)
    }

    // Fails if the phone width goes back to the screen width: a landscape phone (844 x 390) would
    // get 422 instead of 195, the same width as in portrait.
    @Test("a landscape phone takes the fraction of its shortest side")
    func landscapePhoneFloaterWidthUsesShortestSide() {
        let width = floaterStoryWindowWidth(
            screenWidth: 844, screenHeight: 390, widthFraction: 0.5, designWidth: 360, largeScreen: false)
        #expect(abs(width - 195) < 0.001)
    }

    // Fails if an upscale is reintroduced: the tablet window stops matching Android and Flutter (1.0x).
    @Test("a large screen takes the fraction of the design width")
    func largeScreenFloaterUsesDesignWidth() {
        let width = floaterStoryWindowWidth(
            screenWidth: 1024, screenHeight: 768, widthFraction: 0.5, designWidth: 360, largeScreen: true)
        #expect(abs(width - 360 * 0.5) < 0.001)
    }

    // Fails if `min(screenWidth, ...)` is dropped: a narrow large window would get a floater wider than itself.
    @Test("the design width never exceeds the screen")
    func largeScreenFloaterStaysInsideScreen() {
        let width = floaterStoryWindowWidth(
            screenWidth: 300, screenHeight: 500, widthFraction: 1, designWidth: 360, largeScreen: true)
        #expect(abs(width - 300) < 0.001)
    }

    // Fails if `designWidth > 0` is dropped: the window would collapse to zero width.
    @Test("a missing design width takes the fraction of the screen width")
    func missingDesignWidthFallsBack() {
        let width = floaterStoryWindowWidth(
            screenWidth: 1024, screenHeight: 768, widthFraction: 0.5, designWidth: 0, largeScreen: true)
        #expect(abs(width - 512) < 0.001)
    }
}

// Fails if `windowImageURLs` stops taking `isDark` (e.g. reads the ambient trait collection again):
// a dark-mode entry would prefetch the light art, wait for it, and then pop the dark art in.
@Suite("Floater entry art prefetch")
@MainActor
struct FloaterEntryArtPrefetchTests {
    @Test("the prefetched art is the one the window draws for the given appearance")
    func prefetchFollowsTheAppearance() throws {
        let canvas = try CampaignCanvasParser().parse([
            "version": 2, "canvasWidth": 320, "canvasHeight": 200,
            "children": [[
                "kind": "widget", "id": "art",
                "rect": ["x": 0, "y": 0, "width": 1, "height": 1],
                "widget": [
                    "type": "digia/image",
                    "props": [
                        "source": [
                            "url": "https://example.invalid/light.png",
                            "darkUrl": "https://example.invalid/dark.png",
                        ]
                    ],
                ],
            ]],
        ])
        let light = FloaterStoryOrchestrator.windowImageURLs(
            canvas, context: .empty, isDark: false)
        let dark = FloaterStoryOrchestrator.windowImageURLs(canvas, context: .empty, isDark: true)
        #expect(light.map(\.absoluteString) == ["https://example.invalid/light.png"])
        #expect(dark.map(\.absoluteString) == ["https://example.invalid/dark.png"])
    }
}
