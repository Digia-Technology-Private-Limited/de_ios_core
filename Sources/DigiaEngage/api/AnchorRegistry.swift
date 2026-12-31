import Combine
import UIKit

enum AnchorUnavailableReason: String, Equatable {
    case detached
    case hidden
    case invalidGeometry = "invalid_geometry"
    case outsideViewport = "outside_viewport"
    case notReadyTimeout = "not_ready_timeout"
}

enum AnchorResolution: Equatable {
    case available(CGRect)
    case missing
    case unavailable(AnchorUnavailableReason)
}

enum AnchorGeometry {
    static func resolve(
        rect: CGRect,
        viewport: CGRect,
        isAttached: Bool,
        isVisible: Bool
    ) -> AnchorResolution {
        guard isAttached else { return .unavailable(.detached) }
        guard isVisible else { return .unavailable(.hidden) }
        guard rect.isFiniteAndPositive, viewport.isFiniteAndPositive else {
            return .unavailable(.invalidGeometry)
        }
        let intersection = rect.intersection(viewport)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else {
            return .unavailable(.outsideViewport)
        }
        return .available(rect)
    }

    static func resolveActive(
        modelRect: CGRect,
        presentationRect: CGRect?,
        viewport: CGRect,
        isAttached: Bool,
        isVisible: Bool
    ) -> AnchorResolution {
        let model = resolve(
            rect: modelRect,
            viewport: viewport,
            isAttached: isAttached,
            isVisible: isVisible
        )
        guard let presentationRect else { return model }
        let presentation = resolve(
            rect: presentationRect,
            viewport: viewport,
            isAttached: isAttached,
            isVisible: isVisible
        )
        return presentation == .unavailable(.invalidGeometry) ? model : presentation
    }
}

@MainActor
public final class AnchorRegistry: NSObject, ObservableObject {
    public static let shared = AnchorRegistry()

    /// Bumped whenever anchors change so observing views re-resolve their target.
    @Published public private(set) var version = 0

    private var viewRegistry: [String: [WeakBox]] = [:]
    private var rectRegistry: [String: CGRect] = [:]
    private var trackedRects: [String: CGRect] = [:]
    private var trackedCornerRadius: CGFloat?
    private var cornerRadii: [String: CGFloat] = [:]
    private var activeKey: String?
    private var activeAvailable: ((String) -> Void)?
    private var activeUnavailable: ((String, AnchorUnavailableReason) -> Void)?
    private var activeRemoved: ((String) -> Void)?
    private var activeAnchorWasAvailable = false
    private let activeViewSampler = ActiveAnchorSampler()
    private var readinessTask: Task<Void, Never>?
    /// Runs while the active step's `delayInMs` has not elapsed. Until then the
    /// anchor is neither sampled nor scrolled, and the readiness wait hasn't
    /// started (Android `GuideRenderer.kt` waits the same way).
    private var stepDelayTimer: Timer?
    private var stepDelayDeadline: Date?
    private var stepDelayMs = 0
    /// The step scrolls its anchor into view once; a user scroll after that is
    /// left alone.
    private var scrollPending = false

    /// Told each time an anchor key appears: it had no live view or rect
    /// before. Set once by `SDKInstance.shared`
    /// (see `setAnchorSeenHandler`) rather than reached for from here.
    private var onAnchorSeen: ((String) -> Void)?
    /// Told each time a registered anchor view becomes exposed (`ExposureMonitor`): a scroll into
    /// view, a return to its screen, the app becoming active. Set once by `SDKInstance.shared`.
    private var onAnchorExposed: ((String) -> Void)?
    private let exposureMonitor = ExposureMonitor.shared

    private override init() {
        super.init()
    }

    /// Installs the anchor-seen hook, then replays the anchors already
    /// registered: a host can register anchors before the SDK instance exists.
    func setAnchorSeenHandler(_ handler: @escaping (String) -> Void) {
        onAnchorSeen = handler
        for key in Set(viewRegistry.keys).union(rectRegistry.keys) {
            handler(key)
        }
    }

    func setAnchorExposedHandler(_ handler: @escaping (String) -> Void) {
        onAnchorExposed = handler
    }

    public func register(key: String, view: UIView, cornerRadius: CGFloat = 0) {
        let appeared = viewRegistry[key]?.contains(where: { $0.value != nil }) != true
            && rectRegistry[key] == nil
        viewRegistry[key] = viewRegistry[key, default: []]
            .filter { $0.value != nil && $0.value !== view } + [WeakBox(view, cornerRadius)]
        rectRegistry.removeValue(forKey: key)
        trackedRects.removeValue(forKey: key)
        if activeKey == key { trackedCornerRadius = nil }
        cornerRadii.removeValue(forKey: key)
        version &+= 1
        if appeared { onAnchorSeen?(key) }
        // Idempotent per (key, view): a host re-registering the same view keeps its exposure state.
        exposureMonitor.track(view, tag: Self.exposureTag(key)) { [weak self] in
            self?.onAnchorExposed?(key)
        }
        guard activeKey == key, !isInStepDelay else { return }
        if !activeAnchorWasAvailable { startReadinessTimeout(for: key) }
        startSampling(key: key)
    }

    public func register(key: String, rect: CGRect, cornerRadius: CGFloat = 0) {
        guard viewRegistry[key]?.contains(where: { $0.value != nil }) != true else { return }
        viewRegistry.removeValue(forKey: key)
        let appeared = rectRegistry[key] == nil
        rectRegistry[key] = rect
        trackedRects.removeValue(forKey: key)
        if activeKey == key { trackedCornerRadius = nil }
        cornerRadii[key] = cornerRadius
        version &+= 1
        if appeared { onAnchorSeen?(key) }
        guard activeKey == key, !isInStepDelay else { return }
        activeAnchorWasAvailable = false
        activeViewSampler.stop()
        startReadinessTimeout(for: key)
        validateStaticRect(key: key)
    }

    public func unregister(key: String) {
        remove(key: key)
    }

    public func unregister(key: String, view: UIView) {
        guard let views = viewRegistry[key], views.contains(where: { $0.value === view }) else {
            return
        }
        let remaining = views.filter { $0.value != nil && $0.value !== view }
        exposureMonitor.untrack(view, tag: Self.exposureTag(key))
        if remaining.isEmpty {
            viewRegistry.removeValue(forKey: key)
            rectRegistry.removeValue(forKey: key)
            cornerRadii.removeValue(forKey: key)
        } else {
            viewRegistry[key] = remaining
        }
        trackedRects.removeValue(forKey: key)
        version &+= 1
        guard activeKey == key else { return }
        // As Flutter's anchor dispose: the step's anchor left, whether or not
        // the step has shown yet. SDKInstance decides what that means.
        if !remaining.contains(where: { $0.value?.window != nil }) {
            notifyActiveAnchorRemovedNextTurn(key: key)
        }
        guard !isInStepDelay else { return }
        if remaining.isEmpty {
            activeAnchorWasAvailable = false
            startReadinessTimeout(for: key, failureReason: .detached)
        } else {
            startSampling(key: key)
        }
    }

    private func remove(key: String) {
        guard viewRegistry[key] != nil || rectRegistry[key] != nil else { return }
        untrackExposure(key: key)
        viewRegistry.removeValue(forKey: key)
        rectRegistry.removeValue(forKey: key)
        trackedRects.removeValue(forKey: key)
        cornerRadii.removeValue(forKey: key)
        version &+= 1
        guard activeKey == key else { return }
        // Same as the view path: the step's anchor left (A40, incl. during the delay).
        notifyActiveAnchorRemovedNextTurn(key: key)
        if !isInStepDelay {
            activeAnchorWasAvailable = false
            startReadinessTimeout(for: key, failureReason: .detached)
        }
    }

    public func getView(for key: String) -> UIView? {
        preferredViewBox(for: key)?.value
    }

    public func getRect(for key: String) -> CGRect? {
        if let rect = trackedRects[key] { return rect }
        if let view = getView(for: key) {
            return view.window.map { view.convert(view.bounds, to: $0) }
        }
        return rectRegistry[key]
    }

    public func getCornerRadius(for key: String) -> CGFloat {
        if activeKey == key, let trackedCornerRadius { return trackedCornerRadius }
        return preferredViewBox(for: key)?.cornerRadius ?? cornerRadii[key] ?? 0
    }

    public func find(_ key: String) -> CGRect? {
        getRect(for: key)
    }

    func isRegistered(_ key: String) -> Bool {
        viewRegistry[key]?.contains(where: { $0.value?.window != nil }) == true
            || rectRegistry[key] != nil
    }

    @discardableResult
    func scrollToVisible(_ key: String) -> Bool {
        for view in viewRegistry[key]?.compactMap(\.value) ?? [] {
            switch ActiveAnchorSampler.resolve(view: view) {
            case .available, .unavailable(.outsideViewport):
                break
            case .missing, .unavailable:
                continue
            }
            var ancestor = view.superview
            while let current = ancestor {
                if let scrollView = current as? UIScrollView {
                    scrollView.scrollRectToVisible(
                        view.convert(view.bounds, to: scrollView),
                        animated: false
                    )
                    scrollView.layoutIfNeeded()
                    // The presentation layer only catches up when this
                    // transaction commits, so judge the scroll by the model.
                    if case .available = ActiveAnchorSampler.resolve(
                        view: view,
                        usePresentation: false
                    ) { return true }
                }
                ancestor = current.superview
            }
        }
        return false
    }

    /// Whether `key` is on screen now, scrolling it into view first when it is
    /// only outside the viewport. Uses `scrollToVisible`'s answer, because a
    /// fresh `resolution(for:)` still sees the pre-scroll presentation layer.
    func isOnScreenScrollingIfNeeded(_ key: String) -> Bool {
        switch resolution(for: key) {
        case .available:
            return true
        case .unavailable(.outsideViewport):
            return scrollToVisible(key)
        case .missing, .unavailable:
            return false
        }
    }

    private func preferredViewBox(for key: String) -> WeakBox? {
        let boxes = viewRegistry[key]?.filter { $0.value != nil } ?? []
        return boxes.first {
            guard let view = $0.value else { return false }
            if case .available = ActiveAnchorSampler.resolve(view: view) { return true }
            return false
        } ?? boxes.first
    }

    func resolution(for key: String) -> AnchorResolution {
        if let views = viewRegistry[key] {
            var unavailable: AnchorResolution = .unavailable(.detached)
            for box in views {
                guard let view = box.value else { continue }
                let resolution = ActiveAnchorSampler.resolve(view: view)
                if case .available = resolution { return resolution }
                unavailable = resolution
            }
            return unavailable
        }
        guard let rect = rectRegistry[key] else { return .missing }
        guard let window = ViewControllerUtil.keyWindow() else {
            return .unavailable(.detached)
        }
        return AnchorGeometry.resolve(
            rect: rect,
            viewport: window.bounds,
            isAttached: true,
            isVisible: true
        )
    }

    func availableRect(for key: String) -> CGRect? {
        if let rect = trackedRects[key] { return rect }
        guard case let .available(rect) = resolution(for: key) else { return nil }
        return rect
    }

    /// Tracks the step's anchor. With `delayMs`, sampling, scrolling and the
    /// readiness wait start only once the delay has elapsed; a removal is still
    /// reported during it.
    func track(
        key: String?,
        delayMs: Int = 0,
        onAvailable: @escaping (String) -> Void,
        onUnavailable: @escaping (String, AnchorUnavailableReason) -> Void,
        onRemoved: ((String) -> Void)? = nil
    ) {
        stopTracking()
        guard let key else { return }
        activeKey = key
        activeAvailable = onAvailable
        activeUnavailable = onUnavailable
        activeRemoved = onRemoved
        activeAnchorWasAvailable = false
        scrollPending = true
        guard delayMs > 0 else {
            startWatching(key: key)
            return
        }
        stepDelayMs = delayMs
        stepDelayDeadline = Date().addingTimeInterval(TimeInterval(delayMs) / 1_000)
        // A run-loop timer, like the sampler's display link.
        let timer = Timer(timeInterval: TimeInterval(delayMs) / 1_000, repeats: false) {
            [weak self] _ in
            MainActor.assumeIsolated {  // trap-safe: the timer is on RunLoop.main
                guard let self, self.activeKey == key else { return }
                self.stepDelayTimer = nil
                self.startWatching(key: key)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        stepDelayTimer = timer
    }

    /// Milliseconds left of the tracked step's delay for `key`: nil when `key` isn't
    /// tracked with a delay, zero once it has elapsed. The overlay counts its
    /// own delay from the step's start with this, not from when the anchor
    /// first became available.
    func remainingStepDelayMs(for key: String?) -> Int? {
        guard let key, activeKey == key, let stepDelayDeadline else { return nil }
        let remaining = stepDelayDeadline.timeIntervalSinceNow * 1_000
        // Audit P0-10: cap before Int(). A saturated stepDelayMs (Int.max from
        // an old unclamped parse) makes Double(stepDelayMs) exactly 2^63, and
        // `remaining` rounds up to 2^63 — Int(2^63) traps. 9e15 ms (≈285 years)
        // is unreachable and converts exactly.
        return Int(min(max(0, remaining), Double(stepDelayMs), 9e15))  // trap-safe: clamped to 0...9e15
    }

    private var isInStepDelay: Bool { stepDelayTimer != nil }

    private func startWatching(key: String) {
        startReadinessTimeout(for: key)

        if viewRegistry[key]?.isEmpty == false {
            startSampling(key: key)
        } else if rectRegistry[key] != nil {
            validateStaticRect(key: key)
        }
    }

    func stopTracking() {
        if let activeKey { trackedRects.removeValue(forKey: activeKey) }
        activeViewSampler.stop()
        readinessTask?.cancel()
        readinessTask = nil
        stepDelayTimer?.invalidate()
        stepDelayTimer = nil
        stepDelayDeadline = nil
        stepDelayMs = 0
        scrollPending = false
        activeKey = nil
        activeAvailable = nil
        activeUnavailable = nil
        activeRemoved = nil
        activeAnchorWasAvailable = false
        trackedCornerRadius = nil
    }

    /// The anchor hosting the visible step left its window. As on Flutter, the
    /// guide is told one turn later, not during the host's teardown, and only
    /// if no view for the key came back in the meantime.
    private func notifyActiveAnchorRemovedNextTurn(key: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activeKey == key, !self.isRegistered(key) else { return }
            let callback = self.activeRemoved
            self.stopTracking()
            callback?(key)
        }
    }

    private static func exposureTag(_ key: String) -> String { "anchor:\(key)" }

    private func untrackExposure(key: String) {
        for view in viewRegistry[key]?.compactMap(\.value) ?? [] {
            exposureMonitor.untrack(view, tag: Self.exposureTag(key))
        }
    }

    func resetForTesting() {
        stopTracking()
        for key in viewRegistry.keys { untrackExposure(key: key) }
        viewRegistry.removeAll()
        rectRegistry.removeAll()
        trackedRects.removeAll()
        cornerRadii.removeAll()
        version &+= 1
    }

    private func startSampling(key: String) {
        activeViewSampler.start(resolve: { [weak self] in
            self?.resolution(for: key) ?? .missing
        }) { [weak self] resolution in
            guard self?.activeKey == key else { return }
            self?.updateTrackedRect(for: key, resolution: resolution)
        }
    }

    private func updateTrackedRect(for key: String, resolution: AnchorResolution) {
        switch resolution {
        case let .available(rect):
            markActiveAnchorAvailable()
            let cornerRadius = preferredViewBox(for: key)?.cornerRadius ?? cornerRadii[key] ?? 0
            let cornerRadiusChanged = trackedCornerRadius.map {
                abs($0 - cornerRadius) >= 0.05
            } ?? true
            trackedCornerRadius = cornerRadius
            if trackedRects[key].map({ approximatelyEqual($0, rect) }) != true
                || cornerRadiusChanged
            {
                trackedRects[key] = rect
                version &+= 1
            }
        case .unavailable(.detached), .missing:
            if activeAnchorWasAvailable {
                activeAnchorWasAvailable = false
                startReadinessTimeout(for: key, failureReason: .detached)
            }
        case let .unavailable(reason):
            if activeAnchorWasAvailable {
                failActiveAnchor(key: key, reason: reason)
            } else if reason == .outsideViewport, scrollPending {
                // Before the step shows: bring an off-screen anchor into view
                // through its scroll-view ancestors, once. The next sample sees it.
                if scrollToVisible(key) { scrollPending = false }
            }
        }
    }

    private func validateStaticRect(key: String) {
        switch resolution(for: key) {
        case .available:
            markActiveAnchorAvailable()
        case let .unavailable(reason):
            if activeAnchorWasAvailable {
                failActiveAnchor(key: key, reason: reason)
            }
        case .missing:
            break
        }
    }

    /// Test-only: replaces `Task.sleep` in `startReadinessTimeout` when the
    /// anchor is `.missing` (never registered) so missing-anchor watchdogs run
    /// on a fake clock without racing real-time auto-scrolls.
    @MainActor static var readinessSleepForTesting: ((UInt64) async throws -> Void)?

    private func startReadinessTimeout(
        for key: String,
        failureReason: AnchorUnavailableReason = .notReadyTimeout
    ) {
        guard readinessTask == nil else { return }
        let useFakeClock: Bool
        if case .missing = resolution(for: key), Self.readinessSleepForTesting != nil {
            useFakeClock = true
        } else {
            useFakeClock = false
        }
        readinessTask = Task { [weak self] in
            do {
                if useFakeClock, let sleep = Self.readinessSleepForTesting {
                    try await sleep(2_000_000_000)
                } else {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                }
            } catch { return }
            guard !Task.isCancelled, let self, self.activeKey == key,
                  !self.activeAnchorWasAvailable
            else { return }
            self.failActiveAnchor(key: key, reason: failureReason)
        }
    }

    private func markActiveAnchorAvailable() {
        guard !activeAnchorWasAvailable else { return }
        activeAnchorWasAvailable = true
        readinessTask?.cancel()
        readinessTask = nil
        if let activeKey { activeAvailable?(activeKey) }
    }

    private func failActiveAnchor(key: String, reason: AnchorUnavailableReason) {
        guard activeKey == key else { return }
        let callback = activeUnavailable
        stopTracking()
        callback?(key, reason)
    }

    private func approximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) < 0.05
            && abs(lhs.origin.y - rhs.origin.y) < 0.05
            && abs(lhs.size.width - rhs.size.width) < 0.05
            && abs(lhs.size.height - rhs.size.height) < 0.05
    }
}

@MainActor
private final class ActiveAnchorSampler: NSObject {
    private var resolve: (() -> AnchorResolution)?
    private var displayLink: CADisplayLink?
    private var onSample: ((AnchorResolution) -> Void)?

    func start(
        resolve: @escaping () -> AnchorResolution,
        onSample: @escaping (AnchorResolution) -> Void
    ) {
        stop()
        self.resolve = resolve
        self.onSample = onSample
        sample()
        guard self.resolve != nil, self.onSample != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(sample))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        resolve = nil
        onSample = nil
    }

    @objc private func sample() {
        onSample?(resolve?() ?? .unavailable(.detached))
    }

    static func resolve(view: UIView, usePresentation: Bool = true) -> AnchorResolution {
        guard let window = view.window else { return .unavailable(.detached) }
        let modelRect = view.convert(view.bounds, to: window)
        let destinationLayer = window.layer.presentation() ?? window.layer
        let presentationRect = view.layer.presentation().map {
            $0.convert($0.bounds, to: destinationLayer)
        }
        let visible = isVisible(view)
        let model = resolve(
            rect: modelRect,
            viewport: window.bounds,
            isVisible: visible,
            intersectsVisibleAncestors: intersectsVisibleAncestors(
                view,
                rect: modelRect,
                window: window,
                usePresentationLayers: false
            )
        )
        guard usePresentation, let presentationRect else { return model }
        let presentation = resolve(
            rect: presentationRect,
            viewport: window.bounds,
            isVisible: visible,
            intersectsVisibleAncestors: intersectsVisibleAncestors(
                view,
                rect: presentationRect,
                window: window,
                usePresentationLayers: true
            )
        )
        return presentation == .unavailable(.invalidGeometry) ? model : presentation
    }

    private static func resolve(
        rect: CGRect,
        viewport: CGRect,
        isVisible: Bool,
        intersectsVisibleAncestors: Bool
    ) -> AnchorResolution {
        guard intersectsVisibleAncestors else { return .unavailable(.outsideViewport) }
        return AnchorGeometry.resolve(
            rect: rect,
            viewport: viewport,
            isAttached: true,
            isVisible: isVisible
        )
    }

    private static func intersectsVisibleAncestors(
        _ view: UIView,
        rect: CGRect,
        window: UIWindow,
        usePresentationLayers: Bool
    ) -> Bool {
        var visibleRect = rect
        var ancestor = view.superview
        let destinationLayer = window.layer.presentation() ?? window.layer
        while let current = ancestor {
            let presentationLayer = usePresentationLayers ? current.layer.presentation() : nil
            let bounds = presentationLayer?.bounds ?? current.bounds
            guard bounds.isFiniteAndPositive else { return false }
            if current.clipsToBounds {
                let clipRect = if let presentationLayer {
                    presentationLayer.convert(bounds, to: destinationLayer)
                } else {
                    current.convert(current.bounds, to: window)
                }
                visibleRect = visibleRect.intersection(clipRect)
                guard visibleRect.isFiniteAndPositive else { return false }
            }
            if current === window { break }
            ancestor = current.superview
        }
        return true
    }

    private static func isVisible(_ view: UIView) -> Bool {
        var candidate: UIView? = view
        while let current = candidate {
            let opacity = current.layer.presentation()?.opacity ?? current.layer.opacity
            if current.isHidden || opacity <= 0 { return false }
            candidate = current.superview
        }
        return true
    }
}

private final class WeakBox {
    weak var value: UIView?
    let cornerRadius: CGFloat

    init(_ value: UIView, _ cornerRadius: CGFloat) {
        self.value = value
        self.cornerRadius = cornerRadius
    }
}

private extension CGRect {
    var isFiniteAndPositive: Bool {
        minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite
            && width > 0 && height > 0
    }
}
