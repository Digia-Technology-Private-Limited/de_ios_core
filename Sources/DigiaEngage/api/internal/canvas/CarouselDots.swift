import SwiftUI

/// One dot of a carousel's indicator. `left` is from the row's leading edge, `scale` is about the
/// dot's centre, and `active` blends its colour from the resting one (0) to the active one (1).
struct CarouselDot: Equatable {
    var left: CGFloat
    var width: CGFloat
    var active: CGFloat
    var scale: CGFloat = 1
}

/// Where a carousel's dots are while the active one moves between slides, for each
/// `indicatorEffect`. The arithmetic is that of the `smooth_page_indicator` painters the Flutter SDK
/// draws with, so a campaign's dots move the same way on every stack. Android has the same function.
enum CarouselDots {
    private static let expansion: CGFloat = 3
    private static let smallScale: CGFloat = 0.66
    /// Most dots the scrolling effect shows at rest.
    private static let maxVisible = 5

    static func rowWidth(effect: String, count: Int, dotWidth: CGFloat, spacing: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        let shown = CGFloat(effect == "scrolling" ? min(count, maxVisible) : count)
        let dots = shown * dotWidth + (shown - 1) * spacing
        return effect == "expanding" ? dots + (expansion - 1) * dotWidth : dots
    }

    /// The dots in drawing order with the active one at `offset`, 1.5 being halfway from the second
    /// to the third.
    static func at(
        effect: String, count: Int, offset: CGFloat, dotWidth: CGFloat, spacing: CGFloat
    ) -> [CarouselDot] {
        guard count > 0, offset.isFinite else { return [] }
        let position = min(max(offset, 0), CGFloat(count - 1))
        let current = Int(position)
        let travel = position - CGFloat(current)
        let stride = dotWidth + spacing
        switch effect {
        case "expanding":
            var left: CGFloat = 0
            return (0 ..< count).map { index in
                let active = activity(of: index, current: current, travel: travel)
                let width = dotWidth * (1 + (expansion - 1) * active)
                defer { left += width + spacing }
                return CarouselDot(left: left, width: width, active: active)
            }
        case "scrolling":
            return scrolling(
                count: count, position: position, current: current, travel: travel,
                dotWidth: dotWidth, stride: stride
            )
        case "swap":
            return (0 ..< count).reversed().map { index in
                if index == current { return CarouselDot(left: position * stride, width: dotWidth, active: 1) }
                let moved = index == current + 1 ? travel : 0
                return CarouselDot(left: (CGFloat(index) - moved) * stride, width: dotWidth, active: 0)
            }
        default:
            // The dots stay put and the active one travels over them. One it covers whole is left
            // out, so its edge does not show around the active dot at rest.
            let still = (0 ..< count).filter { travel > 0 || $0 != current }
                .map { CarouselDot(left: CGFloat($0) * stride, width: dotWidth, active: 0) }
            return still + [travelling(effect, from: CGFloat(current) * stride, travel: travel, dotWidth: dotWidth, stride: stride)]
        }
    }

    private static func activity(of index: Int, current: Int, travel: CGFloat) -> CGFloat {
        index == current ? 1 - travel : index == current + 1 ? travel : 0
    }

    private static func travelling(
        _ effect: String, from start: CGFloat, travel: CGFloat, dotWidth: CGFloat, stride: CGFloat
    ) -> CarouselDot {
        switch effect {
        case "worm":
            // Stretches to the next dot, then draws its tail in.
            let head = start + max(travel * 2 - 1, 0) * stride
            let tail = start + dotWidth + min(travel * 2, 1) * stride
            return CarouselDot(left: head, width: tail - head, active: 1)
        case "jumping":
            return CarouselDot(left: start + (1 - cos(travel * .pi)) / 2 * stride, width: dotWidth, active: 1)
        default:
            // slide, and the styles drawn as it: dots, scale, circleAroundDot and any unknown name.
            return CarouselDot(left: start + travel * stride, width: dotWidth, active: 1)
        }
    }

    /// Up to five dots, the outer ones smaller, scrolling under an active dot that keeps to the middle.
    private static func scrolling(
        count: Int, position: CGFloat, current: Int, travel: CGFloat, dotWidth: CGFloat, stride: CGFloat
    ) -> [CarouselDot] {
        let middle = maxVisible / 2
        let fits = count <= maxVisible
        let atStart = current < middle
        let atEnd = current >= count - 1 - middle
        let first = atStart || fits ? 0 : min(current - middle, count - maxVisible)
        let last = min(first + maxVisible, count - 1)
        let shift = fits ? 0 : atStart || atEnd ? CGFloat(first) * stride : (position - CGFloat(middle)) * stride
        func scale(_ index: Int) -> CGFloat {
            if fits || index == current || index == current + 1 { return 1 }
            if index == first {
                if current == middle { return 1 - travel }
                if atEnd { return smallScale }
                return atStart ? 1 : smallScale * (1 - travel)
            }
            if index == first + 1, !atStart, !atEnd { return 1 - travel * (1 - smallScale) }
            if index == last - 1 {
                if atStart { return smallScale }
                return atEnd ? 1 : smallScale + (1 - smallScale) * travel
            }
            if index == last {
                if atStart { return 0 }
                if current + 1 == count - 1 - middle { return travel }
                return atEnd ? 1 : smallScale * travel
            }
            return 1
        }
        return (first ... last).compactMap { index in
            let scale = scale(index)
            guard scale > 0 else { return nil }
            return CarouselDot(
                left: CGFloat(index) * stride - shift,
                width: dotWidth,
                active: activity(of: index, current: current, travel: travel),
                scale: scale
            )
        }
    }
}

/// A canvas carousel's dots, moving between slides in the campaign's `indicatorEffect`.
struct CanvasCarouselDotsView: View {
    let effect: String
    let count: Int
    let active: Int
    let dotWidth: CGFloat
    let dotHeight: CGFloat
    let spacing: CGFloat
    let dotColor: Color
    let activeColor: Color

    /// Where the active dot is drawn. Seeded with the first dot lit, so the first move starts there.
    @State private var offset: CGFloat

    init(
        effect: String, count: Int, active: Int,
        dotWidth: CGFloat, dotHeight: CGFloat, spacing: CGFloat,
        dotColor: Color, activeColor: Color
    ) {
        self.effect = effect
        self.count = count
        self.active = active
        self.dotWidth = dotWidth
        self.dotHeight = dotHeight
        self.spacing = spacing
        self.dotColor = dotColor
        self.activeColor = activeColor
        _offset = State(initialValue: CGFloat(active))
    }

    var body: some View {
        CarouselDotsRow(
            offset: offset,
            effect: effect,
            count: count,
            dotWidth: dotWidth,
            dotHeight: dotHeight,
            spacing: spacing,
            dotColor: dotColor,
            activeColor: activeColor
        )
        .onChange(of: active) { [active] next in
            // A loop wrapping between its ends goes straight there instead of sweeping back across
            // the row.
            guard abs(next - active) == 1 else {
                offset = CGFloat(next)
                return
            }
            // As long as Flutter's dots take.
            withAnimation(.easeInOut(duration: 0.3)) { offset = CGFloat(next) }
        }
    }
}

private struct CarouselDotsRow: View, Animatable {
    var offset: CGFloat
    let effect: String
    let count: Int
    let dotWidth: CGFloat
    let dotHeight: CGFloat
    let spacing: CGFloat
    let dotColor: Color
    let activeColor: Color

    nonisolated var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    var body: some View {
        let rowWidth = max(0, CarouselDots.rowWidth(effect: effect, count: count, dotWidth: dotWidth, spacing: spacing))
        let dots = CarouselDots.at(effect: effect, count: count, offset: offset, dotWidth: dotWidth, spacing: spacing)
        ZStack {
            ForEach(Array(dots.enumerated()), id: \.offset) { _, dot in
                Capsule()
                    .fill(color(dot.active))
                    .frame(width: dot.width * dot.scale, height: dotHeight * dot.scale)
                    .position(x: dot.left + dot.width / 2, y: dotHeight / 2)
                    .transition(.identity)
            }
        }
        .frame(width: rowWidth, height: dotHeight)
        // `offset` is what animates; each frame's dots are drawn where it puts them.
        .transaction { $0.animation = nil }
    }

    private func color(_ active: CGFloat) -> Color {
        if active <= 0 { return dotColor }
        if active >= 1 { return activeColor }
        var from = (r: CGFloat(0), g: CGFloat(0), b: CGFloat(0), a: CGFloat(0))
        var to = from
        UIColor(dotColor).getRed(&from.r, green: &from.g, blue: &from.b, alpha: &from.a)
        UIColor(activeColor).getRed(&to.r, green: &to.g, blue: &to.b, alpha: &to.a)
        func mix(_ a: CGFloat, _ b: CGFloat) -> Double { Double(a + (b - a) * active) }
        return Color(.sRGB, red: mix(from.r, to.r), green: mix(from.g, to.g), blue: mix(from.b, to.b), opacity: mix(from.a, to.a))
    }
}
