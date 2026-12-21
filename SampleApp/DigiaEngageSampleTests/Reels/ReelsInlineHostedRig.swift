import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

/// A reels inline entry (an `inSlot` preview or a `canvas` card with the rail) in a real `DigiaHost` of the sample app,
/// through the real SDK: the campaign is parsed from JSON, delivered, shown in a `DigiaSlot`, and its reels play a local
/// movie. For the hosted touch tests and the visual probe (reels plan I8).
@MainActor
final class ReelsInlineHostedRig {
    static let campaignKey = "reels_inline_hosted"
    static let slotKey = "home_slot"
    static let secondCampaignKey = "reels_inline_hosted_b"
    static let secondSlotKey = "home_slot_b"

    /// Where the slot sits (D16 nested scrolling): bare in the window, or inside a scroll view of the host app.
    enum Host {
        case plain
        /// A SwiftUI `ScrollView`: 300 pt above the slot, 1500 pt below it.
        case swiftUIScroll
        /// A UIKit vertical `UIScrollView` with the same layout.
        case uiKitScroll
        /// A UIKit horizontal paging `UIScrollView`: the slot is on its first page, a second page follows.
        case horizontalPager
        /// Two slots, 300 pt high each, one above the other, in the window (the pool cap and the slot turn).
        case twoSlots
        /// The slot in the window, which the test removes and puts back through ``ReelsSlotToggle`` (a host that really tears
        /// the slot down: a navigation push, a tab switch of a React Native screen).
        case toggled(ReelsSlotToggle)
        /// A SwiftUI `ScrollView` with the slot `offset` pt below the visible area and 1500 pt of content after it.
        case belowTheFold(CGFloat)
    }

    /// A network class for the slot's metered rule (nil: the real one).
    private final class FixedNetwork: SlowNetworkSource, @unchecked Sendable {
        let isSlow = false
        let isMetered: Bool
        init(metered: Bool) { isMetered = metered }
    }

    let harness: SdkHarness
    let folder: URL
    let style: String
    /// The Reduce Motion reader the rig replaced, put back by ``tearDown()`` (D24-r1-19): the seam is global.
    private let previousReduceMotion = ReelsPagerViewController.reduceMotion
    var sdk: SDKInstance { harness.sdk }
    var surface: ReelsSurface { sdk.reelsSurface }
    var pool: VideoPlayerPool { MediaServices.current.videoPool }
    var window: UIWindow { harness.window }

    init(
        style: String, count: Int = 3, poster: Bool = false, host: Host = .plain, metered: Bool? = nil,
        startMuted: Bool = true, overlay: CampaignCanvas? = nil, imageAt: Set<Int> = [],
        slotEntry: [String: Any] = [:], chrome: [String: Any]? = nil, volume: (any VolumeObserving)? = nil
    ) async throws {
        self.style = style
        // The simulator of the automation runs with Reduce Motion on, which makes a requested move jump (D22b): the hosted tests pin the
        // sliding move, as it is on a phone with the setting off (the one test of the jump sets its own).
        ReelsPagerViewController.reduceMotion = { false }
        let workspace = try #require(FixtureLoader.workspaceURL())
        let assets = workspace.appendingPathComponent("testkit/mock-server/assets")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reels-inline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.folder = folder
        let videos = try (0 ..< count).map { index in
            let target = folder.appendingPathComponent("reel-\(index).mp4")
            try FileManager.default.copyItem(at: assets.appendingPathComponent("movie.mp4"), to: target)
            return target.absoluteString
        }
        let posterUrl = poster ? assets.appendingPathComponent("strawberry.jpg").absoluteString : nil
        harness = try await SdkHarness.start(campaigns: [])
        let network = metered.map { FixedNetwork(metered: $0) }
        func slot(_ key: String) -> AnyView {
            let view = DigiaSlot(key).environment(\.volumeObserver, volume ?? SystemVolumeObserver())
            return network.map { AnyView(view.environment(\.storySlowNetwork, $0)) } ?? AnyView(view)
        }
        switch host {
        case .plain:
            try harness.mount { slot(Self.slotKey) }
        case .swiftUIScroll:
            try harness.mount {
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 300)
                        slot(Self.slotKey)
                        Color.clear.frame(height: 1500)
                    }
                }
            }
        case .uiKitScroll, .horizontalPager:
            let horizontal: Bool
            if case .horizontalPager = host { horizontal = true } else { horizontal = false }
            try harness.mount { SlotScrollHost(horizontal: horizontal, content: slot(Self.slotKey)).ignoresSafeArea() }
        case let .toggled(toggle):
            try harness.mount { ReelsToggledSlotHost(toggle: toggle, content: slot(Self.slotKey)) }
        case let .belowTheFold(offset):
            try harness.mount {
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: offset)
                        slot(Self.slotKey)
                        Color.clear.frame(height: 1500)
                    }
                }
            }
        case .twoSlots:
            try harness.mount {
                VStack(spacing: 0) {
                    slot(Self.slotKey).frame(height: 300)
                    slot(Self.secondSlotKey).frame(height: 300)
                    Spacer(minLength: 0)
                }
            }
        }
        let picture = assets.appendingPathComponent("strawberry.jpg").absoluteString
        var campaigns = [try Self.campaign(
            style: style, videos: videos, poster: posterUrl, startMuted: startMuted, overlay: overlay,
            imageAt: imageAt, picture: picture, slotEntry: slotEntry, chrome: chrome)]
        if case .twoSlots = host {
            campaigns.append(
                try Self.campaign(
                    style: style, videos: videos, poster: posterUrl, startMuted: startMuted, overlay: overlay,
                    key: Self.secondCampaignKey, slotKey: Self.secondSlotKey))
        }
        sdk.setCampaignsForTesting(campaigns)
    }

    /// The campaign, parsed as the SDK parses it (with `https` links, which the parser requires), then pointed at the
    /// local files.
    private static func campaign(
        style: String, videos: [String], poster: String?, startMuted: Bool = true, overlay: CampaignCanvas? = nil,
        key: String = campaignKey, slotKey: String = slotKey, imageAt: Set<Int> = [], picture: String = "",
        slotEntry: [String: Any] = [:], chrome: [String: Any]? = nil
    ) throws -> CampaignModel {
        var template: [String: Any] = [
            "templateType": "reels", "slotKey": slotKey,
            // `slotEntry`: the inSlot entry's own fields (D17: `canvasHeight`, `designWidth`).
            "entry": ["kind": "inline", "inlineStyle": style == "inSlot" ? "inSlot" : "canvas"].merging(slotEntry) { _, new in new },
            "player": ["startMuted": startMuted],
            "reels": videos.indices.map { ["id": "r\($0)", "videoUrl": "https://cdn.test/\($0).mp4"] },
        ]
        if let chrome { template["chrome"] = chrome }
        if style == "canvas" || style == "canvasButton" {
            // `canvasButton`: the rail is off and a button opens reel 3 (`Action.openReels { index: 2 }`).
            let railOn = style == "canvas"
            var children: [[String: Any]] = [
                [
                    "kind": "widget", "id": "rail", "rect": ["x": 0, "y": 0, "width": 1, "height": 1],
                    "widget": [
                        "type": "digia/reelsRail",
                        "props": ["showRail": railOn, "cardAspectRatio": 0.5625, "cardSpacing": 12, "cardCornerRadius": 12],
                    ],
                ]
            ]
            if !railOn {
                children.append([
                    "kind": "widget", "id": "watch_reel_3", "rect": ["x": 0.05, "y": 0.55, "width": 0.9, "height": 0.3],
                    "widget": [
                        "type": "digia/button",
                        "props": [
                            "isPrimary": true,
                            "style": ["variant": "fill", "fill": ["type": "solid", "color": "#4945FF"]],
                            "cornerRadius": 8,
                            "label": ["spans": [["text": "Watch reel 3", "typography": ["fontSize": 14, "fontWeight": 600], "color": "#FFFFFF"]]],
                            "onClick": ["steps": [["type": "Action.openReels", "data": ["index": 2]]]],
                        ],
                    ],
                ])
            }
            template["card"] = [
                "designWidth": 360,
                "canvas": [
                    "version": 2, "canvasWidth": 360, "canvasHeight": 200,
                    "children": children,
                ] as [String: Any],
            ] as [String: Any]
        }
        let json: [String: Any] = [
            "id": "id-\(key)", "campaignKey": key, "campaignType": "reels", "status": "active",
            "templateConfig": template,
        ]
        let parsed = try #require(try CampaignModel.fromJson(json))
        guard case var .reels(config) = parsed.config else { throw CancellationError() }
        config.reels = config.reels.enumerated().map { index, reel in
            // An image reel (D17) draws the local picture instead of a movie.
            imageAt.contains(index)
                ? Reel(id: reel.id, videoUrl: nil, posterUrl: nil, overlay: overlay, imageUrl: picture, imageDurationMs: 60_000)
                : Reel(id: reel.id, videoUrl: videos[index], posterUrl: poster, overlay: overlay)
        }
        return CampaignModel(
            id: parsed.id, campaignKey: parsed.campaignKey, campaignType: parsed.campaignType, config: .reels(config),
            targetScreenNames: parsed.targetScreenNames, variableSchemas: parsed.variableSchemas,
            frequency: parsed.frequency, audienceGated: parsed.audienceGated, rule: parsed.rule)
    }

    func deliver() throws -> CampaignPresentation { try harness.deliver(Self.campaignKey) }
    func deliverSecond() throws -> CampaignPresentation { try harness.deliver(Self.secondCampaignKey) }

    func key(_ index: Int, second: Bool = false) -> String {
        reelsPoolKey(namespace: second ? Self.secondCampaignKey : Self.campaignKey, index: index)
    }
    func player(_ index: Int, second: Bool = false) -> DigiaVideoPlayer? { pool.heldPlayer(for: key(index, second: second)) }

    func wait(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        try await harness.waitUntil(what, timeout: timeout, condition)
    }

    /// The frame of the video layer showing `player`, in window points.
    func layerFrame(of player: DigiaVideoPlayer) -> CGRect? {
        func find(_ layer: CALayer) -> AVPlayerLayer? {
            if let found = layer as? AVPlayerLayer, found.player === player.avPlayer { return found }
            return layer.sublayers?.lazy.compactMap(find).first
        }
        guard let layer = find(window.layer) else { return nil }
        return layer.convert(layer.bounds, to: window.layer)
    }

    /// What the screen shows now, as an image (the window drawn with the players' layers in it).
    @discardableResult
    func snapshot(to path: String? = nil) -> UIImage {
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        if let path, let data = image.pngData() { try? data.write(to: URL(fileURLWithPath: path)) }
        return image
    }

    func tearDown() {
        ReelsPagerViewController.reduceMotion = previousReduceMotion
        harness.tearDown()
        try? FileManager.default.removeItem(at: folder)
        TouchSynthesizer.drainRunLoop(for: 0.2)
    }
}

extension ReelsInlineHostedRig.Host: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.toggled(a), .toggled(b)): return a === b
        case let (.belowTheFold(a), .belowTheFold(b)): return a == b
        case (.plain, .plain), (.swiftUIScroll, .swiftUIScroll), (.uiKitScroll, .uiKitScroll),
            (.horizontalPager, .horizontalPager), (.twoSlots, .twoSlots): return true
        default: return false
        }
    }
}

/// Whether a ``ReelsInlineHostedRig/Host/toggled(_:)`` slot is in the host's view tree.
@MainActor
final class ReelsSlotToggle: ObservableObject {
    @Published var present = true
}

struct ReelsToggledSlotHost: View {
    @ObservedObject var toggle: ReelsSlotToggle
    let content: AnyView

    var body: some View {
        if toggle.present { content } else { Color.clear }
    }
}

/// Every `timeControlStatus` of a player from now on: a pause on the way is a handover that let go.
@MainActor
final class ReelsPauseWatch {
    private(set) var paused = false
    private var observation: NSKeyValueObservation?

    init(_ player: DigiaVideoPlayer) {
        observation = player.avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] _, change in
            if change.newValue == .paused { self?.paused = true }
        }
    }
}

/// A host app's UIKit scroll view around a slot (reels plan R41, D16 nested scrolling): vertical, with 300 pt above the slot
/// and 1500 pt below it, or horizontal and paging, with the slot on the first of two pages.
struct SlotScrollHost: UIViewControllerRepresentable {
    let horizontal: Bool
    let content: AnyView

    func makeUIViewController(context: Context) -> SlotScrollHostController {
        SlotScrollHostController(horizontal: horizontal, content: content)
    }

    func updateUIViewController(_ controller: SlotScrollHostController, context: Context) {}
}

final class SlotScrollHostController: UIViewController {
    let scroll = UIScrollView()
    private let horizontal: Bool
    private let hosting: UIHostingController<AnyView>

    init(horizontal: Bool, content: AnyView) {
        self.horizontal = horizontal
        hosting = UIHostingController(rootView: content)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        scroll.isPagingEnabled = horizontal
        scroll.contentInsetAdjustmentBehavior = .never
        view.addSubview(scroll)
        addChild(hosting)
        hosting.view.backgroundColor = .clear
        scroll.addSubview(hosting.view)
        hosting.didMove(toParent: self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scroll.frame = view.bounds
        let width = view.bounds.width
        let slotHeight = width / 0.5625
        if horizontal {
            hosting.view.frame = CGRect(x: 0, y: 100, width: width, height: slotHeight)
            scroll.contentSize = CGSize(width: width * 2, height: view.bounds.height)
        } else {
            hosting.view.frame = CGRect(x: 0, y: 300, width: width, height: slotHeight)
            scroll.contentSize = CGSize(width: width, height: 300 + slotHeight + 1500)
        }
    }
}
