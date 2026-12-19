import CoreGraphics
import Foundation
import Testing

@testable import DigiaEngage

/// The shared resolver table of the chrome elements (`testkit/contracts/chrome-element-cases.json`, D21 plan §2.6): the same 73
/// cases run on Android and in the dashboard. Every stack must place the play button and the seek bar within the case's tolerance.
@Suite(
    "Chrome element resolver: the shared table", .tags(.unit, .contract),
    .enabled(if: testkitAvailable, testkitSkipReason)
)
struct ChromeElementResolverTests {
    /// `{"$nonFinite": "NaN"}` markers stand for the double JSON cannot carry.
    private static func decode(_ value: Any?) -> Any? {
        if let marker = (value as? [String: Any])?["$nonFinite"] as? String {
            switch marker {
            case "NaN": return NSNumber(value: Double.nan)
            case "Infinity": return NSNumber(value: Double.infinity)
            default: return NSNumber(value: -Double.infinity)
            }
        }
        if let dict = value as? [String: Any] { return dict.mapValues { decode($0) as Any } }
        return value
    }

    private static func size(_ raw: Any?) -> CGSize {
        let dict = raw as? [String: Any] ?? [:]
        return CGSize(width: (dict["width"] as? NSNumber)?.doubleValue ?? 0, height: (dict["height"] as? NSNumber)?.doubleValue ?? 0)
    }

    private static func rect(_ raw: Any?) -> CGRect {
        let dict = raw as? [String: Any] ?? [:]
        func n(_ key: String) -> Double { (dict[key] as? NSNumber)?.doubleValue ?? .nan }
        return CGRect(x: n("x"), y: n("y"), width: n("width"), height: n("height"))
    }

    private static func cases() throws -> [[String: Any]] {
        let root = try #require(FixtureLoader.workspaceURL())
        let data = try Data(contentsOf: root.appendingPathComponent("testkit/contracts/chrome-element-cases.json"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(json["cases"] as? [[String: Any]])
    }

    // Fails if any placement rule of `resolveChromeElement` changes (scale, the two anchors, the size clamps, the shift inside the
    // box, the touch box, the default rect, the legacy strip): each of the 73 cases pins one of them.
    @Test("every case of chrome-element-cases.json resolves to its expected rect and touch box")
    func tableCases() throws {
        let cases = try Self.cases()
        #expect(cases.count >= 73)
        for entry in cases {
            let id = entry["id"] as? String ?? "?"
            let kind: ChromeElementKind = entry["kind"] as? String == "seekBar" ? .seekBar : .playButton
            let present = entry["element"] as? String == "present"
            let resolved = resolveChromeElement(
                kind: kind, present: present, rect: chromeValidRect(Self.decode(entry["rect"])),
                canvas: Self.size(entry["canvas"]), box: Self.size(entry["box"]),
                minTouch: CGFloat((entry["minTouch"] as? NSNumber)?.doubleValue ?? 0))
            let tolerance = (entry["toleranceDp"] as? NSNumber)?.doubleValue ?? 0.01
            for (name, got, want) in [("rect", resolved.rect, Self.rect(entry["expected"])), ("touch", resolved.touch, Self.rect(entry["expectedTouch"]))] {
                let ok = abs(got.minX - want.minX) <= tolerance && abs(got.minY - want.minY) <= tolerance
                    && abs(got.width - want.width) <= tolerance && abs(got.height - want.height) <= tolerance
                #expect(ok, "\(id) \(name): got \(got), expected \(want)")
            }
        }
    }

    // Fails if a bad rect is repaired part by part instead of becoming the whole default, or a wire member that is a boolean or a
    // string is read as a number.
    @Test("a rect that is not four finite numbers in range is invalid as a whole")
    func invalidRects() {
        #expect(chromeValidRect(["x": 0.1, "y": 0.1, "width": 0.2, "height": 0.1]) != nil)
        #expect(chromeValidRect(["x": 0.1, "y": 0.1, "width": 0.2]) == nil)
        #expect(chromeValidRect(["x": true, "y": 0.1, "width": 0.2, "height": 0.1]) == nil)
        #expect(chromeValidRect(["x": "0.1", "y": 0.1, "width": 0.2, "height": 0.1]) == nil)
        #expect(chromeValidRect(["x": 0.1, "y": 0.1, "width": 0, "height": 0.1]) == nil)
        #expect(chromeValidRect(nil) == nil)
    }

    private func chrome(_ sample: String) throws -> [String: Any]? {
        let root = try #require(FixtureLoader.workspaceURL())
        let data = try Data(contentsOf: root.appendingPathComponent("testkit/contracts/samples/\(sample).json"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (json["templateConfig"] as? [String: Any] ?? json)["chrome"] as? [String: Any]
    }

    // Fails if a chrome with no play button child stops meaning "on at the default", `visible: false` stops meaning "off", or a bad
    // rect or prop stops falling back to the default (the samples are the contract's own).
    @Test("the play button: absent is on, visible false is off, a moved one keeps its rect and colours, a bad one is the default")
    func playButtonParse() throws {
        let tokens = DesignTokenCatalog.empty
        #expect(CampaignCanvasPlayButton.parse(chrome: nil, designTokens: tokens) == .standard)
        let old = CampaignCanvasPlayButton.parse(chrome: try chrome("reels-chrome-old"), designTokens: tokens)
        #expect(old.visible && old.rect == nil, "no child: on at the default")
        let off = CampaignCanvasPlayButton.parse(chrome: try chrome("reels-chrome-playbutton-off"), designTokens: tokens)
        #expect(!off.visible, "visible false: off")
        let moved = CampaignCanvasPlayButton.parse(chrome: try chrome("reels-chrome-moved"), designTokens: tokens)
        #expect(moved.visible && moved.rect == ChromeFractions(x: 0.7, y: 0.2, width: 0.2, height: 0.1125))
        #expect(moved.iconColor != nil && moved.backgroundColor != nil)
        let bad = CampaignCanvasPlayButton.parse(chrome: try chrome("reels-chrome-invalid"), designTokens: tokens)
        #expect(bad.visible && bad.rect == nil && bad.iconColor == nil && bad.backgroundColor == nil, "bad rect and props: the defaults")
    }

    // Fails if a chrome with no seek bar child stops meaning "today's bar" (nil), a moved bar loses its rect or numbers, a prop out of
    // range stops being clamped to the design's bounds (barHeight 1-16, activeBarHeight 1-24, cornerRadius 0-12, thumbSize 0-32), or a
    // prop that is not a number stops being the default.
    @Test("the seek bar: absent is nil, a moved one keeps its rect and numbers, out-of-range numbers clamp, unreadable ones are the defaults")
    func seekBarParse() throws {
        let tokens = DesignTokenCatalog.empty
        #expect(CampaignCanvasSeekBar.parse(chrome: nil, designTokens: tokens) == nil)
        #expect(CampaignCanvasSeekBar.parse(chrome: try chrome("reels-chrome-old"), designTokens: tokens) == nil)
        let moved = try #require(CampaignCanvasSeekBar.parse(chrome: try chrome("reels-chrome-moved"), designTokens: tokens))
        #expect(moved.rect == ChromeFractions(x: 0.05, y: 0.8, width: 0.9, height: 0.05))
        #expect([moved.barHeight, moved.activeBarHeight, moved.cornerRadius, moved.thumbSize] == [4, 8, 2, 16])
        #expect(moved.activeColor != nil && moved.trackColor != nil && moved.thumbColor != nil)

        func parse(_ props: [String: Any], rect: Any? = ["x": 0, "y": 0.5, "width": 1, "height": 0.1]) throws -> CampaignCanvasSeekBar {
            let child: [String: Any] = ["kind": "widget", "id": "s", "rect": rect as Any, "widget": ["type": "digia/seekBar", "props": props]]
            return try #require(CampaignCanvasSeekBar.parse(chrome: ["children": [child]], designTokens: tokens))
        }
        let big = try parse(["barHeight": 99, "activeBarHeight": 99, "cornerRadius": 99, "thumbSize": 99])
        #expect([big.barHeight, big.activeBarHeight, big.cornerRadius, big.thumbSize] == [16, 24, 12, 32])
        let small = try parse(["barHeight": 0, "activeBarHeight": -3, "cornerRadius": -1, "thumbSize": -5])
        #expect([small.barHeight, small.activeBarHeight, small.cornerRadius, small.thumbSize] == [1, 1, 0, 0], "thumbSize 0 stays 0: no thumb")
        let bad = try parse(["barHeight": "9", "activeBarHeight": true, "thumbSize": Double.nan, "activeColor": 5], rect: ["x": 2])
        #expect([bad.barHeight, bad.activeBarHeight, bad.cornerRadius, bad.thumbSize] == [2, 4, 0, 12], "unreadable: the defaults")
        #expect(bad.rect == nil && bad.activeColor == nil, "a bad rect and colour: the defaults")
    }

    // Fails if a chrome with no `canvasHeight` stops meaning 640 (Android reads 640 too: the default rect is the same place).
    @Test("a chrome without a canvas height is 360 x 640 for both elements, and its own size when it has one")
    func canvasDefault() throws {
        let tokens = DesignTokenCatalog.empty
        func button(_ chrome: [String: Any]) -> CGSize {
            CampaignCanvasPlayButton.parse(chrome: chrome, designTokens: tokens).canvasSize
        }
        let child: [String: Any] = ["kind": "widget", "id": "p", "rect": ["x": 0.4, "y": 0.4, "width": 0.2, "height": 0.1],
                                    "widget": ["type": "digia/playButton", "props": [String: Any]()]]
        #expect(button(["children": [child]]) == CGSize(width: 360, height: 640))
        #expect(button(["canvasWidth": 400, "canvasHeight": 800, "children": [child]]) == CGSize(width: 400, height: 800))
    }

    // Fails if a chrome with no `storyMute` child stops being nil (the SDK's default mute), `visible: false` stops reading as off, a bad rect
    // stops being "no rect" (the default place), or the authored rect stops being placed as fractions of the chrome canvas scaled to the
    // slot's WIDTH (top-anchored, whatever the slot's height), kept inside the box (`CampaignCanvasMuteButton.place`, D22a).
    @Test("the in-slot mute: absent is nil, visible false is off, a bad rect is the default place, a good one is placed from the top by width")
    func muteButtonParseAndPlace() throws {
        let tokens = DesignTokenCatalog.empty
        func chrome(_ rect: Any?, props: [String: Any] = [:], canvasHeight: Double? = nil) -> [String: Any] {
            var chrome: [String: Any] = ["canvasWidth": 360, "children": [
                ["kind": "widget", "id": "m", "rect": rect as Any, "widget": ["type": "digia/storyMute", "props": props]],
            ]]
            if let canvasHeight { chrome["canvasHeight"] = canvasHeight }
            return chrome
        }
        #expect(CampaignCanvasMuteButton.parse(chrome: nil, designTokens: tokens) == nil)
        #expect(CampaignCanvasMuteButton.parse(chrome: ["children": [[String: Any]]()], designTokens: tokens) == nil, "no child: the default mute")
        let rect: [String: Any] = ["x": 0.6, "y": 0.1, "width": 0.3, "height": 0.1]
        let off = try #require(CampaignCanvasMuteButton.parse(chrome: chrome(rect, props: ["visible": false]), designTokens: tokens))
        #expect(!off.visible)
        let bad = try #require(CampaignCanvasMuteButton.parse(chrome: chrome(["x": 2], props: ["backgroundColor": "#FF00FF"]), designTokens: tokens))
        #expect(bad.visible && bad.rect == nil && bad.place(in: CGSize(width: 360, height: 640)) == nil, "bad rect: the default place")
        #expect(bad.backgroundColor != nil, "its colours still apply")

        let good = try #require(CampaignCanvasMuteButton.parse(chrome: chrome(rect), designTokens: tokens))
        // 360 wide: x 216, width 108, y 0.1 of 640 = 64, height 64; the slot is only 200 tall and the button still sits at 64 from the top.
        #expect(good.place(in: CGSize(width: 360, height: 200)) == CGRect(x: 216, y: 64, width: 108, height: 64))
        // 180 wide: the canvas is scaled by 0.5 (a missing canvasHeight is 640).
        #expect(good.place(in: CGSize(width: 180, height: 320)) == CGRect(x: 108, y: 32, width: 54, height: 32))
        // Kept inside a box that is shorter than the place: top clamped to box height - button height.
        #expect(good.place(in: CGSize(width: 360, height: 100)) == CGRect(x: 216, y: 36, width: 108, height: 64))
        let own = try #require(CampaignCanvasMuteButton.parse(chrome: chrome(rect, canvasHeight: 800), designTokens: tokens))
        #expect(own.place(in: CGSize(width: 360, height: 640))?.minY == 80, "its own canvas height")
    }
}
