import SwiftUI

/// The play button of a page (D21, `digia/playButton`): the floater's button, drawn at its resolved place in the page's safe box
/// while the person has paused. It takes no touch: a tap anywhere, also on it, falls to the page, which resumes. It fades in over
/// 150 ms from 90 % and out over 100 ms; with reduce motion on it just appears and goes.
struct ChromePlayButtonLayer: View {
    let spec: CampaignCanvasPlayButton
    let shown: Bool
    let insets: EdgeInsets
    /// A screen reader's activation of the button (the same effect as a tap on the page).
    let onToggle: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var theme = CampaignCanvasTheme.shared

    var body: some View {
        GeometryReader { proxy in
            let box = CGSize(
                width: max(proxy.size.width - insets.leading - insets.trailing, 0),
                height: max(proxy.size.height - insets.top - insets.bottom, 0))
            if spec.visible, shown, box.width > 0, box.height > 0 {
                let placed = resolveChromeElement(
                    kind: .playButton, present: true, rect: spec.rect, canvas: spec.canvasSize, box: box, minTouch: 0
                ).rect
                let dark = theme.isDark(colorScheme)
                ChromeButton(
                    glyph: .play,
                    tint: canvasColor(spec.iconColor, dark, .white),
                    scrim: canvasColor(spec.backgroundColor, dark, chromeDefaultScrim),
                    label: "Play", action: onToggle
                )
                .frame(width: placed.width, height: placed.height)
                .position(x: insets.leading + placed.midX, y: insets.top + placed.midY)
                .accessibilityIdentifier("ReelPlayButton")
                .transition(
                    reduceMotion
                        ? .identity
                        : .asymmetric(
                            insertion: AnyTransition.opacity.combined(with: .scale(scale: 0.9)).animation(.easeOut(duration: 0.15)),
                            removal: AnyTransition.opacity.animation(.easeOut(duration: 0.1))))
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false)
    }
}
