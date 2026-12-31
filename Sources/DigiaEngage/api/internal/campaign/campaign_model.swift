import Foundation

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

// Ported from Android `CampaignModel.kt`. Survey campaigns are delivered as the
// campaign's `surveyConfig` (or a `templateConfig` with `templateType ==
// "survey"`) and parsed into a `SurveyConfigModel`, mirroring Android.

enum CampaignConfigModel: Equatable {
    case guide(GuideConfigModel)
    case nudge(NudgeConfig)
    case inline(InlineCarouselConfig)
    case banner(InlineBannerConfig)
    /// A free-form Canvas campaign in a slot — the only inline kind whose content
    /// is authored rather than filled into a fixed shape, and so the only one
    /// that reuses the shared Canvas renderer.
    case inlineCanvas(InlineCanvasConfig)
    case story(InlineStoryConfig)
    case survey(SurveyConfigModel)
    case floater(FloaterConfig)
    case gamification(GamificationConfig)
    /// The floater family's second member: a small floating **canvas** window that opens
    /// a full-screen story on tap. Shares the PiP's window vocabulary and none of its media.
    case floaterStory(FloaterStoryConfig)
    /// The launch splash. It has no trigger and no rule, so no router or picker ever selects it:
    /// the splash module reads it straight from the bundle. See `SplashConfig`.
    case splash(SplashConfig)
    /// A reels campaign: a vertical, full-screen video player with an entry point.
    case reels(ReelsConfig)
    /// A campaign of a type this build knows whose config cannot render (a reels campaign with no
    /// valid reel, say). Kept, so a trigger for it drops as `invalid_config` rather than as an
    /// unknown key. `reason` is that drop's detail.
    case invalidConfig(reason: String)
    /// A campaign whose type this SDK recognises but cannot render. Kept in
    /// the store for diagnostics rather than dropped, so the store mirrors the
    /// full set of campaigns the backend returned.
    case unsupported(UnsupportedCampaignConfig)
}

extension CampaignConfigModel {
    /// This config carrying the campaign's `videoPosters`, for every kind that can show a video.
    /// A campaign with no posters is returned as it is, so one without the field is unchanged.
    func withVideoPosters(_ posters: VideoPosters) -> CampaignConfigModel {
        guard !posters.isEmpty else { return self }
        switch self {
        case .guide(var value):
            value.videoPosters = posters
            return .guide(value)
        case .nudge(var value):
            value.videoPosters = posters
            return .nudge(value)
        case .inlineCanvas(var value):
            value.videoPosters = posters
            return .inlineCanvas(value)
        case .story(var value):
            value.videoPosters = posters
            return .story(value)
        case .survey(var value):
            value.videoPosters = posters
            return .survey(value)
        case .floater(var value):
            value.videoPosters = posters
            return .floater(value)
        case .floaterStory(var value):
            value.videoPosters = posters
            return .floaterStory(value)
        case .reels(let value):
            return .reels(value.withVideoPosters(posters))
        case .gamification(var value):
            switch value.entryCanvas {
            case .inline(var entry)?:
                entry.videoPosters = posters
                value.entryCanvas = .inline(entry)
            case .floating(var entry)?:
                entry.videoPosters = posters
                value.entryCanvas = .floating(entry)
            case nil:
                break
            }
            return .gamification(value)
        // A carousel or banner draws images only. A splash already gets its posters from
        // `SplashMedia`, which writes them into the canvas JSON as `props.poster`.
        case .inline, .banner, .splash, .unsupported, .invalidConfig:
            return self
        }
    }
}

/// Why a campaign type cannot be rendered here.
struct UnsupportedCampaignConfig: Equatable {
    let reason: String
}

struct CampaignModel: Equatable {
    let id: String
    let campaignKey: String
    let campaignType: String
    var config: CampaignConfigModel
    let targetScreenNames: [String]
    /// The variables the campaign declares, whatever its kind.
    ///
    /// Read once from the authored JSON at parse time rather than gathered back out of
    /// the per-kind config, so a new kind cannot forget to expose them. Android and
    /// Flutter model it the same way.
    var variableSchemas: [VariableSchema] = []
    // Opaque capping policy from the dashboard; nil = "No cap" / inline.
    // Used natively for nudge + survey only (guides cap in JS on RN).
    var frequency: FrequencyPolicy? = nil
    /// Whether this campaign may only be shown to certain people.
    ///
    /// The bundle says *that* a campaign is targeted, never at whom — audience
    /// names never reach the device. Which of them apply to the current user
    /// comes from ``UserContextManager``.
    var audienceGated: Bool = false
    /// When the campaign last changed, as the server sent it. The splash cache compares it as a
    /// string to know whether to download again.
    var updatedAt: String? = nil
    /// The compiled DMC rule, when Digia owns the decision to show it.
    ///
    /// Nil means another engagement platform owns it: it fires only when that
    /// platform calls in. Non-nil means the SDK evaluates the rule on each
    /// signal and fires the campaign itself.
    var rule: CampaignRule? = nil
    /// The campaign's authored guide JSON, verbatim, retained for guide campaigns only.
    ///
    /// The React Native renderer draws tooltips and spotlights in JS from this exact
    /// object — it has no campaign store of its own — so it must survive parsing
    /// unmodified rather than being rebuilt from ``guideConfig``, which is this core's
    /// own lossy projection of it. Nothing native reads it; every other campaign type
    /// leaves it nil so a bundle costs no extra memory for it.
    var guideTemplateJson: String? = nil

    var guideConfig: GuideConfigModel? {
        if case let .guide(value) = config { return value }
        return nil
    }

    var storyConfig: InlineStoryConfig? {
        if case let .story(value) = config { return value }
        return nil
    }

    var bannerConfig: InlineBannerConfig? {
        if case let .banner(value) = config { return value }
        return nil
    }

    var nudgeConfig: NudgeConfig? {
        if case let .nudge(value) = config { return value }
        return nil
    }

    var surveyConfig: SurveyConfigModel? {
        if case let .survey(value) = config { return value }
        return nil
    }

    var floaterStoryConfig: FloaterStoryConfig? {
        if case let .floaterStory(value) = config { return value }
        return nil
    }

    var floaterConfig: FloaterConfig? {
        if case let .floater(value) = config { return value }
        return nil
    }

    var splashConfig: SplashConfig? {
        if case let .splash(value) = config { return value }
        return nil
    }

    var gamificationConfig: GamificationConfig? {
        if case let .gamification(value) = config { return value }
        return nil
    }

    /// A gamification campaign's floating entry, shaped as the story floater it
    /// reuses (same key, so payloads, caps and analytics stay the campaign's own).
    /// Nil unless this campaign carries a floating entry canvas.
    var floatingEntryCampaign: CampaignModel? {
        guard case .floating(let floater)? = gamificationConfig?.entryCanvas else { return nil }
        return CampaignModel(
            id: id,
            campaignKey: campaignKey,
            campaignType: "floater",
            config: .floaterStory(floater),
            targetScreenNames: targetScreenNames,
            variableSchemas: variableSchemas,
            frequency: frequency,
            audienceGated: audienceGated,
            rule: rule
        )
    }

    /// The inline slot this campaign fills; nil for any other campaign.
    var inlineSlotKey: String? {
        switch config {
        case .inline(let value): return value.slotKey
        case .story(let value): return value.slotKey
        case .banner(let value): return value.slotKey
        case .inlineCanvas(let value): return value.slotKey
        case .gamification(let value):
            if case .inline(let entry)? = value.entryCanvas { return entry.slotKey }
            return nil
        // An inline reels entry (inSlot or canvas) fills its slot like any inline campaign;
        // direct and floating reels stay overlay competitors.
        case .reels(let value):
            switch value.entry {
            case .inSlot(let slotKey, _, _): return slotKey
            case .inlineCanvas(let card): return card.slotKey
            case .direct, .floating: return nil
            }
        default: return nil
        }
    }

    /// The rule priority when Digia decides this campaign; nil otherwise.
    var rulePriority: Double? {
        if case .valid(let rule) = rule { return rule.priority }
        return nil
    }

    /// Whether this campaign may render while the host is on `currentScreen`.
    ///
    /// An untargeted campaign (empty ``targetScreenNames``) always passes. A
    /// targeted one requires an exact match, so a nil current screen — the host
    /// never called `setCurrentScreen`, or cleared it — drops it.
    func allowsScreen(_ currentScreen: String?) -> Bool {
        if targetScreenNames.isEmpty { return true }
        guard let currentScreen else { return false }
        return targetScreenNames.contains(currentScreen)
    }

    /// Whether this campaign may be shown to the current user.
    ///
    /// An untargeted campaign always passes. A targeted one must appear in
    /// `eligibleCampaigns`, which the backend worked out for this user — so an
    /// unidentified user, or one whose context never arrived, sees no targeted
    /// campaign at all.
    func allowsUser(_ eligibleCampaigns: [String]) -> Bool {
        !audienceGated || eligibleCampaigns.contains(campaignKey)
    }

    static func fromJson(
        _ json: [String: Any],
        designTokens: DesignTokenCatalog = .empty,
        devicePlatform: String? = nil,
        timeAnchor: TrustedTimeAnchor? = nil
    ) throws -> CampaignModel? {
        guard let selectedJson = try selectForDevice(json, devicePlatform: devicePlatform) else { return nil }
        guard let id = selectedJson.nonBlankString("id") ?? selectedJson.nonBlankString("_id") else { return nil }
        guard let campaignKey = selectedJson.nonBlankString("campaignKey") else { return nil }
        guard let campaignType = selectedJson.nonBlankString("campaignType") else { return nil }
        let targetScreenNames = selectedJson.object("targetScreenNames")?.stringArray("names") ?? []

        let config: CampaignConfigModel
        switch campaignType {
        case "guide":
            guard let guideConfig = try parseGuideConfig(
                selectedJson,
                fallbackId: id,
                designTokens: designTokens
            ) else { return nil }
            config = .guide(guideConfig)
        case "nudge":
            guard let templateConfig = selectedJson.object("templateConfig"),
                  let nudgeConfig = try NudgeConfig.fromJson(templateConfig, designTokens: designTokens) else { return nil }
            config = .nudge(nudgeConfig)
        case "inline":
            guard let templateConfig = selectedJson.object("templateConfig") else { return nil }
            if templateConfig["stateful"] != nil {
                let schemas = NudgeConfig.parseVariableSchemas(templateConfig)
                guard let stateful = try StatefulTimerConfig.fromJson(
                    templateConfig,
                    designTokens: designTokens,
                    timeAnchor: timeAnchor,
                    variableDefaults: Dictionary(
                        schemas.filter(\.hasFallback).map { ($0.name, $0.fallbackValue) }
                    ) { _, last in last }
                ), var canvasConfig = InlineCanvasConfig.fromStatefulJson(
                    templateConfig,
                    stateful: stateful
                ) else {
                    let stateful = templateConfig["stateful"] as? [String: Any]
                    if timeAnchor != nil {
                        _ = try CampaignParseScope.acceptsVersion(
                            stateful.map(StatefulTimerConfig.version) ?? 1, supported: 1)
                    } else {
                        throw CampaignParseScope.report(
                            "Campaign skipped — timer needs server time, and the fetch had none",
                            reason: TimelineReason.campaignUnsupported,
                            extras: ["precondition": "server_time_missing"]
                        )
                    }
                    return nil
                }
                canvasConfig.variableSchemas = schemas
                config = .inlineCanvas(canvasConfig)
                break
            }
            switch templateConfig.string("templateType", default: "carousel") {
            case "banner":
                guard let bannerConfig = InlineBannerConfig.fromJson(templateConfig) else { return nil }
                config = .banner(bannerConfig)
            case "story":
                guard let storyConfig = InlineStoryConfig.fromJson(templateConfig) else { return nil }
                config = .story(storyConfig)
            // `canvasCarousel` and `canvasStory` are inline canvases whose canvas
            // contains one extra widget — the payloads are otherwise identical,
            // and the strip or rail is drawn by that widget's renderer. So
            // neither needs a campaign type of its own; the dashboard keeps the
            // distinct subtypes only to guarantee the widget is present and
            // undeletable.
            case "canvas", "canvasCarousel", "canvasStory":
                guard var canvasConfig = try InlineCanvasConfig.fromJson(
                    templateConfig,
                    designTokens: designTokens
                ) else { return nil }
                canvasConfig.variableSchemas = NudgeConfig.parseVariableSchemas(templateConfig)
                config = .inlineCanvas(canvasConfig)
            default:
                guard let carouselConfig = InlineCarouselConfig.fromJson(templateConfig) else { return nil }
                config = .inline(carouselConfig)
            }
        case "survey":
            guard let surveyConfig = try parseSurveyConfig(
                selectedJson,
                fallbackId: id,
                designTokens: designTokens
            ) else { return nil }
            config = .survey(surveyConfig)
        case "floater":
            guard let templateConfig = selectedJson.object("templateConfig") else { return nil }
            // Two template shapes under one campaign type: `pip` is a media window,
            // `floaterStory` a canvas window that opens a story — the same way `inline`
            // carries `carousel` / `story` / `banner`.
            if templateConfig.string("templateType", default: "pip") == "floaterStory" {
                guard let storyConfig = try FloaterStoryConfig.fromJson(
                    templateConfig, designTokens: designTokens
                ) else { return nil }
                config = .floaterStory(storyConfig)
            } else {
                guard let floaterConfig = try FloaterConfig.fromJson(
                    templateConfig, designTokens: designTokens
                ) else { return nil }
                config = .floater(floaterConfig)
            }
        case "gamification":
            guard let templateConfig = selectedJson.object("templateConfig"),
                  let gamificationConfig = GamificationConfig.fromJson(
                      templateConfig, campaignLevel: selectedJson, designTokens: designTokens)
            else { return nil }
            config = .gamification(gamificationConfig)
        case "reels":
            switch try ReelsConfig.fromJson(
                selectedJson.object("templateConfig"), campaignKey: campaignKey, designTokens: designTokens)
            {
            case .ok(let reelsConfig): config = .reels(reelsConfig)
            case .invalid(let reason): config = .invalidConfig(reason: reason)
            }
        case "splash":
            guard let templateConfig = selectedJson.object("templateConfig"),
                  let splashConfig = SplashConfig.fromJson(
                      templateConfig: templateConfig, campaign: selectedJson, designTokens: designTokens)
            else { return nil }
            config = .splash(splashConfig)
        default:
            config = .unsupported(
                UnsupportedCampaignConfig(
                    reason: "\(campaignType) rendering is not supported in this SDK"))
        }

        let frequency = FrequencyPolicy.fromJson(selectedJson.object("frequency"))
        var rule = selectedJson["rule"].flatMap { $0 is NSNull ? nil : parseRule($0) }
        // A window this SDK cannot count must not show uncapped, so the campaign
        // is unsupported, the same as an unknown operator.
        if case .valid? = rule, let window = frequency?.maxPerWindow, !window.isSupported {
            rule = .invalid(InvalidRule(reason: .unsupportedFeature, detail: "frequency window \(window.window)"))
        }

        return CampaignModel(
            id: id,
            campaignKey: campaignKey,
            campaignType: campaignType,
            config: config.withVideoPosters(VideoPosters.from(selectedJson["videoPosters"])),
            targetScreenNames: targetScreenNames,
            variableSchemas: parseCampaignVariableSchemas(selectedJson),
            frequency: frequency,
            audienceGated: selectedJson["audienceGated"] as? Bool == true,
            updatedAt: selectedJson.nonBlankString("updatedAt"),
            rule: rule,
            guideTemplateJson: campaignType == "guide"
                // Authored under either key depending on the campaign's age; both carry
                // the same `{ templateType, steps, variables }` shape the JS renderer reads.
                ? encodeGuideTemplate(
                    selectedJson.object("templateConfig") ?? selectedJson.object("guideConfig")
                )
                : nil
        )
    }

    /// The variables a campaign declares, from whichever authored block carries them:
    /// `templateConfig`, else `guideConfig`, else `surveyConfig` (Android's order).
    private static func parseCampaignVariableSchemas(_ json: [String: Any]) -> [VariableSchema] {
        for key in ["templateConfig", "guideConfig", "surveyConfig"] {
            if let block = json.object(key) {
                let schemas = NudgeConfig.parseVariableSchemas(block)
                if !schemas.isEmpty { return schemas }
            }
        }
        return []
    }

    /// Re-serialises the authored guide object for the out-of-process renderer.
    ///
    /// `JSONSerialization` is the one thing here that can throw on otherwise valid-looking
    /// input (a non-JSON value smuggled into the dictionary), and a guide that cannot be
    /// re-encoded must degrade to "this campaign has no renderable content" rather than
    /// take the parse down with it — every other campaign in the bundle is still good.
    private static func encodeGuideTemplate(_ template: [String: Any]?) -> String? {
        guard let template,
              let data = JSONSafe.data(template)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func selectForDevice(
        _ json: [String: Any],
        devicePlatform: String?
    ) throws -> [String: Any]? {
        if let platforms = json["deliveryPlatforms"] as? [Any], !platforms.isEmpty {
            guard let devicePlatform,
                  platforms.contains(where: { $0 as? String == devicePlatform })
            else { return nil }
        }

        guard let template = json["templateConfig"] as? [String: Any],
              let steps = template["steps"] as? [Any],
              // Audit P0-15: JSONSafe — try? does not catch the ObjC
              // NSInvalidArgumentException a -inf/NaN in the campaign JSON raises.
              let data = JSONSafe.data(json),
              let copy = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var copiedSteps = copy["templateConfig"] as? [String: Any],
              var copiedStepsArray = copiedSteps["steps"] as? [Any]
        else { return json }

        for (index, step) in steps.enumerated() {
            guard let step = step as? [String: Any],
                  let target = step["target"] as? [String: Any],
                  target["type"] as? String == "anchorless"
            else { continue }
            let version = target.isAbsent("version") ? 1 : target.int("version", default: -1)
            guard try CampaignParseScope.acceptsVersion(version, supported: 1) else { return nil }
            guard let variants = target["variants"] else { continue }
            guard let devicePlatform,
                  let variantMap = variants as? [String: Any],
                  let variant = variantMap[devicePlatform] as? [String: Any],
                  variant["devicePlatform"] as? String == devicePlatform
            else {
                throw CampaignParseScope.report(
                    "Campaign skipped — no anchorless variant for this platform",
                    reason: TimelineReason.campaignUnsupported,
                    extras: ["precondition": "platform_variant_missing"]
                )
            }

            var selected = variant
            selected["type"] = "anchorless"
            selected["version"] = target["version"]
            guard var copiedStep = copiedStepsArray[index] as? [String: Any] else { return nil }
            copiedStep["target"] = selected
            copiedStepsArray[index] = copiedStep
        }

        copiedSteps["steps"] = copiedStepsArray
        var selected = copy
        selected["templateConfig"] = copiedSteps
        return selected
    }

    // ── survey parsing ────────────────────────────────────────────────────────

    private static func parseSurveyConfig(
        _ json: [String: Any],
        fallbackId: String,
        designTokens: DesignTokenCatalog
    ) throws -> SurveyConfigModel? {
        let raw: [String: Any]?
        if let survey = json["surveyConfig"] as? [String: Any] {
            raw = survey
        } else if let template = json["templateConfig"] as? [String: Any],
                  (template["templateType"] as? String) == "survey" {
            raw = template
        } else {
            raw = nil
        }
        guard let raw, let converted = surveyJSONObject(raw) else { return nil }
        let variableSchemas = NudgeConfig.parseVariableSchemas(json.object("templateConfig") ?? raw)
        if raw.string("layoutMode") == "canvas" {
            return try CanvasSurveyConfigParser.from(
                converted,
                fallbackId: fallbackId,
                designTokens: designTokens,
                variableSchemas: variableSchemas
            )
        }
        return SurveyConfigModel.from(
            converted,
            fallbackId: fallbackId,
            variableSchemas: variableSchemas
        )
    }

    // ── guide parsing ─────────────────────────────────────────────────────────

    private static func parseGuideConfig(
        _ json: [String: Any],
        fallbackId: String,
        designTokens: DesignTokenCatalog
    ) throws -> GuideConfigModel? {
        if let guideJson = json.object("guideConfig") {
            // Variables may live on guideConfig or on the sibling templateConfig
            let templateSchemas = json.object("templateConfig").map(NudgeConfig.parseVariableSchemas) ?? []
            let schemas = templateSchemas.isEmpty ? NudgeConfig.parseVariableSchemas(guideJson) : templateSchemas
            return try parseGuideSteps(
                guideJson,
                fallbackId: fallbackId,
                variableSchemas: schemas,
                designTokens: designTokens
            )
        }
        if let templateJson = json.object("templateConfig") {
            let templateType = templateJson.string("templateType")
            if templateType == "tooltip" || templateType == "spotlight" {
                let schemas = NudgeConfig.parseVariableSchemas(templateJson)
                return try parseFlatGuideTemplate(
                    templateJson,
                    fallbackId: fallbackId,
                    variableSchemas: schemas,
                    designTokens: designTokens
                )
            }
        }
        return nil
    }

    private static func parseGuideSteps(
        _ guideJson: [String: Any],
        fallbackId: String,
        variableSchemas: [VariableSchema],
        designTokens: DesignTokenCatalog
    ) throws -> GuideConfigModel? {
        let guideId = guideJson.nonBlankString("id") ?? guideJson.nonBlankString("_id") ?? fallbackId
        guard let stepsArr = guideJson["steps"] as? [Any] else { return nil }
        return try buildGuideConfig(
            guideId: guideId,
            multiStep: guideJson.bool("multiStep", default: false),
            stepsArr: stepsArr,
            displayStyle: nil,
            variableSchemas: variableSchemas,
            designTokens: designTokens,
            designWidth: defaultCampaignCanvasDesignWidth,
            widgetJsonForStep: { stepJson in stepJson.object("widgetConfig") }
        )
    }

    private static func parseFlatGuideTemplate(
        _ templateJson: [String: Any],
        fallbackId: String,
        variableSchemas: [VariableSchema],
        designTokens: DesignTokenCatalog
    ) throws -> GuideConfigModel? {
        guard let stepsArr = templateJson["steps"] as? [Any] else { return nil }
        let rawDesignWidth = CGFloat(templateJson.double(
            "designWidth",
            default: Double(defaultCampaignCanvasDesignWidth)
        ))
        return try buildGuideConfig(
            guideId: templateJson.nonBlankString("templateId") ?? fallbackId,
            multiStep: stepsArr.count > 1,
            stepsArr: stepsArr,
            displayStyle: templateJson.string("templateType", default: "tooltip"),
            variableSchemas: variableSchemas,
            designTokens: designTokens,
            designWidth: rawDesignWidth.isFinite && rawDesignWidth > 0
                ? rawDesignWidth
                : defaultCampaignCanvasDesignWidth,
            widgetJsonForStep: { stepJson in
                var widget = stepJson
                widget["outsideTapBehavior"] = templateJson.string(
                    "outsideTapBehavior",
                    default: "next"
                )
                return widget
            }
        )
    }

    private static func buildGuideConfig(
        guideId: String,
        multiStep: Bool,
        stepsArr: [Any],
        displayStyle: String?,
        variableSchemas: [VariableSchema],
        designTokens: DesignTokenCatalog,
        designWidth: CGFloat,
        widgetJsonForStep: ([String: Any]) -> [String: Any]?
    ) throws -> GuideConfigModel? {
        var steps: [GuideStepModel] = []
        let hasRawAnchorlessStep = stepsArr.contains { element in
            guard let step = element as? [String: Any],
                  let target = step.object("target")
            else { return false }
            return target.string("type") == "anchorless"
        }

        for (index, element) in stepsArr.enumerated() {
            guard let stepJson = element as? [String: Any] else { continue }
            let explicitStepId = stepJson.nonBlankString("stepId")
            let stepId = explicitStepId
                ?? stepJson.nonBlankString("id")
                ?? stepJson.string("_id")
            let configuredAnchorKey = stepJson.nonBlankString("anchorKey")
            let anchorlessTarget = stepJson.object("target")
                .flatMap { JSONSafe.data($0) }
                .flatMap(AnchorlessTarget.decode)
            let target: GuideTarget
            if let anchorKey = configuredAnchorKey, anchorlessTarget == nil {
                target = .registeredAnchor(anchorKey)
            } else if configuredAnchorKey == nil, let anchorless = anchorlessTarget {
                target = .anchorless(anchorless)
            } else {
                continue
            }
            guard let widgetJson = widgetJsonForStep(stepJson) else { continue }
            if displayStyle != nil {
                let outsideTapBehavior = widgetJson.string("outsideTapBehavior", default: "next")
                guard outsideTapBehavior == "next" || outsideTapBehavior == "nothing" else {
                    return nil
                }
            }
            let widgetConfig = try GuideStepWidgetConfig.fromJson(
                widgetJson,
                displayStyle: displayStyle,
                designTokens: designTokens
            )
            if case .anchorless = target {
                let outsideTapBehavior = widgetJson.string("outsideTapBehavior", default: "next")
                guard displayStyle == "spotlight",
                      explicitStepId != nil,
                      widgetConfig.layoutMode == "canvas",
                      widgetConfig.canvas != nil,
                      outsideTapBehavior == "next" || outsideTapBehavior == "nothing"
                else { return nil }
            }
            steps.append(
                GuideStepModel(
                    id: stepId,
                    sequenceOrder: stepJson.int("sequenceOrder", default: index),
                    target: target,
                    displayStyle: displayStyle ?? stepJson.string("displayStyle", default: "tooltip"),
                    widgetConfig: widgetConfig,
                    advanceTrigger: stepJson.string("advanceTrigger", default: "tap"),
                    // Audit P0-09/C-4: clamp at parse — NSNumber.intValue saturates
                    // huge JSON numbers to Int.max, and the sink multiplies by
                    // 1e9 (UInt64 overflow past ~2e13 ms). NaN is safe downstream
                    // but still clamped to 0 here for one definition of "delay".
                    autoDelayMs: stepJson["autoDelayMs"] != nil
                        ? min(max(stepJson.int("autoDelayMs", default: 0), 0), ClientLimits.delayMs) : nil,
                    delayInMs: displayStyle != nil && stepJson["delayInMs"] != nil
                        ? min(max(stepJson.int("delayInMs", default: 0), 0), ClientLimits.delayMs)
                        : nil,
                    passThroughTap: strictBool(stepJson["passThroughTap"]),
                    advanceOnTap: strictBool(stepJson["advanceOnTap"])
                )
            )
        }

        let anchorlessTargets = steps.compactMap { step -> AnchorlessTarget? in
            if case let .anchorless(target) = step.target { return target }
            return nil
        }
        if hasRawAnchorlessStep {
            guard steps.count == stepsArr.count,
                  anchorlessTargets.count == steps.count,
                  Set(steps.map(\.id)).count == steps.count,
                  Set(anchorlessTargets.map(\.pageKey)).count == 1
            else { return nil }
        }
        return GuideConfigModel(
            id: guideId,
            multiStep: multiStep,
            designWidth: designWidth,
            steps: steps.sorted { $0.sequenceOrder < $1.sequenceOrder },
            variableSchemas: variableSchemas
        )
    }
}

/// A JSON boolean, strictly: a number (`1`), a string or anything else is `false`.
private func strictBool(_ value: Any?) -> Bool {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) == CFBooleanGetTypeID()
    else { return false }
    return number.boolValue
}

// MARK: - [String: Any] → JSONValue bridge (survey config)

/// Converts a Foundation JSON object (`[String: Any]` from JSONSerialization)
/// into the SDK's `JSONValue` tree, which the survey parser consumes.
private func surveyJSONObject(_ dictionary: [String: Any]) -> [String: JSONValue]? {
    var result: [String: JSONValue] = [:]
    for (key, value) in dictionary {
        guard let mapped = surveyJSONValue(value) else { return nil }
        result[key] = mapped
    }
    return result
}

private func surveyJSONValue(_ value: Any) -> JSONValue? {
    switch value {
    case let string as String:
        return .string(string)
    // Bool must be checked before NSNumber/Int: JSONSerialization yields NSNumber
    // for both, and `as? Int` would also match a boolean.
    case let bool as Bool where value is Bool || CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID():
        return .bool(bool)
    case let int as Int:
        return .int(int)
    case let double as Double:
        return .double(double)
    case let number as NSNumber:
        // CFBoolean already handled above; treat the rest numerically.
        return .double(number.doubleValue)
    case let array as [Any]:
        var values: [JSONValue] = []
        for item in array {
            guard let mapped = surveyJSONValue(item) else { return nil }
            values.append(mapped)
        }
        return .array(values)
    case let object as [String: Any]:
        guard let mapped = surveyJSONObject(object) else { return nil }
        return .object(mapped)
    case is NSNull:
        return .null
    default:
        return nil
    }
}
