import SwiftUI
import UIKit

/// Draws a start-aligned carousel (`slideAlignment: start`, #489): a product rail.
///
/// Slides line up from a leading inset of `s/2`, and the strip rests on the stops of
/// ``CarouselRailStops``: a slide's leading edge at the inset, or, at the end of a finite strip, the
/// last slide flush with the trailing inset. Everything that is not geometry (finger-down pause, the
/// settle at rest, autoplay, action step stamping) works the way ``CanvasCarouselRenderer`` does.
///
/// The insets are padding inside the scroll content rather than content margins, so a scroll
/// offset, a scroll target and a stop are all the same number.
struct CanvasCarouselRailRenderer: View {
    @Environment(\.digiaCampaignKey) private var campaignKey
    let widget: CampaignCanvasWidget
    let isDark: Bool
    let onAction: (CampaignCanvasActionRequest) -> Void

    private let indicatorGap: CGFloat = 8
    private let indicatorBottom: CGFloat = 2
    /// One clone before a looping strip is enough: swiping back from slide 0 shows the last slide at
    /// the leading edge with the real slides after it.
    private let leadingClones = 1

    /// The stop, in the drawn strip, the strip last came to rest on.
    @State private var restingStop: Int?
    @State private var timer: Timer?
    @State private var autoPlayTask: Task<Void, Never>?
    /// True while the last move came from the autoplay timer rather than a finger.
    @State private var advancedAutomatically = false
    @GestureState private var isTouching = false
    @State private var motion = CarouselStripMotion()
    @State private var swipe = CarouselRailSwipeGate()
    @Environment(\.canvasInteractions) private var reportInteraction

    /// The strip as drawn. A looping strip carries clones either side of the real slides, so a strip
    /// resting next to a wrap never shows a blank: after the last slide there must be a screen's
    /// worth of clones, plus the one the strip steps onto before it hops back to its twin.
    private struct Layout {
        let rail: CarouselRailStops
        let drawn: CarouselRailStops
        let leadingClones: Int
        let initialStop: Int

        init(rail: CarouselRailStops, viewportFraction: CGFloat, leadingClones: Int) {
            self.rail = rail
            guard rail.loops else {
                drawn = rail
                self.leadingClones = 0
                initialStop = 0
                return
            }
            // trap-safe: a looping strip has a finite viewportFraction in 0.1...1
            let trailing = Int(min(max((1 / viewportFraction).rounded(.up), 1), 11)) + 1
            drawn = CarouselRailStops(
                width: rail.width,
                viewportFraction: rail.stride / rail.width,
                itemSpacing: rail.inset * 2,
                slideCount: rail.slideCount + leadingClones + trailing,
                infiniteScroll: false
            )
            self.leadingClones = leadingClones
            initialStop = leadingClones
        }

        var drawnCount: Int { drawn.slideCount }

        /// The real slide drawn at `position` in the strip.
        func slide(at position: Int) -> Int {
            guard rail.loops else { return position }
            let count = rail.slideCount
            return (((position - leadingClones) % count) + count) % count
        }

        /// Whether a drawn stop is on a clone, so the strip must hop to its twin.
        func isClone(_ stop: Int) -> Bool {
            rail.loops && (stop < leadingClones || stop >= leadingClones + rail.slideCount)
        }

        /// The real stop a clone stands in for: a lap ahead or behind.
        func twin(of stop: Int) -> Int { leadingClones + slide(at: stop) }

        /// The slides wholly on screen with the strip on drawn stop `stop`.
        func visibleSlides(atStop stop: Int) -> [Int] {
            guard drawn.stops.indices.contains(stop) else { return [] }
            guard rail.loops else { return rail.visibleSlides(at: drawn.stops[stop]) }
            return rail.visibleSlides(at: CGFloat(slide(at: stop)) * rail.stride)
        }

        /// The dot lit with the strip on drawn stop `stop`: the stop on a finite strip, the leading
        /// slide on a loop.
        func activeDot(atStop stop: Int) -> Int { rail.loops ? slide(at: stop) : stop }
    }

    var body: some View {
        guard case .carousel(
            _, let slides, let viewportFraction, let itemSpacing,
            let autoPlay, let autoPlayInterval, let animationDuration,
            let infiniteScroll, let cornerRadius,
            let showIndicator, let dotWidth, let dotHeight, let dotSpacing,
            let dotColor, let activeDotColor, _, _
        ) = widget, !slides.isEmpty else { return AnyView(EmptyView()) }

        return AnyView(
            UnscaledHostBox { size, scale in
                let itemSpacing = itemSpacing * scale
                let cornerRadius = cornerRadius * scale
                let dotWidth = dotWidth * scale
                let dotHeight = dotHeight * scale
                let dotSpacing = dotSpacing * scale
                let indicatorGap = indicatorGap * scale
                let indicatorBottom = indicatorBottom * scale
                // The band keeps its height even when no dots are drawn: slides are authored at the
                // box that is left, and the dashboard reserves the same.
                let indicatorHeight = showIndicator ? indicatorGap + dotHeight + indicatorBottom : 0
                let stripHeight = size.height - indicatorHeight
                let slideWidth = size.width * viewportFraction - itemSpacing

                if stripHeight > 0 && slideWidth > 0 {
                    let layout = Layout(
                        rail: CarouselRailStops(
                            width: size.width,
                            viewportFraction: viewportFraction,
                            itemSpacing: itemSpacing,
                            slideCount: slides.count,
                            infiniteScroll: infiniteScroll
                        ),
                        viewportFraction: viewportFraction,
                        leadingClones: leadingClones
                    )
                    let stop = min(restingStop ?? layout.initialStop, layout.drawn.stops.count - 1)
                    let slide: (Int) -> AnyView = { position in
                        let index = layout.slide(at: position)
                        return AnyView(
                            ScaledCanvasStage(
                                canvas: slides[index],
                                width: slideWidth,
                                height: stripHeight,
                                cornerRadius: cornerRadius,
                                isDark: isDark,
                                onAction: { request in
                                    var stamped = request
                                    stamped.step = CanvasStep(kind: .carouselSlide, index: index, total: slides.count)
                                    onAction(stamped)
                                }
                            )
                        )
                    }

                    VStack(spacing: 0) {
                        if layout.rail.isStatic {
                            // Everything fits: a still row from the leading inset.
                            HStack(spacing: itemSpacing) {
                                ForEach(0 ..< slides.count, id: \.self) { slide($0) }
                            }
                            .padding(.leading, layout.rail.inset)
                            .frame(width: size.width, height: stripHeight, alignment: .leading)
                            .clipped()
                            .onAppear { reportVisible(layout.rail.visibleSlides(at: 0), total: slides.count, auto: false) }
                        } else if #available(iOS 17, *) {
                            let settle: @MainActor () -> Void = {
                                settleStrip(
                                    layout: layout,
                                    autoPlay: autoPlay,
                                    autoPlayInterval: autoPlayInterval,
                                    animationDuration: animationDuration
                                )
                            }
                            ScrollViewReader { proxy in
                                ScrollView(.horizontal, showsIndicators: false) {
                                    ZStack(alignment: .topLeading) {
                                        HStack(spacing: itemSpacing) {
                                            ForEach(0 ..< layout.drawnCount, id: \.self) { slide($0) }
                                        }
                                        .padding(.horizontal, layout.rail.inset)
                                        // Invisible markers, one per stop, that `scrollTo` can aim at:
                                        // the last stop of a finite strip is not any slide's edge.
                                        ForEach(layout.drawn.stops.indices, id: \.self) { index in
                                            // Placed by an alignment guide, so the marker's own
                                            // frame starts at the stop: `scrollTo` aims at it.
                                            Color.clear
                                                .frame(width: 1, height: 1)
                                                .alignmentGuide(.leading) { _ in -layout.drawn.stops[index] }
                                                .id(CarouselRailStopID(index: index))
                                        }
                                    }
                                    // Where the strip really is, frame by frame, on iOS 17 and 18 alike.
                                    // Read from the scroll view itself: geometry inside the content is
                                    // not re-measured while it scrolls.
                                    .background(
                                        CarouselRailOffsetReader { offset in
                                            motion.moved(
                                                to: offset,
                                                stride: layout.rail.stride,
                                                pageCount: layout.drawnCount,
                                                onRest: settle
                                            )
                                        }
                                    )
                                }
                                .scrollTargetBehavior(
                                    CarouselRailTargetBehavior(stops: layout.drawn.stops, gate: swipe)
                                )
                                .frame(height: stripHeight)
                                .simultaneousGesture(
                                    DragGesture(minimumDistance: 0)
                                        .updating($isTouching) { _, state, _ in state = true }
                                )
                                .onChange(of: isTouching) { _, touching in
                                    motion.fingerDown = touching
                                    if touching {
                                        swipe.userDragged = true
                                        stopAutoPlay()
                                        advancedAutomatically = false
                                    } else {
                                        motion.scheduleRestCheck(onRest: settle)
                                    }
                                }
                                .onAppear {
                                    motion.proxy = proxy
                                    motion.isVisible = true
                                    if restingStop == nil {
                                        restingStop = layout.initialStop
                                        if layout.initialStop != 0 {
                                            proxy.scrollTo(CarouselRailStopID(index: layout.initialStop), anchor: .leading)
                                        }
                                    }
                                    reportVisible(
                                        layout.visibleSlides(atStop: restingStop ?? layout.initialStop),
                                        total: slides.count,
                                        auto: false
                                    )
                                    startAutoPlay(
                                        layout: layout,
                                        autoPlay: autoPlay,
                                        autoPlayInterval: autoPlayInterval,
                                        animationDuration: animationDuration
                                    )
                                }
                                .onDisappear {
                                    motion.isVisible = false
                                    stopAutoPlay()
                                }
                            }
                        } else {
                            EmptyView()
                        }

                        if showIndicator {
                            let active = layout.activeDot(atStop: stop)
                            HStack(spacing: dotSpacing) {
                                ForEach(0 ..< layout.rail.dotCount, id: \.self) { index in
                                    Capsule()
                                        .fill(
                                            index == active
                                                ? canvasColor(activeDotColor, isDark, Color(red: 0.286, green: 0.271, blue: 1))
                                                : canvasColor(dotColor, isDark, Color(white: 0.8))
                                        )
                                        .frame(width: dotWidth, height: dotHeight)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: dotHeight)
                            .padding(.top, indicatorGap)
                            .padding(.bottom, indicatorBottom)
                        }
                    }
                }
            }
        )
    }

    /// Reports the slides wholly on screen at rest. The host reports the ones that were not on
    /// screen at the previous rest (`CarouselStepGate`), so a rest that changes nothing is quiet.
    private func reportVisible(_ visible: [Int], total: Int, auto: Bool) {
        reportInteraction(.carouselRailViewed(visible: visible, total: total, auto: auto))
    }

    /// Runs once the strip has stopped with no finger on it: puts it squarely on a stop, records the
    /// views, hops off a loop clone and restarts autoplay.
    @available(iOS 17, *)
    private func settleStrip(
        layout: Layout,
        autoPlay: Bool,
        autoPlayInterval: TimeInterval,
        animationDuration: TimeInterval
    ) {
        guard motion.isVisible, !motion.fingerDown, let proxy = motion.proxy else { return }
        let stops = layout.drawn.stops
        let fallback = min(restingStop ?? layout.initialStop, stops.count - 1)
        let offset = motion.measuredOffset ?? stops[fallback]
        let stop = layout.drawn.nearestStop(to: offset)
        let restart = {
            startAutoPlay(
                layout: layout,
                autoPlay: autoPlay,
                autoPlayInterval: autoPlayInterval,
                animationDuration: animationDuration
            )
        }

        if abs(offset - stops[stop]) >= 1 {
            // Stopped between two stops (a tap landed mid-move): finish onto the nearer one. If the
            // strip refuses to move, give up after a few tries and let the next tick carry it.
            guard motion.snapAttempts < 3 else {
                motion.snapAttempts = 0
                restart()
                return
            }
            motion.snapAttempts += 1
            swipe.userDragged = false
            withAnimation(.easeOut(duration: 0.25)) {
                proxy.scrollTo(CarouselRailStopID(index: stop), anchor: .leading)
            }
            motion.scheduleRestCheck(after: 0.4) {
                settleStrip(
                    layout: layout,
                    autoPlay: autoPlay,
                    autoPlayInterval: autoPlayInterval,
                    animationDuration: animationDuration
                )
            }
            return
        }
        motion.snapAttempts = 0
        restingStop = stop
        reportVisible(layout.visibleSlides(atStop: stop), total: layout.rail.slideCount, auto: advancedAutomatically)
        advancedAutomatically = false

        if layout.isClone(stop) {
            // The twin shows the same slides, so the hop reports nothing new.
            let twin = layout.twin(of: stop)
            swipe.userDragged = false
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(CarouselRailStopID(index: twin), anchor: .leading)
            }
            restingStop = twin
        }
        restart()
    }

    /// The drawn stop an autoplay tick moves to from `stop`, or nil at the end of a finite strip.
    private func nextStop(from stop: Int, layout: Layout) -> Int? {
        guard layout.rail.loops else { return layout.rail.nextStop(after: stop) }
        return stop + 1 < layout.drawn.stops.count ? stop + 1 : nil
    }

    private func startAutoPlay(
        layout: Layout,
        autoPlay: Bool,
        autoPlayInterval: TimeInterval,
        animationDuration: TimeInterval
    ) {
        guard autoPlay, !layout.rail.isStatic else {
            stopAutoPlay()
            return
        }
        let advance: @MainActor (Bool) -> Void = { animated in
            guard ShieldPoint.pass(
                .carousel, .timer, SDKInstance.shared.inlineController.getCampaign(campaignKey: campaignKey))
            else { return }
            let current = restingStop ?? layout.initialStop
            guard let next = nextStop(from: current, layout: layout), let proxy = motion.proxy else { return }
            advancedAutomatically = true
            swipe.userDragged = false
            if animated {
                withAnimation(.easeInOut(duration: animationDuration)) {
                    proxy.scrollTo(CarouselRailStopID(index: next), anchor: .leading)
                }
            } else {
                proxy.scrollTo(CarouselRailStopID(index: next), anchor: .leading)
            }
        }
        if let sleep = InlineCarouselRenderer.autoPlaySleepForTesting {
            guard autoPlayTask == nil else { return }
            // trap-safe: test seam only; an app never sets it
            let intervalNs = UInt64(max(0.001, autoPlayInterval) * 1_000_000_000)
            autoPlayTask = Task { @MainActor in
                while !Task.isCancelled {
                    do { try await sleep(intervalNs) } catch { return }
                    guard !Task.isCancelled else { return }
                    guard !motion.fingerDown else { continue }
                    advance(false)
                }
            }
            return
        }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: autoPlayInterval, repeats: true) { _ in
            Task { @MainActor in
                // A finger holds the strip or it is still travelling: leave it. The settle that
                // follows restarts a full interval.
                guard !motion.fingerDown, motion.isAtRest else { return }
                advance(true)
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopAutoPlay() {
        timer?.invalidate()
        timer = nil
        autoPlayTask?.cancel()
        autoPlayTask = nil
    }
}

/// Reports the scroll offset of the scroll view it sits in, every time it changes.
private struct CarouselRailOffsetReader: UIViewRepresentable {
    let onChange: @MainActor (CGFloat) -> Void

    func makeUIView(context _: Context) -> CarouselRailOffsetView {
        let view = CarouselRailOffsetView()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: CarouselRailOffsetView, context _: Context) {
        view.onChange = onChange
    }
}

final class CarouselRailOffsetView: UIView {
    var onChange: (@MainActor (CGFloat) -> Void)?
    private var observation: NSKeyValueObservation?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        observation = nil
        guard window != nil else { return }
        var ancestor = superview
        while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
        guard let scrollView = ancestor as? UIScrollView else { return }
        observation = scrollView.observe(\.contentOffset, options: [.initial, .new]) { [weak self] scrollView, _ in
            let offset = scrollView.contentOffset.x + scrollView.adjustedContentInset.left
            Task { @MainActor in self?.onChange?(offset) }
        }
    }
}

/// The id of a rail's invisible stop marker. A type of its own, so it never collides with a slide id.
private struct CarouselRailStopID: Hashable {
    let index: Int
}

/// Whether the strip's next scroll target comes from a finger. Programmatic moves (autoplay, the
/// settle, a loop hop) aim at a stop already and must not be limited to one stop.
final class CarouselRailSwipeGate: @unchecked Sendable {
    var userDragged = false
}

/// Ends a swipe on a stop, one stop at most from where it began, on iOS 17 and 18 alike. The scroll
/// view's own clamp keeps a target inside the content, so the end stop is reached flush.
@available(iOS 17, *)
private struct CarouselRailTargetBehavior: ScrollTargetBehavior {
    let stops: [CGFloat]
    let gate: CarouselRailSwipeGate

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        guard gate.userDragged else { return }
        target.rect.origin.x = carouselRailSwipeTarget(
            from: context.originalTarget.rect.minX,
            proposed: target.rect.minX,
            stops: stops
        )
    }
}
