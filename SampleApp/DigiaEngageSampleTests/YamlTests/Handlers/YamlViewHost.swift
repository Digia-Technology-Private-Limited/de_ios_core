import Combine
import UIKit
@testable import DigiaEngage

/// `useViewHost`: the app is built from classic UIKit views and mounts the SDK through its View API
/// (`DigiaHostView`, `DigiaSlotView`, `DigiaAnchorView`, `digiaScreen`). Mirrors Android's View-host mode.
let yamlViewHostHandlers: [String: YamlHandler] = [
    "useViewHost": { world, _ in
        guard !world.launched, world.window == nil else {
            throw YamlTestFailure(
                "useViewHost: the app is already running", expected: "useViewHost before the first launchApp",
                line: world.step.line)
        }
        world.useViewHost = true
    },
]

/// The app's one screen in the View host: "App home", then the mounted slots and anchors top to bottom, as
/// `YamlHostHome` lays them out, and a `DigiaHostView` as the last, full-screen subview while the host is mounted.
/// Once something is mounted below the fold, the column moves into a `UIScrollView` and each below-fold item is
/// drawn under a 1500 pt spacer, as `YamlHostHome` does; until then the screen is unchanged.
@MainActor
final class YamlViewHostScreen: UIViewController {
    private let mounts: YamlHostMounts
    private let topInset: CGFloat
    private let column = UIStackView()
    private var views: [YamlHostMounts.Item: UIView] = [:]
    /// Each below-fold item's spacer and view.
    private var belowFoldViews: [YamlHostMounts.Item: [UIView]] = [:]
    private var scroll: UIScrollView?
    private var observation: AnyCancellable?
    private var belowFoldObservation: AnyCancellable?
    private(set) var host: DigiaHostView?

    init(mounts: YamlHostMounts, topInset: CGFloat = 0, withHost: Bool) {
        self.mounts = mounts
        self.topInset = topInset
        super.init(nibName: nil, bundle: nil)
        if withHost { host = DigiaHostView(frame: .zero) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        column.axis = .vertical
        column.alignment = .fill
        column.spacing = 0
        column.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: view.topAnchor, constant: topInset),
            column.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        column.addArrangedSubview(Self.label("App home"))
        observation = mounts.$items.sink { [weak self] items in self?.show(items) }
        belowFoldObservation = mounts.$belowFold.sink { [weak self] items in self?.showBelowFold(items) }
        if let host { attach(host) }
    }

    /// Adds the host view as the last, full-screen subview, as the SDK's docs tell an app to.
    func mountHost() {
        guard host == nil else { return }
        let host = DigiaHostView(frame: .zero)
        self.host = host
        attach(host)
    }

    /// The host view a `DigiaHostViewController` around this screen put up: `unmountHost` takes it down.
    func adoptHost(_ host: DigiaHostView?) {
        self.host = host
    }

    func unmountHost() {
        host?.removeFromSuperview()
        host = nil
    }

    private func attach(_ host: DigiaHostView) {
        host.frame = view.bounds
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host)
    }

    /// Keeps the views of items still mounted (a slot or anchor that stays is not a new appearance).
    private func show(_ items: [YamlHostMounts.Item]) {
        for (item, view) in views where !items.contains(item) {
            view.removeFromSuperview()
            views[item] = nil
        }
        for (index, item) in items.enumerated() {
            let view = views[item] ?? make(item)
            views[item] = view
            column.insertArrangedSubview(view, at: index + 1)
        }
        view.layoutIfNeeded()
    }

    /// Below-fold items go after every above-fold item, each under its own spacer.
    private func showBelowFold(_ items: [YamlHostMounts.Item]) {
        for (item, views) in belowFoldViews where !items.contains(item) {
            views.forEach { $0.removeFromSuperview() }
            belowFoldViews[item] = nil
        }
        guard !items.isEmpty else { return }
        embedInScrollView()
        for item in items where belowFoldViews[item] == nil {
            let spacer = UIView()
            spacer.heightAnchor.constraint(equalToConstant: 1500).isActive = true
            let view = make(item)
            column.addArrangedSubview(spacer)
            column.addArrangedSubview(view)
            belowFoldViews[item] = [spacer, view]
        }
        view.layoutIfNeeded()
    }

    /// Moves the column into a vertical scroll view filling the screen, under the host view.
    private func embedInScrollView() {
        guard scroll == nil else { return }
        let scroll = UIScrollView()
        self.scroll = scroll
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentInsetAdjustmentBehavior = .never
        column.removeFromSuperview()
        if let host, host.superview === view {
            view.insertSubview(scroll, belowSubview: host)
        } else {
            view.addSubview(scroll)
        }
        scroll.addSubview(column)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor, constant: topInset),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            column.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            column.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            column.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            column.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])
    }

    private func make(_ item: YamlHostMounts.Item) -> UIView {
        if item.kind == "slot" {
            let slot = DigiaSlotView()
            slot.placementKey = item.key
            slot.accessibilityIdentifier = "slot:\(item.key)"
            return slot
        }
        let anchor = DigiaAnchorView()
        let content = Self.label("anchor \(item.key)")
        // The app's own tap handler counts the taps that reach it (assertAnchorTapped).
        content.isUserInteractionEnabled = true
        content.addGestureRecognizer(YamlTapCounter(mounts: mounts, key: item.key))
        anchor.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: anchor.topAnchor),
            content.bottomAnchor.constraint(equalTo: anchor.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: anchor.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: anchor.trailingAnchor),
        ])
        anchor.anchorKey = item.key
        return anchor
    }

    private static func label(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = UIFont(name: "Roboto", size: 14) ?? .systemFont(ofSize: 14)
        label.heightAnchor.constraint(equalToConstant: 40).isActive = true
        return label
    }
}

private final class YamlTapCounter: UITapGestureRecognizer {
    private weak var mounts: YamlHostMounts?
    private let key: String

    init(mounts: YamlHostMounts, key: String) {
        self.mounts = mounts
        self.key = key
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(tapped))
    }

    @objc private func tapped() { mounts?.anchorTaps[key, default: 0] += 1 }
}

/// The `YamlViewHostScreen` in the current window, when the test uses the View host.
@MainActor func yamlViewHostScreen(_ world: YamlWorld) -> YamlViewHostScreen? {
    guard world.useViewHost else { return nil }
    func find(_ controller: UIViewController?) -> YamlViewHostScreen? {
        guard let controller else { return nil }
        if let screen = controller as? YamlViewHostScreen { return screen }
        for child in controller.children { if let found = find(child) { return found } }
        return nil
    }
    return find(world.window?.rootViewController)
}
