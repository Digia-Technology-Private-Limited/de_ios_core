import Foundation
import Testing
@testable import DigiaEngage

/// One hostile numeric corpus through every parser entry the shield changed.
///
/// Values: `{1e30, -1e30, 9223372036854775807, "nan", "inf", "-inf", -1, 0}` —
/// the realistic vectors from the audit (§0.4): huge finite numbers and
/// string-typed numbers, which is what a dashboard author (or a raw-jsonb
/// passthrough) can produce. Each test asserts the parse returns without
/// trapping and lands on a sane clamped value. A reverted production line
/// crashes the test process instead of failing — that crash is the signal.
///
/// Row mapping: NudgeParser maxLines (P0-01), autoPlayInterval (P0-02),
/// SurveyParse.int (P0-03), canvas min/maxLength (P0-04), guide delays
/// (P0-09), floater autoDismiss/exit (P0-08/P1-05), canvas story durations
/// (P0-07), submission value/npsBucket (P1-01), submission encode (P1-02),
/// anchorless stretch (P0-11), gameRewardsEndsIn (P0-12), interpolate (H-04),
/// timerUnitValues (P2-06).
@Suite("Hostile numeric payload corpus")
struct HostileNumericPayloadTests {
    private static var hostile: [Any] {
        [1e30, -1e30, 9_223_372_036_854_775_807, "nan", "inf", "-inf", -1, 0]
    }

    // Production line: NudgeParser maxLines' DigiaSafe.clampedInt (P0-01).
    @Test("nudge maxLines clamps hostile input to 0…1000")
    func nudgeMaxLines() {
        for value in Self.hostile {
            let text = textNode(maxLines: value)
            let maxLines = text?.maxLines ?? -1
            #expect(maxLines >= 0 && maxLines <= ClientLimits.maxLines, "maxLines=\(value)")
        }
    }

    // Production line: NudgeParser autoPlayIntervalMs' DigiaSafe.clampedInt (P0-02).
    @Test("nudge autoPlayInterval clamps hostile input to the timer window")
    func nudgeAutoPlayInterval() {
        for value in Self.hostile {
            let carousel = carouselNode(autoPlayInterval: value)
            let interval = carousel?.autoPlayIntervalMs ?? -1
            #expect(
                interval >= Int(ClientLimits.minAutoPlayIntervalMs)
                    && interval <= Int(ClientLimits.maxAutoPlayIntervalMs),
                "autoPlayInterval=\(value)")
        }
    }

    // Production line: SurveyParse.int's DigiaSafe.int (P0-03).
    @Test("SurveyParse.int is total over the corpus")
    func surveyParseInt() {
        #expect(SurveyParse.int(.double(1e30)) == nil)
        #expect(SurveyParse.int(.double(-1e30)) == nil)
        #expect(SurveyParse.int(.double(.infinity)) == nil)
        #expect(SurveyParse.int(.double(.nan)) == nil)
        #expect(SurveyParse.int(.double(9_223_372_036_854_775_807)) == nil)
        #expect(SurveyParse.int(.string("nan")) == nil)
        #expect(SurveyParse.int(.string("inf")) == nil)
        #expect(SurveyParse.int(.double(42.9)) == 42)
        #expect(SurveyParse.int(.int(7)) == 7)
    }

    // Production line: the shared canvasSurveyInt's Int(exactly:) (P0-04/05).
    @Test("canvas survey lengths degrade to nil on hostile input")
    func canvasSurveyLengths() {
        for value in [JSONValue.double(1e30), .double(-1e30), .string("inf"), .string("nan")] {
            let input = fieldInput(minLength: value, maxLength: value)
            guard case .field(let field) = input else {
                Issue.record("expected a field input for \(value)")
                continue
            }
            #expect(field.minLength == nil, "minLength=\(value)")
            #expect(field.maxLength == nil, "maxLength=\(value)")
        }
    }

    // Production line: buildGuideConfig's min(max(delayInMs)) clamps (P0-09).
    @Test("guide step delays clamp hostile input to 0…1h")
    func guideDelays() throws {
        for value in Self.hostile {
            let model = try guideCampaign(delayInMs: value, autoDelayMs: value)
            let step = try #require(model?.guideConfig?.steps.first)
            #expect(
                (step.delayInMs ?? -1) >= 0 && (step.delayInMs ?? -1) <= ClientLimits.delayMs,
                "delayInMs=\(value)")
            #expect(
                (step.autoDelayMs ?? -1) >= 0 && (step.autoDelayMs ?? -1) <= ClientLimits.delayMs,
                "autoDelayMs=\(value)")
        }
    }

    // Production lines: FloaterBehaviorConfig's Int32 cap (P0-08) and
    // FloaterExitAnimation's 0…5000 clamp (P1-05).
    @Test("floater autoDismiss and exit duration clamp hostile input")
    func floaterDurations() {
        for value in Self.hostile {
            let behavior = FloaterBehaviorConfig.fromJson(["autoDismissAfterMs": value])
            #expect(
                (behavior.autoDismissAfterMs ?? 0) >= 0
                    && (behavior.autoDismissAfterMs ?? 0) <= ClientLimits.autoDismissAfterMs,
                "autoDismissAfterMs=\(value)")
            let exit = FloaterExitAnimation.fromJson(
                ["type": "fadeOut", "to": "right", "durationMs": value])
            #expect(
                exit.durationMs >= 0 && exit.durationMs <= ClientLimits.exitAnimationMs,
                "exit durationMs=\(value)")
        }
    }

    // Production lines: parseStory's duration clamps (P0-07) and
    // canvasStoryItem's clampedInt/int64 sink.
    @Test("canvas story durations clamp hostile input without trapping")
    func canvasStoryDurations() throws {
        let json = storyCanvas(durationSeconds: 1e30, startTimeMs: 1e30, durationMs: 1e30)
        let canvas = try CampaignCanvasParser(designTokens: .empty).parse(json)
        guard case .widget(_, _, let widget) = canvas.children.first,
              case .story(_, let pages, _, _, _, _, _, _, _) = widget
        else {
            Issue.record("expected one story widget")
            return
        }
        let page = try #require(pages.first)
        #expect(page.duration >= 0 && page.duration <= ClientLimits.storyDurationSeconds)
        #expect(page.thumbnailPlayback.startTime <= ClientLimits.storyStartTimeMs / 1000)
        // The sink stays total even for a hand-built page past every bound.
        let hostilePage = CampaignCanvasStoryPage(
            thumbnailIsVideo: false, thumbnailUrl: "", thumbnailFit: "cover", pageFit: "cover",
            thumbnailPlayback: CampaignCanvasStoryThumbnailPlayback(
                startTime: 1e25, fixedDuration: true, duration: 1e25),
            duration: 1e25,
            canvas: CampaignCanvas(version: 2, width: 360, height: 640, background: .none, children: []))
        let item = canvasStoryItem(hostilePage)
        #expect(item.duration == Int(ClientLimits.storyDurationMs))
    }

    // Production lines: buildResponse's DigiaSafe.int (P1-01) and post's
    // JSONSafe guard (P1-02). Hostile answers must encode, never trap.
    @Test("hostile survey answers degrade without trapping or poisoning JSON")
    func hostileSurveyAnswers() throws {
        let survey = try #require(classicSurvey())
        let answers: [String: SurveyAnswer] = [
            "n1": SurveyAnswer(values: ["99999999999999999999"]),
            "n2": SurveyAnswer(values: ["1e30"]),
        ]
        let body = SurveySubmissionReporter.buildBody(
            campaignId: "c", survey: survey, answers: answers,
            startedAt: Date(), now: Date(), userId: nil)
        // P1-02: the body must stay valid JSON (would raise NSInvalidArgumentException).
        #expect(JSONSafe.data(body) != nil)
        let responses = ((body["payload"] as? [String: Any])?["responses"] as? [[String: Any]]) ?? []
        #expect(responses.count == 2)
    }

    // Production line: buildResponse's `n.rounded() == n` guard.
    @Test("a fractional number answer is submitted unrounded")
    func fractionalSurveyAnswer() throws {
        let survey = try #require(classicSurvey())
        let body = SurveySubmissionReporter.buildBody(
            campaignId: "c", survey: survey,
            answers: ["n1": SurveyAnswer(values: ["4.5"])],
            startedAt: Date(), now: Date(), userId: nil)
        let responses = (body["payload"] as? [String: Any])?["responses"] as? [[String: Any]]
        #expect(responses?.first?["value"] as? Double == 4.5)
    }

    // Production line: npsBucket's DigiaSafe.int (P1-01).
    @Test("hostile nps answer skips the bucket instead of trapping")
    func hostileNpsBucket() throws {
        let survey = try #require(classicSurvey())
        let body = SurveySubmissionReporter.buildBody(
            campaignId: "c", survey: survey,
            answers: ["n2": SurveyAnswer(values: ["1e30"])],
            startedAt: Date(), now: Date(), userId: nil)
        let computed = body["computed"] as? [String: Any]
        #expect(computed?["npsBucket"] == nil)
        #expect(JSONSafe.data(body) != nil)
    }

    // Production line: AnchorlessAxisRule.resolve's DigiaSafe.range (P0-11).
    @Test("inverted stretch returns nil instead of trapping")
    func anchorlessStretch() {
        let inverted = AnchorlessAxisRule.stretch(nearInset: 300, farInset: 200)
        #expect(inverted.resolve(extent: 390, crossExtent: 844) == nil)
        let valid = AnchorlessAxisRule.stretch(nearInset: 10, farInset: 10)
        #expect(valid.resolve(extent: 390, crossExtent: 844) != nil)
    }

    // Production line: gameRewardsEndsIn's DigiaSafe.int (P0-12).
    @Test("absurd reward expiry degrades instead of trapping")
    func gameRewardsExpiryDegrades() {
        #expect(GameRewardChance.fromJson(["chanceId": "c", "expiresAt": 1e22])?.expiresAt == nil)
        #expect(gameRewardsEndsIn(Date(timeIntervalSince1970: 9.2e21)) != nil)
        #expect(gameRewardsEndsIn(.distantPast) == nil)
    }

    // Production lines: the interpolate linear scanner (H-04) — same output
    // as the old lazy-quantifier regex on valid and invalid input.
    @Test("interpolate matches the old regex output, linearly")
    func interpolateParity() {
        let context = VariableContext(
            values: ["name": "Asha", "score": "7"], types: ["score": "number"])
        #expect(interpolate("Hi {{name}}!", context: context) == "Hi Asha!")
        #expect(interpolate("score {{score + 1}}", context: context) == "score 8")
        #expect(interpolate("{{name}} and {{name}}", context: context) == "Asha and Asha")
        #expect(interpolate("no placeholders", context: context) == "no placeholders")
        #expect(interpolate("dangling {{name", context: context) == "dangling {{name")
        #expect(interpolate("{{{name}}}", context: context) == "}")
    }

    // Production line: timerUnitValues' Int64.max - 86_400 clamp (P2-06).
    @Test("timer units stay total for Int64.max")
    func timerUnits() {
        let visibility: [CampaignTimerUnit: CampaignTimerUnitVisibility] = [
            .days: .show, .hours: .show, .minutes: .show, .seconds: .show,
        ]
        #expect(timerUnitValues(remainingSeconds: .max, visibility: visibility).count > 0)
    }

    // MARK: - Fixtures

    private func textNode(maxLines: Any) -> NudgeText? {
        let column = NudgeParser().parse([
            "layout": ["children": [["type": "digia/text", "props": ["text": "hi", "maxLines": maxLines]]]],
        ])
        guard case .text(let text) = column?.children.first else { return nil }
        return text
    }

    private func carouselNode(autoPlayInterval: Any) -> NudgeCarousel? {
        let column = NudgeParser().parse([
            "layout": [
                "children": [[
                    "type": "digia/carousel",
                    "props": ["images": ["https://example.com/a.png"], "autoPlayInterval": autoPlayInterval],
                ]],
            ],
        ])
        guard case .carousel(let carousel) = column?.children.first else { return nil }
        return carousel
    }

    private func fieldInput(minLength: JSONValue, maxLength: JSONValue) -> CanvasSurveyWireInput? {
        CanvasSurveyInputParser().parse([
            "type": .string("short_text"),
            "minLength": minLength,
            "maxLength": maxLength,
        ])
    }

    private func guideCampaign(delayInMs: Any, autoDelayMs: Any) throws -> CampaignModel? {
        let step: [String: Any] = [
            "id": "s1",
            "anchorKey": "buy_button",
            "delayInMs": delayInMs,
            "autoDelayMs": autoDelayMs,
        ]
        return try CampaignModel.fromJson([
            "id": "c1",
            "campaignKey": "k1",
            "campaignType": "guide",
            "templateConfig": ["templateType": "tooltip", "steps": [step]],
        ])
    }

    private func classicSurvey() -> SurveyConfigModel? {
        SurveyConfigModel.from(
            [
                "id": .string("s1"),
                "blocks": .array([
                    .object(["id": .string("b1"), "type": .string("number")]),
                    .object(["id": .string("b2"), "type": .string("nps")]),
                ]),
                "nodes": .array([
                    .object(["id": .string("n1"), "blockId": .string("b1")]),
                    .object(["id": .string("n2"), "blockId": .string("b2")]),
                ]),
            ],
            fallbackId: "fallback")
    }

    private func storyCanvas(durationSeconds: Double, startTimeMs: Double, durationMs: Double)
        -> [String: Any]
    {
        let emptyCanvas: [String: Any] = ["version": 2, "children": []]
        return [
            "version": 2, "canvasWidth": 360, "canvasHeight": 640,
            "children": [[
                "id": "story1", "kind": "widget",
                "rect": ["x": 0, "y": 0, "width": 1, "height": 1],
                "widget": ["type": "digia/canvasStory", "props": [
                    "pages": [[
                        "canvas": emptyCanvas,
                        "durationSeconds": durationSeconds,
                        "thumbnailPlayback": [
                            "startTimeMs": startTimeMs,
                            "durationMode": "fixed",
                            "durationMs": durationMs,
                        ],
                    ]],
                    "chromeCanvas": emptyCanvas,
                ]],
            ]],
        ]
    }
}
