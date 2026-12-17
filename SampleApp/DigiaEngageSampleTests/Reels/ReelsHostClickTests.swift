import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

extension HostedUITests {
/// What the two hosts of a reels entry send for a tap (P4i-r1-04): a reels entry's `openReels` tap sends no generic or
/// primary click (the reels click is I9's), and any other campaign with the same actions keeps its click. Counted at the
/// analytics sink, through real touches on the real card and floater.
@Suite("Reels host clicks", .serialized, .tags(.component, .media))
@MainActor
struct ReelsHostClickTests {
    private static let url: [String: Any] = [
        "type": "Action.openUrl", "data": ["url": "https://www.digia.tech", "launchMode": "externalApplication"],
    ]

    /// The `clicked` signals the owning CEP heard for a presentation (the primary click's sink).
    @MainActor private final class ClickSignals {
        private(set) var elementIds: [String?] = []
        private var unsubscribe: (@MainActor () -> Void)?

        init(_ presentation: CampaignPresentation) {
            unsubscribe = presentation.onSignal { [weak self] signal in
                if case let .clicked(elementId) = signal { self?.elementIds.append(elementId) }
            }
        }

        deinit { MainActor.assumeIsolated { unsubscribe?() } }
    }

    /// A tap's generic clicks as the analytics sink saw them.
    private func clicks(_ harness: SdkHarness, _ campaignKey: String) async throws -> [String] {
        try await harness.eventNames(of: campaignKey).filter { $0.localizedCaseInsensitiveContains("click") }
    }

    private func button(steps: [[String: Any]], rect: [String: Double]) -> [String: Any] {
        [
            "kind": "widget", "id": "tap_target", "rect": rect,
            "widget": [
                "type": "digia/button",
                "props": [
                    "isPrimary": true,
                    "style": ["variant": "fill", "fill": ["type": "solid", "color": "#4945FF"]],
                    "cornerRadius": 8,
                    "label": ["spans": [["text": "Go", "typography": ["fontSize": 14, "fontWeight": 600], "color": "#FFFFFF"]]],
                    "onClick": ["steps": steps],
                ],
            ],
        ]
    }

    /// Activates the control authored with [id] through accessibility, in whichever window holds it (a touch cannot reach a
    /// button under the open player).
    private func activate(id: String) throws {
        let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows }.flatMap { $0 }
        let node = try #require(
            windows.lazy.compactMap { SdkHarness.find(in: $0) { SdkHarness.identifier(of: $0) == id } }.first,
            "the control \(id) is in the accessibility tree")
        let button = SdkHarness.find(in: node) { $0.accessibilityTraits.contains(.button) } ?? node
        try #require(button.accessibilityActivate(), "the control \(id) activated")
    }

    private let full = ["x": 0.0, "y": 0.0, "width": 1.0, "height": 1.0]

    // MARK: Inline card (`DigiaInlineCanvasView`)

    private func plainCard(steps: [[String: Any]]) throws -> [String: Any] {
        var json = try #require(FixtureLoader.load("actions/action_open_url.json"))
        var template = try #require(json["templateConfig"] as? [String: Any])
        var canvas = try #require(template["canvas"] as? [String: Any])
        canvas["children"] = [button(steps: steps, rect: full)]
        template["canvas"] = canvas
        json["templateConfig"] = template
        return json
    }

    // Fails if the card sends its generic or primary click for a reels entry's `openReels` tap (the two `reelsTap == .notReels`
    // guards in `DigiaInlineCanvasView.perform`).
    @Test("a card: an openReels tap on a reels entry sends no click")
    func reelsCardSendsNoClick() async throws {
        let rig = try await ReelsInlineHostedRig(style: "canvasButton")
        defer { rig.tearDown() }
        let presentation = ClickSignals(try rig.deliver())
        try await rig.harness.settle(1.0)
        try await rig.harness.tap(id: "watch_reel_3")
        _ = try #require(rig.surface.player, "the tap opened the player")
        #expect(try await clicks(rig.harness, ReelsInlineHostedRig.campaignKey) == [], "no generic click")
        #expect(presentation.elementIds.isEmpty, "no primary click")
    }

    // Fails if the card sends a click for an `openReels` tap that opened nothing (`reelsTap != .opened` in
    // `DigiaInlineCanvasView.perform`): the button is activated again while its player is open (P4i-r2-02).
    @Test("a card: a refused openReels tap sends no click")
    func refusedCardSendsNoClick() async throws {
        let rig = try await ReelsInlineHostedRig(style: "canvasButton")
        defer { rig.tearDown() }
        let presentation = ClickSignals(try rig.deliver())
        try await rig.harness.settle(1.0)
        try await rig.harness.tap(id: "watch_reel_3")
        let open = try #require(rig.surface.player, "the tap opened the player")
        try activate(id: "watch_reel_3")
        try await rig.harness.settle(0.5)
        #expect(rig.surface.player === open, "no second open")
        #expect(try await clicks(rig.harness, ReelsInlineHostedRig.campaignKey) == [], "no generic click")
        #expect(presentation.elementIds.isEmpty, "no primary click")
    }

    // Fails if the card stops sending its click for another campaign with the same actions (the guards inverted).
    @Test("a card: the same actions on a plain card send a click")
    func plainCardKeepsItsClick() async throws {
        let plain = try plainCard(steps: [["type": "Action.openReels", "data": ["index": 0]], Self.url])
        let key = try #require(plain["campaignKey"] as? String)
        let harness = try await SdkHarness.start(campaigns: [plain])
        defer { harness.tearDown() }
        let slot = try #require((plain["templateConfig"] as? [String: Any])?["slotKey"] as? String)
        try harness.mount { DigiaSlot(slot) }
        let presentation = ClickSignals(try harness.deliver(key))
        try await harness.settle(1.0)
        try await harness.tap(id: "tap_target")
        #expect(try await clicks(harness, key).count >= 1, "the generic click")
        #expect(presentation.elementIds == ["cta_primary"], "the primary click")
    }

    // MARK: Floater (`FloaterStoryOverlayView`)

    private func reelsFloater(key: String) -> [String: Any] {
        [
            "id": "id-\(key)", "campaignKey": key, "campaignType": "reels", "status": "active",
            "templateConfig": [
                "templateType": "reels", "entry": ["kind": "floating"],
                "reels": (0 ..< 2).map { ["id": "r\($0)", "videoUrl": "https://cdn.test/\($0).mp4"] },
                "teaser": [
                    "designWidth": 360,
                    "canvas": [
                        "version": 2, "canvasWidth": 360, "canvasHeight": 500,
                        "children": [button(steps: [["type": "Action.openReels", "data": ["index": 0]]], rect: full)],
                    ] as [String: Any],
                ] as [String: Any],
            ] as [String: Any],
        ]
    }

    private func plainFloater(key: String) throws -> [String: Any] {
        var json = try #require(FixtureLoader.loadFixture(campaignType: "floater", fileName: "floater_action_url"))
        var template = try #require(json["templateConfig"] as? [String: Any])
        var canvas = try #require(template["canvas"] as? [String: Any])
        canvas["children"] = [button(steps: [["type": "Action.openReels", "data": ["index": 0]], Self.url], rect: full)]
        template["canvas"] = canvas
        json["templateConfig"] = template
        json["campaignKey"] = key
        return json
    }

    private func tapFloater(_ campaign: [String: Any]) async throws -> (SdkHarness, String) {
        let key = try #require(campaign["campaignKey"] as? String)
        let harness = try await SdkHarness.start(campaigns: [campaign])
        try harness.mount { Color.clear }
        _ = try harness.deliver(key)
        try await harness.settle(2.0)
        try FloaterTap.tapWindow(in: harness.window)
        return (harness, key)
    }

    // Fails if the floater sends its generic click for a reels entry's `openReels` tap (the guard in `runCanvasAction`).
    @Test("a floater: an openReels tap on a reels entry sends no click")
    func reelsFloaterSendsNoClick() async throws {
        let (harness, key) = try await tapFloater(reelsFloater(key: "reels_floater_click"))
        defer { harness.tearDown() }
        _ = try #require(harness.sdk.reelsSurface.player, "the tap opened the player")
        #expect(try await clicks(harness, key) == [])
    }

    // Fails if the floater sends its generic click for an `openReels` tap that opened nothing (`reelsTap != .opened` in
    // `runCanvasAction`): the button is activated again while its player is open (P4i-r2-02).
    @Test("a floater: a refused openReels tap sends no click")
    func refusedFloaterSendsNoClick() async throws {
        let (harness, key) = try await tapFloater(reelsFloater(key: "reels_floater_refused"))
        defer { harness.tearDown() }
        let open = try #require(harness.sdk.reelsSurface.player, "the tap opened the player")
        try activate(id: "tap_target")
        try await harness.settle(0.5)
        #expect(harness.sdk.reelsSurface.player === open, "no second open")
        #expect(try await clicks(harness, key) == [])
    }

    // Fails if the floater stops sending its click for another campaign with the same actions.
    @Test("a floater: the same actions on a plain floater send a click")
    func plainFloaterKeepsItsClick() async throws {
        let (harness, key) = try await tapFloater(plainFloater(key: "plain_floater_click"))
        defer { harness.tearDown() }
        #expect(try await clicks(harness, key).count >= 1)
    }
}
}
