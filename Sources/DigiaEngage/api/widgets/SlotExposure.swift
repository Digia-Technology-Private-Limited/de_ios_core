import SwiftUI
import UIKit

/// Share of the slot that must be on screen for it to count as exposed.
private let exposedFraction: CGFloat = 0.5

/// Sends carousel Step Viewed for the slide on display, only while the slot is exposed. One gate
/// lives per slot, so a re-show of the same slide is quiet. A new payload starts over.
@MainActor
final class CarouselStepGate {
    var payload: CEPTriggerPayload {
        didSet {
            guard payload != oldValue else { return }
            sentIndex = -1
            send()
        }
    }
    private var index = -1
    private var total = 0
    private var auto = false
    private var sentIndex = -1

    init(payload: CEPTriggerPayload) {
        self.payload = payload
    }

    var exposed = false {
        didSet {
            // A slide reached while hidden was not seen to autoplay in.
            auto = false
            send()
        }
    }

    func onStep(index: Int, total: Int, auto: Bool) {
        self.index = index
        self.total = total
        self.auto = auto
        send()
    }

    private func send() {
        guard exposed, index >= 0, index != sentIndex else { return }
        sentIndex = index
        SDKInstance.shared.inlineReporter.reportCarouselStepViewed(
            payload: payload, itemIndex: index + 1, itemTotal: total, auto: auto
        )
    }
}

/// Holds one `CarouselStepGate` for the content and drives it from the slot's exposure.
@MainActor
struct CarouselStepScope<Content: View>: View {
    @State private var gate: CarouselStepGate
    private let payload: CEPTriggerPayload
    private let content: (CarouselStepGate) -> Content

    init(payload: CEPTriggerPayload, @ViewBuilder content: @escaping (CarouselStepGate) -> Content) {
        _gate = State(initialValue: CarouselStepGate(payload: payload))
        self.payload = payload
        self.content = content
    }

    var body: some View {
        content(gate)
            .background(SlotExposureReader(onChange: { [gate] in gate.exposed = $0 }))
            .onChange(of: payload) { [gate] in gate.payload = $0 }
    }
}

/// Reports whether the slot is exposed: the app is active, the slot is in a window with no hidden
/// ancestor, and at least half of what it can show lies inside every clipping ancestor and the window.
struct SlotExposureReader: UIViewRepresentable {
    let onChange: (Bool) -> Void
    /// Playback readers (D24-3): the app counts as in front until it enters the background, so a Control Center or notification
    /// shade pull (resign-active only) keeps the slot's turn. The carousel's Step Viewed gate keeps the default, which is the
    /// analytics rule: exposed only while the app is active.
    var staysThroughInactive = false
    var onSafeAreaChange: ((UIEdgeInsets) -> Void)?

    func makeUIView(context _: Context) -> SlotExposureView {
        let view = SlotExposureView(staysThroughInactive: staysThroughInactive)
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        view.onSafeAreaChange = onSafeAreaChange
        return view
    }

    func updateUIView(_ view: SlotExposureView, context _: Context) {
        view.onChange = onChange
        view.onSafeAreaChange = onSafeAreaChange
        view.check()
    }
}

/// The exposure rule on areas alone (no window): at least half of what the slot can ever show is on screen. `reachableArea` is the
/// slot cut by the clips that hold still relative to it (a host that gives it less room than its natural height, as the React
/// Native container does), not its full area, or such a slot could never reach half; a scroll view's clip is not one of them
/// (it moves with the scroll), so a slot half scrolled out stays unexposed. A slot taller than the screen counts at half the screen.
enum SlotExposureGeometry {
    static func isExposed(visibleArea: CGFloat, reachableArea: CGFloat, windowArea: CGFloat) -> Bool {
        visibleArea > 0 && visibleArea >= min(reachableArea, windowArea) * exposedFraction
    }
}

final class SlotExposureView: UIView {
    var onChange: ((Bool) -> Void)?
    var onSafeAreaChange: ((UIEdgeInsets) -> Void)?
    private var reportedSafeArea: UIEdgeInsets?
    private var exposed = false
    private var scrollObservations: [NSKeyValueObservation] = []

    private let staysThroughInactive: Bool
    /// The app's state, read here only; a test sets it to stand for a shade pull (`.inactive`) or the background.
    static var applicationState: () -> UIApplication.State = { UIApplication.shared.applicationState }

    init(staysThroughInactive: Bool = false) {
        self.staysThroughInactive = staysThroughInactive
        super.init(frame: .zero)
        let center = NotificationCenter.default
        var names = [UIApplication.didBecomeActiveNotification, UIApplication.willResignActiveNotification]
        if staysThroughInactive { names.append(UIApplication.didEnterBackgroundNotification) }
        for name in names {
            center.addObserver(self, selector: #selector(applicationStateChanged), name: name, object: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    // willResignActive arrives before applicationState changes, so read the state on the next turn.
    @objc private func applicationStateChanged() {
        DispatchQueue.main.async { [weak self] in self?.check() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        observeAncestorScrollViews()
        check()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        check()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        if onSafeAreaChange != nil { check() }
    }

    func check() {
        if let window, onSafeAreaChange != nil {
            let next = slotSafeAreaOverlap(
                slot: convert(bounds, to: window), window: window.bounds, insets: window.safeAreaInsets)
            if next != reportedSafeArea {
                reportedSafeArea = next
                DispatchQueue.main.async { [weak self] in self?.onSafeAreaChange?(next) }
            }
        }
        let state = Self.applicationState()
        let next = (staysThroughInactive ? state != .background : state == .active) && isHalfVisible()
        guard next != exposed else { return }
        exposed = next
        // The callback is held, not the view: a view released with the slot (the host keeps the old tree alive, or tears it down at
        // once) must still report that it left, or its owner keeps a turn the view no longer deserves.
        let report = onChange
        DispatchQueue.main.async { report?(next) }
    }

    private func isHalfVisible() -> Bool {
        guard let window, bounds.width > 0, bounds.height > 0 else { return false }
        let slot = convert(bounds, to: window)
        var visible = slot.intersection(window.bounds)
        // What the slot can ever show: its rect cut by the clips that hold still relative to it. A clip above a scroll view moves
        // against the slot as it scrolls, so it (and the scroll view's own clip) cuts what is on screen, never this.
        var reachable = slot
        var scrolls = false
        var ancestor: UIView? = self
        while let view = ancestor {
            if view.isHidden { return false }
            if view is UIScrollView { scrolls = true }
            if view.clipsToBounds {
                let clip = view.convert(view.bounds, to: window)
                visible = visible.intersection(clip)
                if !scrolls { reachable = reachable.intersection(clip) }
            }
            ancestor = view.superview
        }
        guard !visible.isNull, !visible.isEmpty, !reachable.isNull else { return false }
        return SlotExposureGeometry.isExposed(
            visibleArea: visible.width * visible.height,
            reachableArea: reachable.width * reachable.height,
            windowArea: window.bounds.width * window.bounds.height)
    }

    private func observeAncestorScrollViews() {
        scrollObservations.removeAll()
        var ancestor = superview
        while let view = ancestor {
            if let scrollView = view as? UIScrollView {
                scrollObservations.append(scrollView.observe(\.contentOffset) { [weak self] _, _ in
                    Task { @MainActor in self?.check() }
                })
            }
            ancestor = view.superview
        }
    }
}

/// Only the system-covered part of the slot is inset. An ancestor's scroll clip never moves its controls.
func slotSafeAreaOverlap(slot: CGRect, window: CGRect, insets: UIEdgeInsets) -> UIEdgeInsets {
    let visible = slot.intersection(window)
    guard !visible.isEmpty, !visible.isNull else { return .zero }
    return UIEdgeInsets(
        top: min(max(window.minY + insets.top - visible.minY, 0), visible.height),
        left: min(max(window.minX + insets.left - visible.minX, 0), visible.width),
        bottom: min(max(visible.maxY - window.maxY + insets.bottom, 0), visible.height),
        right: min(max(visible.maxX - window.maxX + insets.right, 0), visible.width))
}
