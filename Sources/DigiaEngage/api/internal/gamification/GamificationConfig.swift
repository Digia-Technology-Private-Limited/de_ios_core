import Foundation

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

struct GamificationSlotConfig: Equatable, Sendable {
    let outcomeKey: String
    /// Passed to the skin untouched: the dashboard owns these keys and types.
    let values: [String: JSONValue]
}

/// The entry canvas of a non-direct campaign: the card the host draws in an
/// inline slot, or the window the story floater draws over the app. Either
/// way its tap runs canvas actions, and `Action.openGame` opens the game.
enum GamificationEntryCanvas: Equatable {
    case inline(InlineCanvasConfig)
    case floating(FloaterStoryConfig)
}

/// A parsed gamification campaign: the skin reference, its config, and how
/// the player gets to the full-screen game. Parsed in `CampaignModel.fromJson`
/// ("gamification"). A nil return skips the campaign; `CampaignBundle` already
/// logs every skip with the campaign key, so no log here.
struct GamificationConfig: Equatable {
    let skinId: String
    let skinVersion: Int
    /// The skin's declared `bridgeVersion`. A skin newer than
    /// `GameBridge.bridgeVersion` is never opened (see `bridgeSupported`).
    let bridgeVersion: Int?

    /// Whether this SDK speaks the skin's bridge: absent means a skin of this SDK's era.
    var bridgeSupported: Bool { (bridgeVersion ?? GameBridge.bridgeVersion) <= GameBridge.bridgeVersion }
    /// The skin's format label (`templateType`) is intentionally not stored:
    /// nothing reads it — an unknown or missing type still opens the skin,
    /// and the `init` message carries no type key. (Android carries no such
    /// field either.)
    /// `config.values`, carried opaquely until the `init` sends them.
    let values: [String: JSONValue]
    /// `config.slots`, read whenever present and passed through to `init`.
    let slots: [GamificationSlotConfig]
    /// `.unknown` stays unknown: an unrecognised or missing entry never opens
    /// a game — routing drops it as `unsupported_entry`.
    let entryKind: GamificationEntryKind
    /// The entry canvas for `inlineTeaser` / `floating`; nil for `direct`. `var` only so
    /// `CampaignConfigModel.withVideoPosters` can hand it the campaign's video posters.
    var entryCanvas: GamificationEntryCanvas?
    /// The rewards page title for this campaign's chances.
    let rewardsPageTitle: String?
    let showMute: Bool
    /// Whether the native X shows once the skin is ready; true unless the
    /// campaign hides it. Back and the skin's own `close` still close a game
    /// whose X is hidden.
    let showClose: Bool
    /// Whether a floating entry dismisses after its chance is played
    /// (`templateConfig.dismissAfterPlayed`, falling back to
    /// `surface.dismissAfterPlayed`); absent means it dismisses. When false,
    /// a `played` close keeps the floater so the player can reopen the skin
    /// and see the reward already won — mirroring Android. Inline entries
    /// never read it. No default here: the parser at `fromJson` defaults it,
    /// and a defaulted `let` would drop it from the memberwise init.
    let dismissAfterPlayed: Bool
    let bundleUrl: String
    let sensors: [GamificationSkinSensor]
    /// The skin's minimum SDK version for this platform
    /// (`config.minSdkVersion.ios`), or nil when the backend sends none. Kept
    /// here; the surface drops the campaign at routing when the requirement is
    /// newer than this SDK.
    let minSdkVersion: String?
    /// The inline slot of the `inlineTeaser` entry.
    let slotKey: String?
    /// `templateConfig.theme.fontFamily`, the skin's preferred family when the
    /// host sets none.
    let themeFontFamily: String?
    /// `templateConfig.theme.fonts[]`, `{family, url}` entries.
    let themeFonts: [[String: String]]

    /// `templateConfig` is the campaign's own; `campaignLevel` is the campaign
    /// object, read only for `bundleUrl`/`sensors` as a fallback — the backend
    /// adds them next to `templateConfig`, and either placement is accepted.
    static func fromJson(
        _ templateConfig: [String: Any], campaignLevel: [String: Any]? = nil,
        designTokens: DesignTokenCatalog = .empty
    ) -> GamificationConfig? {
        guard let skinId = nonBlank(templateConfig["skinId"]),
              let skinVersion = positiveInt(templateConfig["skinVersion"])
        else { return nil }
        let bundleUrl =
            nonBlank(templateConfig["bundleUrl"])
            ?? campaignLevel.flatMap { nonBlank($0["bundleUrl"]) }
        guard let bundleUrl, URL(string: bundleUrl) != nil else { return nil }

        // `entry` is `{ kind }` on the wire; a bare string is accepted too. An
        // unknown or missing kind stays `.unknown` — never a silent direct
        // open; routing drops it as `unsupported_entry`.
        let entryKind = entryKind(templateConfig["entry"])
        // The surface is always full screen; any legacy `surface.style` is ignored.
        let surface = templateConfig.object("surface")
        let slotKey = templateConfig.nonBlankString("slotKey")

        var entryCanvas: GamificationEntryCanvas?
        switch entryKind {
        case .inlineTeaser:
            // An inline teaser that cannot be read is kept with no entry canvas, so its
            // trigger is routed and dropped as `invalid_config` (`missing_config`)
            // instead of as an unknown campaign.
            entryCanvas = parseEntryCanvas(
                kind: entryKind, templateConfig: templateConfig, slotKey: slotKey,
                designTokens: designTokens)
        case .floating:
            entryCanvas = parseEntryCanvas(
                kind: entryKind, templateConfig: templateConfig, slotKey: slotKey,
                designTokens: designTokens)
            // No readable entry canvas means the player has nothing to tap.
            guard entryCanvas != nil else {
                log.w("Gamification campaign skipped — entry canvas unreadable (entry=\(entryKind.rawValue))")
                return nil
            }
        case .direct:
            break
        case .unknown:
            // No canvas to parse: routing drops it as `unsupported_entry`.
            break
        }

        let rawSensors =
            (templateConfig["sensors"] as? [Any])
            ?? (campaignLevel?["sensors"] as? [Any]) ?? []
        var sensors: [GamificationSkinSensor] = []
        sensors.reserveCapacity(rawSensors.count)
        for raw in rawSensors {
            let sensor = GamificationSkinSensor(wire: raw as? String)
            // A new sensor name skips only that sensor, never the campaign —
            // older SDKs keep working while the dashboard moves on.
            guard sensor != .unknown else {
                log.d("Gamification sensor skipped — unknown (sensor=\(raw))")
                continue
            }
            sensors.append(sensor)
        }

        let config = templateConfig.object("config") ?? [:]
        var values: [String: JSONValue] = [:]
        for (key, raw) in (config["values"] as? [String: Any]) ?? [:] {
            guard let mapped = GamificationJSON.value(raw) else {
                log.d("Gamification config value dropped — not JSON (key=\(key))")
                continue
            }
            values[key] = mapped
        }

        var slots: [GamificationSlotConfig] = []
        for rawSlot in config.objectArray("slots") {
            guard let outcomeKey = rawSlot.nonBlankString("outcomeKey") else {
                // Only this slot is left out, the campaign stays; Android and Flutter log it
                // as malformed_campaign_skipped too.
                log.e(
                    "Dropped — gamification slot without an outcomeKey",
                    campaign: CampaignParseScope.current?.campaignKey,
                    stage: .parse,
                    reason: TimelineReason.malformedCampaignSkipped
                )
                continue
            }
            var slotValues: [String: JSONValue] = [:]
            for (key, raw) in (rawSlot["values"] as? [String: Any]) ?? [:] {
                guard let mapped = GamificationJSON.value(raw) else {
                    log.d("Gamification slot value dropped — not JSON (key=\(key))")
                    continue
                }
                slotValues[key] = mapped
            }
            slots.append(GamificationSlotConfig(outcomeKey: outcomeKey, values: slotValues))
        }

        return GamificationConfig(
            skinId: skinId,
            skinVersion: skinVersion,
            bridgeVersion: positiveInt(templateConfig["bridgeVersion"]),
            values: values,
            slots: slots,
            entryKind: entryKind,
            entryCanvas: entryCanvas,
            rewardsPageTitle: templateConfig.nonBlankString("rewardsPageTitle")
                ?? campaignLevel?.nonBlankString("rewardsPageTitle"),
            showMute: templateConfig.bool("showMute", default: surface?.bool("showMute", default: false) ?? false),
            showClose: templateConfig.bool("showClose", default: surface?.bool("showClose", default: true) ?? true),
            dismissAfterPlayed: templateConfig.bool(
                "dismissAfterPlayed", default: surface?.bool("dismissAfterPlayed", default: true) ?? true),
            bundleUrl: bundleUrl,
            sensors: sensors,
            minSdkVersion: minSdkVersionIos(templateConfig: templateConfig),
            slotKey: slotKey,
            themeFontFamily: Self.themeFontFamily(templateConfig: templateConfig),
            themeFonts: Self.themeFonts(templateConfig: templateConfig),
        )
    }

    /// Non-blank with whitespace trimmed: a whitespace-only `skinId` or
    /// `bundleUrl` is absent, not a value. Local to gamification parsing —
    /// the shared `nonBlankString` stays `isEmpty`-only.
    private static func nonBlank(_ raw: Any?) -> String? {
        guard let string = raw as? String,
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return string
    }

    private static func themeObject(templateConfig: [String: Any]) -> [String: Any]? {
        (templateConfig["theme"] as? [String: Any])
            ?? (templateConfig["config"] as? [String: Any])?["theme"] as? [String: Any]
    }

    private static func themeFontFamily(templateConfig: [String: Any]) -> String? {
        themeObject(templateConfig: templateConfig)?.nonBlankString("fontFamily")
    }

    private static func themeFonts(templateConfig: [String: Any]) -> [[String: String]] {
        guard let array = themeObject(templateConfig: templateConfig)?["fonts"] as? [[String: Any]] else {
            return []
        }
        return array.compactMap { font in
            guard let family = (font["family"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !family.isEmpty,
                  let url = (font["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !url.isEmpty
            else { return nil }
            return ["family": family, "url": url]
        }
    }

    /// `config.minSdkVersion.ios` from the skin record: the minimum SDK that
    /// can run this skin. Nil when the backend sends none.
    private static func minSdkVersionIos(templateConfig: [String: Any]) -> String? {
        templateConfig.object("config")?.object("minSdkVersion")?.nonBlankString("ios")
    }

    /// Whether `candidate` is a newer dotted-numeric version than `base`.
    /// Nil when either is unreadable — an unreadable requirement never skips
    /// a campaign.
    static func isNewer(_ candidate: String, than base: String) -> Bool? {
        guard let newer = semver(candidate), let current = semver(base) else { return nil }
        if newer.0 != current.0 { return newer.0 > current.0 }
        if newer.1 != current.1 { return newer.1 > current.1 }
        if newer.2 != current.2 { return newer.2 > current.2 }
        return false
    }

    private static func semver(_ raw: String) -> (Int, Int, Int)? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            let digits = part.prefix(while: \.isNumber)
            guard !digits.isEmpty, digits.count == part.count, let value = Int(digits) else { return nil }
            numbers.append(value)
        }
        while numbers.count < 3 { numbers.append(0) }
        return (numbers[0], numbers[1], numbers[2])
    }

    private static func entryKind(_ raw: Any?) -> GamificationEntryKind {
        let wire = (raw as? [String: Any])?.string("kind") ?? (raw as? String)
        return GamificationEntryKind(wire: wire)
    }

    /// The teaser is the entry's canvas design, in the same shape the canvas
    /// editor saves for the matching surface: an inline card for `inlineTeaser`,
    /// a floater window for `floating`. The floater placement (`collapsed`,
    /// `controls`, `behavior`, `designWidth`) may sit on `templateConfig` or on
    /// the teaser; the teaser wins. A floating entry opens no story, so its
    /// tap runs canvas actions instead.
    private static func parseEntryCanvas(
        kind: GamificationEntryKind,
        templateConfig: [String: Any],
        slotKey: String?,
        designTokens: DesignTokenCatalog
    ) -> GamificationEntryCanvas? {
        guard let teaser = templateConfig.object("teaser"), teaser.object("canvas") != nil
        else { return nil }
        switch kind {
        case .inlineTeaser:
            var json = teaser
            if json.nonBlankString("slotKey") == nil, let slotKey { json["slotKey"] = slotKey }
            guard var config = (try? InlineCanvasConfig.fromJson(json, designTokens: designTokens)) ?? nil
            else { return nil }
            config.variableSchemas = NudgeConfig.parseVariableSchemas(templateConfig)
            return .inline(config)
        case .floating:
            var json = teaser
            for key in ["designWidth", "collapsed", "controls", "behavior"] where json[key] == nil {
                json[key] = templateConfig[key]
            }
            guard var config = (try? FloaterStoryConfig.fromJson(
                json, designTokens: designTokens, requiresStory: false)) ?? nil
            else { return nil }
            // The entry's `variables` / `contextVariables` sit beside the teaser on
            // `templateConfig`, the campaign's own schemas (as on Android and Flutter), so
            // its text does not resolve to "".
            config.variableSchemas = NudgeConfig.parseVariableSchemas(templateConfig)
            return .floating(config)
        case .direct:
            return nil
        case .unknown:
            // Unreachable: only teaser and floating kinds parse a canvas. Nil
            // either way — routing drops `.unknown` before it can render.
            return nil
        }
    }

    /// A positive integer that is not a boolean: JSON booleans bridge to
    /// `NSNumber`, so a bare `as? Int` would read `true` as `1`.
    private static func positiveInt(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let value = number.intValue
        return value > 0 ? value : nil
    }
}
