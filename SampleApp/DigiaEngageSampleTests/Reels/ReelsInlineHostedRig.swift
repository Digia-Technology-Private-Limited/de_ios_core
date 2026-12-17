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

    let harness: SdkHarness
    let folder: URL
    let style: String
    var sdk: SDKInstance { harness.sdk }
    var surface: ReelsSurface { sdk.reelsSurface }
    var pool: VideoPlayerPool { MediaServices.current.videoPool }
    var window: UIWindow { harness.window }

    init(style: String, count: Int = 3, poster: Bool = false) async throws {
        self.style = style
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
        try harness.mount { DigiaSlot(Self.slotKey) }
        sdk.setCampaignsForTesting([try Self.campaign(style: style, videos: videos, poster: posterUrl)])
    }

    /// The campaign, parsed as the SDK parses it (with `https` links, which the parser requires), then pointed at the
    /// local files.
    private static func campaign(style: String, videos: [String], poster: String?) throws -> CampaignModel {
        var template: [String: Any] = [
            "templateType": "reels", "slotKey": slotKey, "entry": ["kind": "inline", "inlineStyle": style == "inSlot" ? "inSlot" : "canvas"],
            "reels": videos.indices.map { ["id": "r\($0)", "videoUrl": "https://cdn.test/\($0).mp4"] },
        ]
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
                            "isPrimary": false,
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
            "id": "id-\(campaignKey)", "campaignKey": campaignKey, "campaignType": "reels", "status": "active",
            "templateConfig": template,
        ]
        let parsed = try #require(try CampaignModel.fromJson(json))
        guard case var .reels(config) = parsed.config else { throw CancellationError() }
        config.reels = config.reels.enumerated().map { index, reel in
            Reel(id: reel.id, videoUrl: videos[index], posterUrl: poster, overlay: nil)
        }
        return CampaignModel(
            id: parsed.id, campaignKey: parsed.campaignKey, campaignType: parsed.campaignType, config: .reels(config),
            targetScreenNames: parsed.targetScreenNames, variableSchemas: parsed.variableSchemas,
            frequency: parsed.frequency, audienceGated: parsed.audienceGated, rule: parsed.rule)
    }

    func deliver() throws -> CampaignPresentation { try harness.deliver(Self.campaignKey) }

    func key(_ index: Int) -> String { reelsPoolKey(namespace: Self.campaignKey, index: index) }
    func player(_ index: Int) -> DigiaVideoPlayer? { pool.heldPlayer(for: key(index)) }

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
        harness.tearDown()
        try? FileManager.default.removeItem(at: folder)
        TouchSynthesizer.drainRunLoop(for: 0.2)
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
