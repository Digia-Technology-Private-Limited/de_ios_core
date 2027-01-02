import SwiftUI

/// The chrome buttons of Digia Engage (floater, PiP, reels): one glyph on a scrim disc, drawn from the Material vectors
/// (``FloaterIconGlyph``) so a button looks the same wherever it is. The floater's own views live here too (moved from
/// `floater_overlay_view.swift`, with a defaulted tint and scrim: the floater passes nothing, so its pixels and touch
/// geometry are exactly what they were); reels draws ``ChromeButton``.

/// The scrim of a chrome button whose author did not set one: black 55 %, the floater's (`#8C000000` on the wire).
let chromeDefaultScrim = Color.black.opacity(0.55)

/// The disc is the glyph plus 0.3 of it on each side (``FloaterChromePill``), so glyph = disc / 1.6.
let chromeDiscRatio: CGFloat = 1.6

/// The smallest glyph a ``ChromeButton`` draws, however small its disc.
let chromeMinGlyph: CGFloat = 10

/// The glyph of a button whose disc is `disc`: the floater pill's ratio, never below 10 pt. A non-finite disc reads as the minimum.
func chromeGlyphSize(disc: CGFloat) -> CGFloat {
    guard disc.isFinite else { return chromeMinGlyph }
    return max(disc / chromeDiscRatio, chromeMinGlyph)
}

/// What a screen reader says for each glyph when the caller gives no label.
extension FloaterIconGlyph {
    var chromeDescription: String {
        switch self {
        case .close: "Close"
        case .fullscreen: "Expand"
        case .fullscreenExit: "Collapse"
        case .volumeUp: "Mute"
        case .volumeOff: "Unmute"
        case .play: "Play"
        case .pause: "Pause"
        }
    }
}

/// A glyph drawn at `size` in `tint`: a stroke for the open corner arrows, a fill for every other shape.
struct ChromeGlyphMark: View {
    let glyph: FloaterIconGlyph
    let size: CGFloat
    var tint: Color = .white

    var body: some View {
        Group {
            if glyph.rendersAsStroke {
                // fullscreen/fullscreenExit are open corner-arrow strokes (ported
                // from the dashboard's lucide `Maximize2`/`Minimize2`, matched to
                // Android core's identically-stroked vector), not closed filled
                // shapes — filling them would render nothing, since a zero-width
                // open path encloses no area.
                FloaterVectorIcon(glyph: glyph)
                    .stroke(
                        tint,
                        style: StrokeStyle(
                            lineWidth: size * (2.5 / 24), lineCap: .round, lineJoin: .round)
                    )
            } else {
                FloaterVectorIcon(glyph: glyph)
                    .fill(tint)
            }
        }
        .frame(width: size, height: size)
    }
}

/// A bare tappable glyph, no ripple — mirrors Flutter's plain `GestureDetector.onTap`.
/// Renders Android core's own chrome icon vectors (see `FloaterIconGlyph`) rather
/// than an SF Symbol standing in for the same concept — SF Symbols are a different
/// icon family with a different visual weight/style, so "closest available symbol"
/// read as visibly different chrome across platforms even for icons as simple as ×.
struct FloaterChromeIcon: View {
    let glyph: FloaterIconGlyph
    let size: CGFloat
    var tint: Color = .white
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ChromeGlyphMark(glyph: glyph, size: size, tint: tint)
                // The whole icon square is the target. A `.plain` button hit-tests only what its
                // label draws, so a stroked glyph took taps on its strokes alone and a tap between
                // them — the centre of the collapse arrows — fell through to the swipe strip below.
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// One scrim pill behind a group of chrome icons — a stadium radius means the shape
/// follows the contents for free: a lone icon renders as the circle it always was,
/// two or more as one pill, so mute-beside-collapse reads as one object rather than
/// two unrelated dots. Padding and spacing scale with `size` (0.3× / 0.55×,
/// matching `_chromePill`'s ratios exactly).
struct FloaterChromePill<Content: View>: View {
    let size: CGFloat
    var scrim: Color = chromeDefaultScrim
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: size * 0.55) {
            content()
        }
        .padding(size * 0.3)
        .background(scrim)
        .clipShape(Capsule())
    }
}

/// A lone × whose whole circle takes the tap, like the story close, not just the glyph.
struct FloaterChromeCloseButton: View {
    let size: CGFloat
    let onTap: () -> Void

    var body: some View {
        FloaterChromePill(size: size) {
            FloaterChromeIcon(glyph: .close, size: size, onTap: onTap)
        }
        .contentShape(Capsule())
        .onTapGesture(perform: onTap)
    }
}

/// One chrome button: a glyph on a scrim disc, drawn like the floater's lone close (a stadium that follows the shape).
///
/// Give it a `size` to fix the disc, or leave it nil to fill the proposed space (a canvas element's rect: a square rect is a
/// circle, any other a pill). The glyph is the disc's shorter side ÷ 1.6, never below 10 pt. The hit target is the disc grown
/// about its centre to at least `minTouch`; the drawn disc does not change, and a `minTouch` of 0 keeps the touch on the disc
/// (the floater's). `label` is what a screen reader says; nil draws a button with no label. A nil `action` draws the disc
/// with no tap (and no button trait). It never throws: a non-finite size draws nothing.
struct ChromeButton: View {
    let glyph: FloaterIconGlyph
    var size: CGFloat?
    var tint: Color = .white
    var scrim: Color = chromeDefaultScrim
    var label: String?
    var minTouch: CGFloat = 0
    var action: (() -> Void)?

    var body: some View {
        GeometryReader { proxy in
            let width = size ?? proxy.size.width
            let height = size ?? proxy.size.height
            if width.isFinite, height.isFinite, width > 0, height > 0 {
                let touchW = max(width, minTouch.isFinite ? minTouch : 0)
                let touchH = max(height, minTouch.isFinite ? minTouch : 0)
                let disc = ZStack {
                    Capsule().fill(scrim)
                    ChromeGlyphMark(glyph: glyph, size: chromeGlyphSize(disc: min(width, height)), tint: tint)
                }
                .frame(width: width, height: height)
                .frame(width: touchW, height: touchH)
                .contentShape(Rectangle())
                tappable(disc)
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
            }
        }
        .frame(width: size.map { max($0, minTouch.isFinite ? minTouch : 0) }, height: size.map { max($0, minTouch.isFinite ? minTouch : 0) })
    }

    @ViewBuilder
    private func tappable(_ disc: some View) -> some View {
        if let action {
            Button(action: action) { disc }
                .buttonStyle(.plain)
                .accessibilityLabel(label ?? glyph.chromeDescription)
        } else {
            disc.accessibilityHidden(true)
        }
    }
}
