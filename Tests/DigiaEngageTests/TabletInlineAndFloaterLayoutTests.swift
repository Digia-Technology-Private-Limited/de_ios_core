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

    // Fails if `largeScreenMinShortestSide` or the `min` in `isLargeScreen(windowSize:)` changes: the
    // card would be capped one side of 600pt too early or too late, in either orientation.
    @Test("the cap starts at 600pt on the window's shortest side")
    func inlineCapStartsAtBreakpoint() {
        func cap(_ size: CGSize) -> CGFloat {
            inlineCanvasMaxWidth(
                designFrame: 360, horizontalMargin: 0, largeScreen: isLargeScreen(windowSize: size))
        }
        #expect(cap(CGSize(width: 599, height: 1200)) == .infinity)
        #expect(abs(cap(CGSize(width: 600, height: 1200)) - 414) < 0.001)
        // Landscape: it is the short side that counts, not the wide one.
        #expect(cap(CGSize(width: 1200, height: 599)) == .infinity)
        #expect(abs(cap(CGSize(width: 1200, height: 600)) - 414) < 0.001)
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

    // MARK: - floaterStoryWindowSafeInsets (pins floater_story_overlay_view.swift)

    private let deviceSafe = EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0)
    private let tabletScreen = CGSize(width: 1024, height: 768)

    // Fails if the bar inset is not applied to `bottom`: the window would sit on the host's tab bar.
    // Fails if another edge is replaced: the window would lose its top or side clearance.
    @Test("a bar taller than the safe area raises only the bottom inset")
    func barRaisesBottomOnly() {
        let result = floaterStoryWindowSafeInsets(
            safe: deviceSafe, screenSize: tabletScreen, hostBottomBarInset: 83)
        #expect(result.bottom == 83)
        #expect(result.top == 24)
        #expect(result.leading == 0)
        #expect(result.trailing == 0)
    }

    // Fails if `> safe.bottom` becomes `>=` or is dropped: the window would be nudged by a bar that
    // reaches no higher than the home indicator, or lowered below the device's own inset.
    @Test("a bar no taller than the safe area changes nothing")
    func lowBarIsIgnored() {
        for bar: CGFloat in [0, 10, 20] {
            let result = floaterStoryWindowSafeInsets(
                safe: deviceSafe, screenSize: tabletScreen, hostBottomBarInset: bar)
            #expect(result.bottom == 20)
        }
    }

    // Fails if `<= screenSize.height / 2` is changed: a bar read as filling the screen (a host that
    // puts something tall at the bottom) would push the window off, or a legitimate one be dropped.
    @Test("a bar up to half the screen height is trusted, above it is ignored")
    func tallBarIsBounded() {
        let half = floaterStoryWindowSafeInsets(
            safe: deviceSafe, screenSize: tabletScreen, hostBottomBarInset: 384)
        #expect(half.bottom == 384)
        let over = floaterStoryWindowSafeInsets(
            safe: deviceSafe, screenSize: tabletScreen, hostBottomBarInset: 385)
        #expect(over.bottom == 20)
    }

    // MARK: - floaterStoryWindowWidth (pins large_screen.swift floaterStoryWindowWidth)

    // Fails if `guard largeScreen` is dropped or the 1.4 factor leaks into the phone branch: phones change.
    @Test("a phone keeps the authored fraction of the screen width")
    func phoneFloaterWidthUnchanged() {
        let width = floaterStoryWindowWidth(
            screenWidth: 390, widthFraction: 0.5, designWidth: 360, largeScreen: false)
        #expect(abs(width - 195) < 0.001)
    }

    // Fails if `floaterStoryLargeScreenUpscale` changes: the tablet window stops being 1.4x the design width.
    @Test("a large screen takes the fraction of 1.4x the design width")
    func largeScreenFloaterUsesUpscaledDesignWidth() {
        let width = floaterStoryWindowWidth(
            screenWidth: 1024, widthFraction: 0.5, designWidth: 360, largeScreen: true)
        #expect(abs(width - 360 * 1.4 * 0.5) < 0.001)
    }

    // Fails if `min(screenWidth, ...)` is dropped: a narrow large window would get a floater wider than itself.
    @Test("the grown design width never exceeds the screen")
    func largeScreenFloaterStaysInsideScreen() {
        let width = floaterStoryWindowWidth(
            screenWidth: 400, widthFraction: 1, designWidth: 360, largeScreen: true)
        #expect(abs(width - 400) < 0.001)
    }

    // Fails if `designWidth > 0` is dropped: the window would collapse to zero width.
    @Test("a missing design width keeps the screen-width fraction")
    func missingDesignWidthFallsBack() {
        let width = floaterStoryWindowWidth(
            screenWidth: 1024, widthFraction: 0.5, designWidth: 0, largeScreen: true)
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
