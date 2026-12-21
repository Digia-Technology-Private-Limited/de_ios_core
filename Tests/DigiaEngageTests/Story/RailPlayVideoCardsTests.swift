import Foundation
import Testing

@testable import DigiaEngage

/// D31 "Play video cards": Off, no rail card plays video (no turn, no player borrowed), whichever rail it is; On is the rotation as
/// it always was. The rail's rule is `StoryRailState`; the three configs read the key with `railPlaysVideoCards`.
@Suite("Rail play video cards", .tags(.inline, .media, .unit))
struct RailPlayVideoCardsTests {
    private static let video = StoryItemConfig(type: .video, url: "https://rail.test/v.mp4", duration: nil)

    private func rail(playsVideos: Bool, count: Int = 3) -> StoryRailState {
        var state = StoryRailState()
        state.playsVideos = playsVideos
        return state
            .lifecycleChanged(active: true)
            .visibilityChanged(
                items: Array(repeating: Self.video, count: count),
                visibility: StoryRailVisibility(
                    slotVisible: true, cardFractions: Dictionary(uniqueKeysWithValues: (0..<count).map { ($0, 1.0) })))
    }

    private func playing(_ state: StoryRailState, _ count: Int = 3) -> [Int] {
        (0..<count).filter { state.decision(index: $0).play }
    }

    // Fails if Off lets a card take a turn (`playsVideos` in `decision` / `visibilityChanged`): no index may ever get play, however
    // the rail is visited, restarted or completed. On is the unchanged one-at-a-time rotation.
    @Test("Off: no card ever plays, through scrolls, restarts and completed turns; On: one at a time as before")
    func offPlaysNothing() {
        var off = rail(playsVideos: false)
        #expect(playing(off).isEmpty)
        #expect(off.eligible.isEmpty, "no card is even eligible: nothing borrows or warms a player")
        off = off.complete(index: 0).lifecycleChanged(active: false).lifecycleChanged(active: true).overlayChanged(visible: false)
        #expect(playing(off).isEmpty)

        var on = rail(playsVideos: true)
        #expect(playing(on) == [0])
        on = on.complete(index: 0)
        #expect(playing(on) == [1], "the turns move on as ever")
    }

    // Fails if a non-false value turns the rails off, or `false` stops doing so.
    @Test("only a JSON boolean false is Off")
    func parseRule() {
        #expect(railPlaysVideoCards(false) == false)
        #expect(railPlaysVideoCards(NSNumber(value: false)) == false)
        for value: Any? in [true, nil, "false", 0, 1, NSNull(), [false]] {
            #expect(railPlaysVideoCards(value) == true, "\(String(describing: value))")
        }
    }

    @Test("the inline story config reads it, default On")
    func inlineStory() throws {
        func config(_ extra: String) throws -> InlineStoryConfig {
            let json = try #require(
                JSONSerialization.jsonObject(
                    with: Data("{\"slotKey\":\"s\",\"items\":[{\"url\":\"https://x/a.mp4\",\"type\":\"video\"}]\(extra)}".utf8))
                    as? [String: Any])
            return try #require(InlineStoryConfig.fromJson(json))
        }
        #expect(try config("").playVideoCards == true)
        #expect(try config(",\"playVideoCards\":false").playVideoCards == false)
        #expect(try config(",\"playVideoCards\":true").playVideoCards == true)
        #expect(try config(",\"playVideoCards\":\"false\"").playVideoCards == true)
    }

    private func widgetCanvas(_ type: String, props: [String: Any]) -> [String: Any] {
        [
            "version": 2, "canvasWidth": 360, "canvasHeight": 224,
            "background": ["type": "solid", "color": ["value": "#00000000"]],
            "children": [[
                "kind": "widget", "id": "child", "rect": ["x": 0, "y": 0, "width": 1, "height": 0.9],
                "widget": ["id": "w", "type": type, "props": props],
            ]],
        ]
    }

    private func firstWidget(_ canvas: CampaignCanvas) -> CampaignCanvasWidget? {
        canvas.children.compactMap { child -> CampaignCanvasWidget? in
            guard case .widget(_, _, let widget) = child else { return nil }
            return widget
        }.first
    }

    @Test("the canvas story widget reads it, default On")
    func canvasStory() throws {
        func pagesOn(_ extra: [String: Any]) throws -> [CampaignCanvasStoryPage] {
            let nested: [String: Any] = ["version": 2, "canvasWidth": 360, "canvasHeight": 732, "children": []]
            var props: [String: Any] = [
                "pages": [["thumbnailType": "video", "thumbnailUrl": "https://x/a.jpg", "canvas": nested]],
                "chromeCanvas": nested,
            ]
            props.merge(extra) { $1 }
            let parsed = try CampaignCanvasParser().parse(widgetCanvas("digia/canvasStory", props: props))
            guard case .story(_, let pages, _, _, _, _, _, _, _) = try #require(firstWidget(parsed)) else {
                Issue.record("expected the story widget")
                return []
            }
            return pages
        }
        #expect(try pagesOn([:]).allSatisfy(\.playVideoCards))
        #expect(try pagesOn(["playVideoCards": false]).allSatisfy { !$0.playVideoCards })
        #expect(try pagesOn(["playVideoCards": "false"]).allSatisfy(\.playVideoCards))
    }

    @Test("the reels rail widget reads it, default On")
    func reelsRail() throws {
        func flag(_ props: [String: Any]) throws -> Bool {
            let parsed = try CampaignCanvasParser(allowReelsRail: true).parse(widgetCanvas("digia/reelsRail", props: props))
            guard case .reelsRail(_, _, _, _, _, let play) = try #require(firstWidget(parsed)) else {
                Issue.record("expected the reels rail widget")
                return true
            }
            return play
        }
        #expect(try flag([:]) == true)
        #expect(try flag(["playVideoCards": false]) == false)
        #expect(try flag(["playVideoCards": 0]) == true)
    }
}
