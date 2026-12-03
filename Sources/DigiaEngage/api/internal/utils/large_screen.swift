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

/// How far a story floater's small window grows past its authored size on a large
/// screen. Taking the fraction of the screen width there made the window huge, and
/// taking it of the bare design width made it look tiny beside a tablet's chrome;
/// this is the modest step between, fixed so the window never tracks the screen.
/// Deliberately larger than `maxLargeScreenUpscale` (1.15, the cap for dialogs and inline
/// cards): the floater is a small corner window, 180pt on a phone, that looks tiny beside
/// a tablet's chrome, so it is allowed to read visibly bigger than a card is.
internal let floaterStoryLargeScreenUpscale: CGFloat = 1.4

/// Width of a story floater's small window in points. Phones keep the authored
/// fraction of the screen width. On a large screen that fraction is taken of the
/// authored design width instead, grown by `floaterStoryLargeScreenUpscale` and
/// never more than the screen, so the window stays close to the size the author drew
/// on a phone rather than scaling with the tablet.
/// A missing or non-positive design width keeps the screen-width fraction.
internal func floaterStoryWindowWidth(
    screenWidth: CGFloat,
    widthFraction: CGFloat,
    designWidth: CGFloat,
    largeScreen: Bool
) -> CGFloat {
    guard largeScreen, designWidth > 0 else { return screenWidth * widthFraction }
    return min(screenWidth, designWidth * floaterStoryLargeScreenUpscale) * widthFraction
}

/// Scale of a full-screen canvas. A phone covers the viewport with it. On a
/// large screen covering upscales the design far past its authored size and
/// crops it, so it is fitted whole at the dialog's cap and centred on its
/// full-bleed background. Mirrors Android's `fullScreenCanvasScale`.
///
/// Degrades to covering the viewport when the inputs are degenerate rather
/// than returning a non-positive scale (a render path must never vanish).
internal func fullScreenCanvasScale(
    authoredWidth: CGFloat,
    authoredHeight: CGFloat,
    viewportScale: CGFloat,
    availableWidth: CGFloat,
    availableHeight: CGFloat,
    largeScreen: Bool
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
    if largeScreen {
        result = designScale * min(1, widthFit, heightFit)
    } else {
        result = designScale * max(widthFit, heightFit)
    }
    guard result.isFinite, result > 0 else { return coverFallback() }
    return result
}
