import CoreGraphics

/// Where a start-aligned carousel (`slideAlignment: start`, #489) may come to rest, in on-screen units.
///
/// Offsets are measured from the strip's start: offset 0 puts slide 0's leading edge at `s/2`. Slide `i`
/// occupies `[i·stride + s/2, (i+1)·stride − s/2]`, so the content is `N·stride` wide and the strip
/// scrolls at most `maxOffset = N·stride − W`. Pure arithmetic, so the shared vectors in
/// `testkit/contracts/carousel-rail-stops.json` pin it on every stack.
internal struct CarouselRailStops: Equatable {
    /// How far apart two slides' leading edges are: `W × f`.
    let stride: CGFloat
    /// Space before the first slide and after the last: `s/2`.
    let inset: CGFloat
    let width: CGFloat
    let slideCount: Int
    /// True when the strip wraps. Never true for a static strip.
    let loops: Bool
    /// The furthest a finite strip scrolls. Not positive when every slide fits.
    let maxOffset: CGFloat
    /// Every slide fits: a fixed row from the leading inset, no scroll, loop, autoplay or dots.
    let isStatic: Bool
    /// The offsets the strip rests at. A finite strip: `0, stride, …` below `maxOffset`, then
    /// `maxOffset`. A looping strip: one per slide, the real lap only. A static strip: `[0]`.
    let stops: [CGFloat]

    /// Within this much a slide edge counts as on screen, and an offset as on a stop.
    static let tolerance: CGFloat = 0.5

    init(width: CGFloat, viewportFraction: CGFloat, itemSpacing: CGFloat, slideCount: Int, infiniteScroll: Bool) {
        let finite = width.isFinite && viewportFraction.isFinite && itemSpacing.isFinite
        let stride = finite && width > 0 && viewportFraction > 0 ? width * viewportFraction : 0
        self.stride = stride
        self.inset = finite ? max(0, itemSpacing) / 2 : 0
        self.width = finite ? max(0, width) : 0
        self.slideCount = max(0, slideCount)
        let maxOffset = CGFloat(self.slideCount) * stride - self.width
        self.maxOffset = maxOffset
        // Degenerate input degrades to a static row rather than a strip with no stops.
        isStatic = stride <= 0 || self.slideCount <= 1 || maxOffset <= Self.tolerance
        loops = infiniteScroll && !isStatic
        if isStatic {
            stops = [0]
        } else if loops {
            stops = (0 ..< self.slideCount).map { CGFloat($0) * stride }
        } else {
            var stops: [CGFloat] = []
            var index = 0
            while CGFloat(index) * stride < maxOffset - Self.tolerance {
                stops.append(CGFloat(index) * stride)
                index += 1
            }
            stops.append(maxOffset)
            self.stops = stops
        }
    }

    /// Looping off: one dot per stop. Looping on: one per slide. Static: none.
    var dotCount: Int { isStatic ? 0 : stops.count }

    /// The stop nearest `offset`. A looping strip's offset is read within one lap.
    func nearestStop(to offset: CGFloat) -> Int {
        guard offset.isFinite, stops.count > 1 else { return 0 }
        var probe = offset
        if loops {
            let lap = CGFloat(slideCount) * stride
            probe = offset.truncatingRemainder(dividingBy: lap)
            if probe < 0 { probe += lap }
            // Past the last slide's stop, the nearer of it and the wrap back to stop 0.
            if lap - probe < probe - stops[stops.count - 1] { return 0 }
        }
        var best = 0
        for index in stops.indices where abs(stops[index] - probe) < abs(stops[best] - probe) {
            best = index
        }
        return best
    }

    /// The stop an autoplay tick moves to from `stop`: the next one, wrapping on a loop, nil at the
    /// last stop of a finite strip and on a static one.
    func nextStop(after stop: Int) -> Int? {
        guard !isStatic else { return nil }
        if loops { return (stop + 1) % stops.count }
        return stop + 1 < stops.count ? stop + 1 : nil
    }

    /// The slides wholly on screen at `offset`, leading to trailing. A looping strip wraps, so the
    /// slide after the last is slide 0 again.
    func visibleSlides(at offset: CGFloat) -> [Int] {
        guard slideCount > 0, stride > 0, offset.isFinite else { return [] }
        // trap-safe: offset is finite; the parsers keep viewportFraction in 0.1...1, so stride is not tiny
        let first = Int((offset / stride).rounded(.down)) - 1
        // trap-safe: offset is finite; the parsers keep viewportFraction in 0.1...1, so stride is not tiny
        let last = Int(((offset + width) / stride).rounded(.up)) + 1
        var visible: [Int] = []
        for position in first ... last {
            if !loops, position < 0 || position >= slideCount { continue }
            let leading = CGFloat(position) * stride + inset
            let trailing = CGFloat(position + 1) * stride - inset
            guard leading >= offset - Self.tolerance, trailing <= offset + width + Self.tolerance else { continue }
            let slide = ((position % slideCount) + slideCount) % slideCount
            if !visible.contains(slide) { visible.append(slide) }
        }
        return visible
    }
}

/// Where a swipe that began at `from` and would naturally end at `proposed` comes to rest: the stop
/// nearest `proposed`, but never more than one stop from the one the swipe started on.
internal func carouselRailSwipeTarget(from: CGFloat, proposed: CGFloat, stops: [CGFloat]) -> CGFloat {
    guard !stops.isEmpty, from.isFinite, proposed.isFinite else { return stops.first ?? 0 }
    func nearest(_ offset: CGFloat) -> Int {
        var best = 0
        for index in stops.indices where abs(stops[index] - offset) < abs(stops[best] - offset) { best = index }
        return best
    }
    let origin = nearest(from)
    let target = min(max(nearest(proposed), origin - 1), origin + 1)
    return stops[target]
}
