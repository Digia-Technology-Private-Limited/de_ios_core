import SwiftUI
import UIKit

@MainActor
enum InlineCarouselRenderer {
    /// Test-only: replaces `Timer.scheduledTimer` in autoplay so tests advance
    /// carousel slides via their fake clock.
    static var autoPlaySleepForTesting: ((UInt64) async throws -> Void)?

    static func makeView(
        _ config: InlineCarouselConfig,
        payload: CEPTriggerPayload,
        stepGate: CarouselStepGate
    ) -> AnyView {
        AnyView(
            InlineCarouselView(config: config, payload: payload, stepGate: stepGate)
                .environment(\.digiaCampaignKey, payload.campaignKey)
        )
    }
}

private struct InlineCarouselView: View {
    let config: InlineCarouselConfig
    let payload: CEPTriggerPayload
    let stepGate: CarouselStepGate
    /// Index of the currently-settled page. `nil` only before the first layout pass.
    @State private var scrollPosition: Int?
    @State private var autoPlayTimer: Timer? = nil
    /// Set just before the autoplay timer advances, so the resulting index change
    /// is attributed to autoplay (`auto = true`) rather than a manual swipe.
    @State private var autoAdvanced = false

    /// Items with a usable image, so `items[i]` (image + deepLink) stays aligned
    /// with the page index used for rendering and analytics.
    private var items: [CarouselItem] { config.items.filter { !$0.imageUrl.isEmpty } }
    /// ACarousel-style boundary clones: `loopClones` copies of the trailing items
    /// lead, and as many of the leading items trail, so "infinite" scroll needs only
    /// a few extra slides instead of a multi-lap window. Landing on a clone silently
    /// re-centers onto its real counterpart (see `onChange` below) — imperceptible
    /// since the clone is pixel-identical to the item it stands in for.
    private var loopEnabled: Bool { config.infiniteScroll && items.count > 1 }
    /// Enough clones that the neighbours peeking beside a clone are real slides
    /// too; with one clone a side, a strip that had just wrapped onto a clone
    /// showed an empty gap where the next slide should peek in.
    private var loopClones: Int {
        // Audit P0-13: parse clamps viewportFraction to 0.1…1, but this runs at
        // render — a non-finite fraction makes min(max(NaN,…)) stay NaN and
        // Int(NaN) traps. Same shape as the canvas strip's loopClones.
        let fraction = config.viewportFraction
        guard fraction.isFinite, fraction > 0 else { return 1 }
        let peeking = ((1 - fraction) / (2 * fraction)).rounded(.up)
        return Int(min(max(peeking, 0), 8)) + 1  // trap-safe: fraction is finite and above 0; result clamped to 0...8
    }
    private var pageCount: Int { loopEnabled ? items.count + 2 * loopClones : items.count }
    /// Maps a display index (over `pageCount`) to a real index into `items`. The
    /// boundary clones fall out of the same modulo formula as their real
    /// counterparts.
    private func realIndex(_ displayIndex: Int) -> Int {
        guard loopEnabled else { return displayIndex }
        let n = items.count
        return (((displayIndex - loopClones) % n) + n) % n
    }
    private var currentIndex: Int { realIndex(scrollPosition ?? 0) }
    /// Set just before a silent (non-animated) recenter jump, so the resulting
    /// `onChange` doesn't re-fire a duplicate Step Viewed event for the same item.
    @State private var isRecentering = false

    private var variables: VariableContext {
        buildVariableContext(schemas: config.variableSchemas, cepVars: payload.variables)
    }

    var body: some View {
        // The peek-scroll/infinite-loop/autoplay mechanic below is built entirely on
        // iOS 17 view-aligned scrolling APIs (`scrollTargetLayout`, `scrollPosition`,
        // `scrollTargetBehavior(.viewAligned)`, `safeAreaPadding`); there's no small
        // native substitute, so below iOS 17 this renders nothing (unreachable in
        // practice — `Digia.initialize`/`populateCampaignBundle` no-op below iOS 17, so
        // no campaign trigger ever reaches this view on those OS versions).
        if items.isEmpty {
            EmptyView()
        } else if #available(iOS 17, *) {
            VStack(spacing: 0) {
                // SwiftUI's paged `TabView` can only show one full-width page at a time, so
                // `viewportFraction` (peeking neighbor slides, matching Flutter's
                // carousel_slider) is implemented with a view-aligned `ScrollView` instead —
                // each slide is sized to a fraction of the available width, and side content
                // padding centers the current slide (mirrors the Android HorizontalPager fix).
                InlineCarouselImageLayout(config: config) {
                    GeometryReader { geo in
                        let geometry = resolveInlineCarouselImageGeometry(
                            availableWidth: geo.size.width,
                            viewportFraction: config.viewportFraction,
                            itemSpacing: config.itemSpacing,
                            aspectRatio: config.aspectRatio,
                            fixedHeight: config.height
                        )
                        let sidePadding = max(0, (geo.size.width - geometry.itemWidth) / 2)
                        ScrollView(.horizontal, showsIndicators: false) {
                            // A plain `HStack` (not `LazyHStack`) — with only N+2 slides now
                            // instead of a multi-lap window, eager layout is cheap, and it avoids
                            // LazyHStack's tendency to skip/garble transitions on off-screen
                            // neighbors during id-driven `scrollPosition` jumps (autoplay).
                            HStack(spacing: CGFloat(config.itemSpacing)) {
                                ForEach(0 ..< pageCount, id: \.self) { index in
                                    let idx = realIndex(index)
                                    InlineCarouselItemImage(
                                        item: items[idx],
                                        width: geometry.itemWidth,
                                        height: geometry.height,
                                        cornerRadius: CGFloat(config.cornerRadius)
                                    )
                                    .contentShape(Rectangle())
                                    .onTapGesture { handleTap(idx) }
                                    .id(index)
                                }
                            }
                            .scrollTargetLayout()
                        }
                        // `.safeAreaPadding` (not content `.padding`) is the pattern
                        // `.scrollTargetBehavior(.viewAligned)` expects for peeking neighbors —
                        // content padding throws off the offset math for id-driven `scrollPosition`
                        // jumps (autoplay), leaving the view under-scrolled by ~one padding's worth
                        // until a manual drag re-settles it.
                        .safeAreaPadding(.horizontal, sidePadding)
                        .scrollPosition(id: $scrollPosition)
                        .scrollTargetBehavior(.viewAligned)
                    }
                }
                .frame(maxWidth: .infinity)
                .onAppear {
                    if scrollPosition == nil {
                        scrollPosition = loopEnabled ? loopClones : 0
                    }
                    startAutoPlay()
                }
                .onDisappear { stopAutoPlay() }
                .onChange(of: scrollPosition) { _, newValue in
                    guard let idx = newValue else { return }

                    if isRecentering {
                        isRecentering = false
                        return
                    }

                    let auto = autoAdvanced
                    autoAdvanced = false
                    stepGate.onStep(index: realIndex(idx), total: items.count, auto: auto)

                    // Landed on a boundary clone: silently jump to its real counterpart
                    // (no animation, no analytics) one runloop tick later — mutating
                    // `scrollPosition` synchronously within the same `onChange` that
                    // triggered it can race the in-flight scroll-view-aligned settle
                    // animation, which is what caused the old "stuck after autoplay"
                    // symptom.
                    if loopEnabled, idx < loopClones || idx >= loopClones + items.count {
                        let target = idx < loopClones ? idx + items.count : idx - items.count
                        isRecentering = true
                        DispatchQueue.main.async {
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                scrollPosition = target
                            }
                        }
                    }
                }

                let ind = config.indicator
                if ind.showIndicator && items.count > 1 {
                    HStack(spacing: CGFloat(ind.spacing)) {
                        ForEach(0 ..< items.count, id: \.self) { i in
                            let isActive = (currentIndex % items.count) == i
                            // Pill, not circle: the frame is 18x6 (13.5x4.5 inactive),
                            // and Circle would inscribe a small round dot instead.
                            Ellipse()
                                .fill(Color(hex: isActive ? ind.activeDotColor : ind.dotColor) ?? .gray)
                                .frame(
                                    width: CGFloat(isActive ? ind.dotWidth : ind.dotWidth * 0.75),
                                    height: CGFloat(isActive ? ind.dotHeight : ind.dotHeight * 0.75)
                                )
                        }
                    }
                    .padding(.top, 8)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                SDKInstance.shared.inlineReporter.reportClassicCarouselContainerClicked(payload)
            }
        } else {
            EmptyView()
        }
    }

    /// An item was tapped: record the click (1-based index) and open its deep link.
    private func handleTap(_ realIndex: Int) {
        guard ShieldPoint.pass(.carousel, .callback, payload) else { return }
        let item = items[realIndex]
        let actions = item.actions
        let reportedAction = actions.first?.resolved(with: variables)
        SDKInstance.shared.inlineReporter.reportCarouselStepClicked(
            payload: payload,
            itemIndex: realIndex + 1,
            action: reportedAction
        )
        Task {
            await SDKInstance.shared.executeActionFlow(
                actions,
                variables: variables,
                campaignKey: payload.campaignKey,
                localActionExecutor: LocalActionExecutor()
            )
        }
    }

    private func startAutoPlay() {
        guard config.autoPlay, items.count > 1 else { return }
        // Audit H-02/N-14: floor the timer — parse clamps to 500…600_000 ms,
        // and the sink floors again so a hand-built config cannot storm.
        let floor = Double(ClientLimits.carouselTimerFloorMs) / 1000
        let interval = max(TimeInterval(config.autoPlayInterval) / 1000, floor)
        let transitionDuration = TimeInterval(config.animationDuration) / 1000
        autoPlayTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated {  // trap-safe: a timer scheduled from the view's main actor
                guard ShieldPoint.pass(.carousel, .timer, payload) else { return }
                autoAdvanced = true
                let next = (scrollPosition ?? 0) + 1
                withAnimation(.easeInOut(duration: transitionDuration)) {
                    scrollPosition = loopEnabled ? next : min(next, pageCount - 1)
                }
            }
        }
    }

    private func stopAutoPlay() {
        autoPlayTimer?.invalidate()
        autoPlayTimer = nil
    }
}

private struct InlineCarouselItemImage: View {
    let item: CarouselItem
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        MediaImage(
            url: item.imageUrl,
            fit: MediaFit(authored: item.fit.rawValue),
            blurHash: item.placeholder?.stillBlurHash
        )
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

@available(iOS 16, *)
private struct InlineCarouselImageLayout: Layout {
    let config: InlineCarouselConfig

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let width = proposal.width ?? 0
        let geometry = resolveInlineCarouselImageGeometry(
            availableWidth: width,
            viewportFraction: config.viewportFraction,
            itemSpacing: config.itemSpacing,
            aspectRatio: config.aspectRatio,
            fixedHeight: config.height
        )
        return CGSize(width: width, height: geometry.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        subviews.first?.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

struct InlineCarouselImageGeometry: Equatable {
    let itemWidth: CGFloat
    let height: CGFloat
}

func resolveInlineCarouselImageGeometry(
    availableWidth: CGFloat,
    viewportFraction: Double,
    itemSpacing: Double,
    aspectRatio: Double,
    fixedHeight: Int
) -> InlineCarouselImageGeometry {
    let fraction = CGFloat(min(max(viewportFraction, 0.1), 1))
    let legacyItemWidth = availableWidth * fraction

    guard aspectRatio.isFinite, aspectRatio > 0 else {
        return InlineCarouselImageGeometry(
            itemWidth: legacyItemWidth,
            height: CGFloat(fixedHeight > 0 ? fixedHeight : 180)
        )
    }

    let spacing = itemSpacing.isFinite ? CGFloat(itemSpacing) : 12
    let visibleItemWidth = max(0, legacyItemWidth - spacing)
    return InlineCarouselImageGeometry(
        itemWidth: visibleItemWidth,
        height: visibleItemWidth / CGFloat(aspectRatio)
    )
}
