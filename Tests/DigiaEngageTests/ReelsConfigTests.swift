import Foundation
import Testing
@testable import DigiaEngage

/// The §2.2 decisions of the reels contract, read through `CampaignModel.fromJson`: which inputs make a
/// campaign unrenderable (kept, so a trigger drops as `invalid_config`), which reels survive, and what a
/// missing value defaults to. Plain field copies are not tested. Port of Android `ReelsConfigTest`.
/// `.serialized`: one test reads the global log sinks.
@Suite("Reels config", .serialized, .tags(.contract, .canvas))
struct ReelsConfigTests {
    private func reel(_ id: String?, url: String? = nil, extra: String = "") -> String {
        let idPart = id.map { "\"id\":\"\($0)\"," } ?? ""
        return "{\(idPart)\"videoUrl\":\"\(url ?? "https://cdn.test/\(id ?? "x").mp4")\"\(extra)}"
    }

    private func canvas(_ children: String = "") -> String {
        "{\"version\":2,\"canvasWidth\":360,\"canvasHeight\":640,\"children\":[\(children)]}"
    }

    private func widget(_ type: String, _ props: String) -> String {
        "{\"kind\":\"widget\",\"id\":\"w\",\"rect\":{\"x\":0,\"y\":0,\"width\":1,\"height\":0.1},"
            + "\"widget\":{\"type\":\"\(type)\",\"props\":\(props)}}"
    }

    private func object(_ text: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func parse(
        entry: String = "{\"kind\":\"direct\"}",
        reels: [String]? = nil,
        extra: String = ""
    ) throws -> CampaignConfigModel {
        let entryPart = entry.isEmpty ? "" : "\"entry\":\(entry),"
        let list = (reels ?? [reel("r1")]).joined(separator: ",")
        let json = try object(
            "{\"id\":\"c1\",\"campaignKey\":\"k1\",\"campaignType\":\"reels\",\"templateConfig\":"
                + "{\"templateType\":\"reels\",\(entryPart)\"reels\":[\(list)]\(extra)}}")
        return try #require(try CampaignModel.fromJson(json)).config
    }

    private func reelsConfig(_ config: CampaignConfigModel) throws -> ReelsConfig {
        guard case .reels(let value) = config else {
            Issue.record("expected a reels config, got \(config)")
            throw CancellationError()
        }
        return value
    }

    private func isInvalid(_ config: CampaignConfigModel) -> Bool {
        if case .invalidConfig = config { return true }
        return false
    }

    private func widgets(_ canvas: CampaignCanvas) -> [CampaignCanvasWidget] {
        canvas.children.compactMap { child in
            if case .widget(_, _, let widget) = child { return widget }
            return nil
        }
    }

    @Test("a campaign that cannot render is kept as invalid config, not dropped and not unsupported")
    func unrenderableIsInvalidConfig() throws {
        let card = "{\"designWidth\":360,\"canvas\":\(canvas())}"
        let cases: [(String, CampaignConfigModel)] = [
            ("entry missing", try parse(entry: "")),
            ("entry kind unknown", try parse(entry: "{\"kind\":\"popup\"}")),
            ("inline without slotKey", try parse(entry: "{\"kind\":\"inline\",\"inlineStyle\":\"inSlot\"}")),
            ("inline unknown style",
             try parse(entry: "{\"kind\":\"inline\",\"inlineStyle\":\"teaser\"}", extra: ",\"slotKey\":\"s\"")),
            ("canvas without card",
             try parse(entry: "{\"kind\":\"inline\",\"inlineStyle\":\"canvas\"}", extra: ",\"slotKey\":\"s\"")),
            ("empty reels", try parse(reels: [])),
            ("no valid reel", try parse(reels: [reel(nil), reel("a", url: "http://cdn.test/a.mp4")])),
        ]
        for (name, config) in cases { #expect(isInvalid(config), "\(name): \(config)") }
        // The same inline entry is valid once the missing piece is there.
        let valid = try parse(
            entry: "{\"kind\":\"inline\",\"inlineStyle\":\"canvas\"}",
            extra: ",\"slotKey\":\"s\",\"card\":\(card)")
        _ = try reelsConfig(valid)
    }

    @Test("which reels survive")
    func survivors() throws {
        let twentyTwo = (1...22).map { reel("r\($0)") }
        #expect(try reelsConfig(try parse(reels: twentyTwo)).reels.map(\.id) == (1...20).map { "r\($0)" })

        let mixed = try reelsConfig(try parse(reels: [
            reel("a", url: "https://cdn.test/first.mp4"),
            reel(nil),
            reel("b", url: "http://cdn.test/b.mp4"),
            reel("a", url: "https://cdn.test/second.mp4"),
            reel("c"),
        ])).reels
        // No id and a non-https link are left out, the duplicate keeps the first, and order is kept.
        #expect(mixed.map(\.id) == ["a", "c"])
        #expect(mixed.map(\.videoUrl) == ["https://cdn.test/first.mp4", "https://cdn.test/c.mp4"])
    }

    // The duplicate check runs after the https check, so `[a(http), a(https)]` keeps the second.
    @Test("a reel left out for its link does not reserve its id")
    func leftOutReelDoesNotReserveItsId() throws {
        let kept = try reelsConfig(try parse(reels: [
            reel("a", url: "http://cdn.test/a.mp4"), reel("a", url: "https://cdn.test/a.mp4"),
        ])).reels
        #expect(kept.map(\.videoUrl) == ["https://cdn.test/a.mp4"])
    }

    // Pins "the cap counts the surviving reels": invalid reels before the 20th valid one must not use up the cap.
    @Test("invalid reels do not use up the cap")
    func invalidReelsDoNotUseUpTheCap() throws {
        let valid = (1...20).map { reel("v\($0)") }
        let kept = try reelsConfig(try parse(reels: [reel(nil), reel("bad", url: "http://x/a.mp4")] + valid)).reels
        #expect(kept.count == 20)
        #expect(kept.last?.id == "v20")
    }

    @Test("a poster override that is not https is ignored")
    func posterOverrideMustBeHttps() throws {
        let parsed = try reelsConfig(try parse(reels: [
            reel("a", extra: ",\"posterUrl\":\"http://cdn.test/a.jpg\""),
            reel("b", extra: ",\"posterUrl\":\"https://cdn.test/b.jpg\""),
        ])).reels
        #expect(parsed.map(\.posterUrl) == [nil, "https://cdn.test/b.jpg"])
    }

    @Test("player defaults, the unknown end behaviour and a non-boolean value")
    func playerDefaults() throws {
        #expect(try reelsConfig(try parse()).player
            == ReelsPlayerConfig(startMuted: true, endBehavior: .loop, showSeekBar: true))

        let odd = try reelsConfig(try parse(
            extra: ",\"player\":{\"endBehavior\":\"explode\",\"startMuted\":false,\"showSeekBar\":\"no\"}")).player
        #expect(odd.endBehavior == .loop)
        #expect(odd.startMuted == false)
        #expect(odd.showSeekBar == true)

        // `0` is a number, not a boolean: it must not switch the seek bar off.
        #expect(try reelsConfig(try parse(extra: ",\"player\":{\"showSeekBar\":0}")).player.showSeekBar == true)
        // The same for `startMuted`: `0` must not unmute the player (the default, muted, stays).
        #expect(try reelsConfig(try parse(extra: ",\"player\":{\"startMuted\":0}")).player.startMuted == true)
        #expect(try reelsConfig(try parse(extra: ",\"player\":{\"endBehavior\":\"advance\"}")).player.endBehavior == .advance)
        #expect(try reelsConfig(try parse(extra: ",\"player\":{\"showSeekBar\":false}")).player.showSeekBar == false)
    }

    @Test("an overlay cannot open another entry point and is drawn transparent")
    func overlayIsTransparentAndHasNoEntryActions() throws {
        let button = widget("digia/button", """
            {"label":{"spans":[{"text":"Go"}]},"onClick":{"steps":[{"type":"Action.showStory"},\
            {"type":"Action.openGame"},{"type":"Action.openReels","data":{"index":1}},{"type":"Action.dismiss"}]}}
            """)
        let overlay = String(canvas(button).dropLast())
            + ",\"background\":{\"type\":\"solid\",\"color\":{\"value\":\"#FF0000\"}}}"
        let parsed = try #require(try reelsConfig(try parse(
            reels: [reel("a", extra: ",\"overlay\":\(overlay)")])).reels.first?.overlay)
        guard case .button(_, _, _, _, _, _, _, _, let actions, _) = try #require(widgets(parsed).first) else {
            Issue.record("expected the button")
            return
        }
        #expect(actions == [.dismiss])
        #expect(parsed.background == .none)
    }

    // The chrome is drawn in the player over every reel, so it follows the overlay's rule (P2r1-02): no entry
    // actions, and no story or reels rail widget, in a reel overlay or in the chrome.
    @Test("the chrome and the overlay skip entry actions and entry widgets")
    func chromeAndOverlaySkipEntryActionsAndWidgets() throws {
        let button = widget("digia/button", """
            {"label":{"spans":[{"text":"Go"}]},"onClick":{"steps":[{"type":"Action.showStory"},\
            {"type":"Action.openReels"},{"type":"Action.dismiss"}]}}
            """)
        let children = [
            button,
            widget("digia/canvasStory", "{\"pages\":[{\"canvas\":\(canvas())}],\"chromeCanvas\":\(canvas())}"),
            widget("digia/reelsRail", "{}"),
        ].joined(separator: ",")
        let config = try reelsConfig(try parse(
            reels: [reel("a", extra: ",\"overlay\":\(canvas(children))")],
            extra: ",\"chrome\":\(canvas(children))"))
        for parsed in [try #require(config.chrome), try #require(config.reels.first?.overlay)] {
            let found = widgets(parsed)
            #expect(found.count == 1)
            guard case .button(_, _, _, _, _, _, _, _, let actions, _) = try #require(found.first) else {
                Issue.record("expected the button")
                return
            }
            #expect(actions == [.dismiss])
        }
    }

    // P2r1-05: a stray rail in any other canvas stays an unsupported widget (skipped, reported); only a reels
    // card draws it.
    @Test("the reels rail is registered only for a reels card")
    func railOnlyForAReelsCard() throws {
        let recorder = TimelineRecorder()
        DigiaLogger.registerSink(recorder)
        defer { DigiaLogger.unregisterSink(recorder) }
        let json = try object(canvas(widget("digia/reelsRail", "{}")))

        let skipped = try CampaignCanvasParser().parse(json).children
        let reasons = recorder.records.compactMap { record in record.reason?.wire }
        #expect(skipped.isEmpty)
        #expect(reasons.contains("unsupported_widget_type"))
        #expect(try CampaignCanvasParser(allowReelsRail: true).parse(json).children.count == 1)
    }

    @Test("a card keeps its first reels rail")
    func cardKeepsItsFirstRail() throws {
        let rails = [
            widget("digia/reelsRail", "{\"cardSpacing\":20}"),
            widget("digia/reelsRail", "{\"cardSpacing\":30}"),
        ].joined(separator: ",")
        let config = try reelsConfig(try parse(
            entry: "{\"kind\":\"inline\",\"inlineStyle\":\"canvas\"}",
            extra: ",\"slotKey\":\"s\",\"card\":{\"designWidth\":360,\"canvas\":\(canvas(rails))}"))
        guard case .inlineCanvas(let card) = config.entry else {
            Issue.record("expected the canvas entry")
            return
        }
        let spacings: [CGFloat] = widgets(card.canvas).compactMap {
            if case .reelsRail(_, _, _, let spacing, _) = $0 { return spacing }
            return nil
        }
        #expect(spacings == [20])
        #expect(card.slotKey == "s")
    }

    @Test("the reels' posters come from the campaign's videoPosters")
    func postersReachTheReels() throws {
        let json = try object(
            "{\"id\":\"c1\",\"campaignKey\":\"k1\",\"campaignType\":\"reels\","
                + "\"videoPosters\":{\"https://cdn.test/a.mp4\":{\"url\":\"https://cdn.test/a-poster.jpg\"}},"
                + "\"templateConfig\":{\"entry\":{\"kind\":\"direct\"},\"reels\":[\(reel("a")),\(reel("b"))]}}")
        let parsed = try reelsConfig(try #require(try CampaignModel.fromJson(json)).config).reels
        let posterUrls: [String?] = parsed.map { reel in reel.poster?.url }
        #expect(posterUrls == ["https://cdn.test/a-poster.jpg", nil])
    }
}
