import SwiftUI

/// The upscale a floating dialog already stops at. Bottom sheets and
/// full-screen canvases stop at the same cap on a large screen, mirroring
/// Android's `MAX_LARGE_SCREEN_UPSCALE`.
internal let maxLargeScreenUpscale: CGFloat = 1.15

/// Shortest-side breakpoint for a large screen, in points. Below it the device
/// is a phone in any orientation; at or above it, a tablet (or an unfolded
/// foldable on Android). Mirrors Material's compact-width breakpoint.
internal let largeScreenMinShortestSide: CGFloat = 600

/// Whether the window counts as a large screen: a shortest side of at least
/// 600pt. Size class plays no part — an iPhone Pro Max in landscape reports a
/// regular horizontal size class but at 430pt shortest side is still a phone,
/// and promoting it would wrongly apply the tablet sheet/full-screen path.
/// Pure so unit tests can pin it without hosting a view.
internal func isLargeScreen(shortestSide: CGFloat) -> Bool {
    guard shortestSide.isFinite else { return false }
    return shortestSide >= largeScreenMinShortestSide
}

/// `isLargeScreen` for a window size, taking its shortest side.
internal func isLargeScreen(windowSize: CGSize) -> Bool {
    isLargeScreen(shortestSide: min(windowSize.width, windowSize.height))
}

/// Whether the window is at least a tablet's width: a width of 600pt or more, in any
/// orientation. A landscape phone is not a large screen (its short side is phone-sized)
/// but its inline slot is as wide as a tablet's, so a card that scales to the slot grows
/// far past its authored size. Mirrors Android's `isWideWindow`.
internal func isWideWindow(windowSize: CGSize) -> Bool {
    isLargeScreen(shortestSide: windowSize.width)
}

/// Width of a bottom sheet in points. Phones keep the full screen width. On a
/// large screen a full-width sheet scales its canvas past the screen height,
/// so the sheet takes the dialog's width instead. Mirrors Android's
/// `nudgeSheetWidth`.
internal func nudgeSheetWidth(
    screenWidth: CGFloat,
    designWidth: CGFloat,
    largeScreen: Bool
) -> CGFloat {
    guard largeScreen else { return screenWidth }
    return min(screenWidth, max(designWidth, 1) * maxLargeScreenUpscale)
}

/// Widest an inline canvas card may be, margin included. Phones are unbounded:
/// the card fills the slot the developer sized. On a large screen a card that
/// scales to a tablet-wide slot grows several times past its authored size and
/// pushes the host's content off the page, so it stops at the dialog's cap, the
/// same 1.15 over its design frame. A missing or non-positive design frame stays
/// unbounded rather than collapsing the card. Mirrors Android's
/// `inlineCanvasMaxWidth`.
internal func inlineCanvasMaxWidth(
    designFrame: CGFloat,
    horizontalMargin: CGFloat,
    largeScreen: Bool
) -> CGFloat {
    guard largeScreen, designFrame.isFinite, designFrame > 0 else { return .infinity }
    return designFrame * maxLargeScreenUpscale + max(horizontalMargin, 0)
}

/// Width of a story floater's small window in points. The fraction is authored against
/// a portrait phone, whose width is the window's shortest side, so a phone takes it of
/// the shortest side: the same in portrait and, held in landscape, not of the much wider
/// screen. On a large screen that fraction is taken of the authored design width instead
/// (never more than the screen width), so the window stays the size the author drew on
/// a phone rather than scaling with the tablet. A missing or non-positive design width
/// takes the fraction of the screen width. Mirrors Android's `floaterStoryWidthBasePx`.
internal func floaterStoryWindowWidth(
    screenWidth: CGFloat,
    screenHeight: CGFloat,
    widthFraction: CGFloat,
    designWidth: CGFloat,
    largeScreen: Bool
) -> CGFloat {
    let shortestSide = screenHeight > 0 ? min(screenWidth, screenHeight) : screenWidth
    guard largeScreen else { return shortestSide * widthFraction }
    guard designWidth > 0 else { return screenWidth * widthFraction }
    return min(screenWidth, designWidth) * widthFraction
}

/// Scale of a full-screen canvas. A phone covers the viewport with it. On a
/// large screen covering upscales the design far past its authored size and
/// crops it, so it is fitted whole at the dialog's cap and centred on its
/// full-bleed background. `insetSafeArea` (the `insetContent` and
/// `insetSurface` modes) fits it whole inside the safe area on a phone too, so
/// the system bars cut off nothing authored. Mirrors Android's
/// `fullScreenCanvasScale`.
///
/// Degrades to covering the viewport when the inputs are degenerate rather
/// than returning a non-positive scale (a render path must never vanish).
internal func fullScreenCanvasScale(
    authoredWidth: CGFloat,
    authoredHeight: CGFloat,
    viewportScale: CGFloat,
    availableWidth: CGFloat,
    availableHeight: CGFloat,
    largeScreen: Bool,
    insetSafeArea: Bool = false
) -> CGFloat {
    func coverFallback() -> CGFloat {
        max(
            availableWidth / max(authoredWidth, 1),
            availableHeight / max(authoredHeight, 1)
        )
    }
    guard authoredWidth > 0, authoredHeight > 0,
          viewportScale.isFinite, viewportScale > 0,
          availableWidth.isFinite, availableHeight.isFinite
    else { return coverFallback() }
    let designScale = largeScreen ? min(viewportScale, maxLargeScreenUpscale) : viewportScale
    let widthFit = availableWidth / max(authoredWidth * designScale, 1)
    let heightFit = availableHeight / max(authoredHeight * designScale, 1)
    let result: CGFloat
    if largeScreen || insetSafeArea {
        result = designScale * min(1, widthFit, heightFit)
    } else {
        result = designScale * max(widthFit, heightFit)
    }
    guard result.isFinite, result > 0 else { return coverFallback() }
    return result
}
