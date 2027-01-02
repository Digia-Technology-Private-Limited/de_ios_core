import Foundation
import UIKit

// Ported from Android `InlineStoryConfig.kt`.

struct StoryCtaAction: Equatable {
    let type: String
    let url: String?

    static func fromJson(_ json: [String: Any]) -> StoryCtaAction {
        StoryCtaAction(
            type: json.string("type", default: "dismiss"),
            url: json.nonBlankString("url")
        )
    }
}

struct StoryItemConfig: Equatable {
    let type: StoryMediaType
    let url: String
    let duration: Int?
    var thumbnailPlayback: StoryThumbnailPlaybackConfig = StoryThumbnailPlaybackConfig()
    var thumbnail: StoryThumbnailConfig?
    var boxFit: StoryMediaFit = .cover
    var thumbnailBoxFit: StoryMediaFit = .cover
    var ctaEnabled: Bool = false
    var ctaText: String?
    var ctaFontWeight: Int = 600
    var ctaTextColor: String = "#FFFFFF"
    var ctaBackgroundColor: String = "#4945FF"
    var ctaCornerRadius: Int = 8
    var ctaAction: StoryCtaAction?
    var actions: [EngageAction] = []
    /// A video item's rail-card-only poster (D20); the viewer never reads it. See ``storyRailItem(_:)``.
    var railPosterUrl: String?

    static func fromJson(_ json: [String: Any]) -> StoryItemConfig? {
        guard let url = json["url"] as? String, !url.isEmpty else { return nil }
        let ctaActionJson = json.object("ctaAction")
        let actions = ctaActionJson?["steps"] != nil
            ? EngageActionParser().parse(ctaActionJson)
            : parseStoryActions(ctaActionJson)
        let ctaAction = ctaActionJson.map(StoryCtaAction.fromJson)
        let mediaType = StoryMediaType.fromWireValue(
            json.string("type", default: "image")
        )
        return StoryItemConfig(
            type: mediaType,
            url: url,
            duration: json.positiveInt("duration"),
            thumbnailPlayback: StoryThumbnailPlaybackConfig.fromJson(
                json.object("thumbnailPlayback")
            ),
            thumbnail: StoryThumbnailConfig.fromJson(json.object("thumbnail")),
            boxFit: StoryMediaFit.fromWireValue(
                json.string("boxFit", default: "cover"),
                mediaType: mediaType
            ),
            thumbnailBoxFit: StoryMediaFit.fromWireValue(
                json.string("thumbnailBoxFit", default: "cover"),
                mediaType: mediaType
            ),
            ctaEnabled: storyBool(json["ctaEnabled"], default: false),
            ctaText: json.nonBlankString("ctaText"),
            ctaFontWeight: DigiaFontWeight.value(json["ctaFontWeight"], default: 600),
            ctaTextColor: json.nonBlankString("ctaTextColor") ?? "#FFFFFF",
            ctaBackgroundColor: json.nonBlankString("ctaBackgroundColor") ?? "#4945FF",
            ctaCornerRadius: json.int("ctaCornerRadius", default: 8),
            ctaAction: ctaAction,
            actions: actions,
            railPosterUrl: mediaType == .video ? railPosterUrlOf(json["railPosterUrl"]) : nil
        )
    }

    private static func parseStoryActions(
        _ ctaAction: [String: Any]?
    ) -> [EngageAction] {
        let type = ctaAction?.string("type", default: "dismiss") ?? "dismiss"
        let url = ctaAction?.nonBlankString("url")
        return switch type {
        case "deepLink": [url.map { .openDeeplink($0) }, .dismiss].compactMap { $0 }
        case "openUrl": [url.map { .openUrl($0) }, .dismiss].compactMap { $0 }
        default: [.dismiss]
        }
    }
}

/// Accepts a JSON bool or the strings "true"/"false" (as Android's optBoolean does).
private func storyBool(_ raw: Any?, default fallback: Bool) -> Bool {
    switch raw {
    case let value as Bool: return value
    case let value as String:
        switch value.lowercased() {
        case "true": return true
        case "false": return false
        default: return fallback
        }
    default: return fallback
    }
}

enum StoryThumbnailConfig: Equatable {
    case image(source: String, fit: StoryMediaFit, placeholder: ImagePlaceholder?)
    case color(String)

    static func fromJson(_ json: [String: Any]?) -> StoryThumbnailConfig? {
        guard let json else { return nil }
        switch json.string("type", default: "") {
        case "image":
            guard let source = json.object("src")?.nonBlankString("imageSrc") else { return nil }
            return .image(
                source: source,
                fit: StoryMediaFit.fromWireValue(
                    json.string("fit", default: "cover"),
                    mediaType: .image
                ),
                placeholder: ImagePlaceholder.from(json.object("placeholder"))
            )
        case "color":
            guard let color = json.nonBlankString("color") else { return nil }
            return .color(color)
        default:
            return nil
        }
    }
}

enum StoryMediaFit: String, Hashable {
    case cover
    case contain
    case fill

    static func fromWireValue(_ value: String, mediaType: StoryMediaType) -> StoryMediaFit {
        switch value {
        case "contain": .contain
        case "fill" where mediaType == .image: .fill
        default: .cover
        }
    }
}

enum StoryMediaType: String, Hashable {
    case image
    case video

    static func fromWireValue(_ value: String) -> StoryMediaType {
        value == "video" ? .video : .image
    }
}

enum StoryThumbnailDurationMode: String, Hashable {
    case full
    case fixed
}

struct StoryThumbnailPlaybackConfig: Equatable {
    var startTimeMs: Int64 = 0
    var durationMode: StoryThumbnailDurationMode = .full
    var durationMs: Int64?

    static func fromJson(_ json: [String: Any]?) -> StoryThumbnailPlaybackConfig {
        guard let json else { return StoryThumbnailPlaybackConfig() }
        let rawStart = json.double("startTimeMs", default: 0)
        let start =
            rawStart.isFinite && rawStart >= 0 && rawStart < Double(Int64.max)
                ? Int64(rawStart)  // trap-safe: guarded finite and below Int64.max
                : 0
        let rawDuration = json.double("durationMs", default: 0)
        let fixedDuration =
            rawDuration.isFinite && rawDuration > 0 && rawDuration < Double(Int64.max)
                ? Int64(rawDuration)  // trap-safe: guarded finite and below Int64.max
                : nil
        let mode: StoryThumbnailDurationMode =
            json.string("durationMode", default: "full") == "fixed" && fixedDuration != nil
                ? .fixed
                : .full
        return StoryThumbnailPlaybackConfig(
            startTimeMs: start,
            durationMode: mode,
            durationMs: mode == .fixed ? fixedDuration : nil
        )
    }
}

struct StoryCardConfig: Equatable {
    var height: Int = 220
    var aspectRatio: Double = 0.6
    var borderRadius: Double = 12
    var spacing: Int = 8
    var width: Double { Double(height) * aspectRatio }

    static func fromJson(_ json: [String: Any]?) -> StoryCardConfig {
        guard let json else { return StoryCardConfig() }
        let aspectRatio = json["aspectRatio"] is Bool
            ? 0.6
            : json.double("aspectRatio", default: 0.6)
        return StoryCardConfig(
            height: json.positiveInt("height") ?? 220,
            aspectRatio: aspectRatio.isFinite && aspectRatio > 0 ? aspectRatio : 0.6,
            borderRadius: json.double("borderRadius", default: 12),
            spacing: json.int("spacing", default: 8)
        )
    }
}

/// The campaign-level image that opens the story viewer at its first item.
struct StoryPreviewImageConfig: Equatable {
    let url: String
    var placeholder: ImagePlaceholder? = nil
    var boxFit: StoryMediaFit = .cover
    var aspectRatio: Double = 0
    var height: Double = 200
    var cornerRadius: Double = 0
    var padding: UIEdgeInsets = .zero

    static func fromJson(_ json: [String: Any]?) -> StoryPreviewImageConfig? {
        guard let json,
              let url = json["url"] as? String,
              !url.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        func positive(_ key: String, _ fallback: Double, in map: [String: Any] = json) -> Double {
            let value = map.double(key, default: fallback)
            return value.isFinite && value > 0 ? value : fallback
        }
        let edges = json.object("padding") ?? [:]
        return StoryPreviewImageConfig(
            url: url,
            placeholder: ImagePlaceholder.from(json.object("placeholder")),
            boxFit: StoryMediaFit.fromWireValue(json.string("boxFit", default: "cover"), mediaType: .image),
            aspectRatio: positive("aspectRatio", 0),
            height: positive("height", 200),
            cornerRadius: positive("cornerRadius", 0),
            padding: UIEdgeInsets(
                top: positive("top", 0, in: edges),
                left: positive("left", 0, in: edges),
                bottom: positive("bottom", 0, in: edges),
                right: positive("right", 0, in: edges)
            )
        )
    }
}

struct StoryIndicatorDisplayConfig: Equatable {
    var activeColor: String = "#FFFFFF"
    var disabledColor: String = "#555555"
    var height: Double = 3.5
    var borderRadius: Double = 4
    var horizontalGap: Double = 4
    var topPadding: Double = 14
    var horizontalPadding: Double = 10

    static func fromJson(_ json: [String: Any]?) -> StoryIndicatorDisplayConfig {
        guard let json else { return StoryIndicatorDisplayConfig() }
        return StoryIndicatorDisplayConfig(
            activeColor: json.nonBlankString("activeColor") ?? "#FFFFFF",
            disabledColor: json.nonBlankString("disabledColor") ?? "#555555",
            height: json.double("height", default: 3.5),
            borderRadius: json.double("borderRadius", default: 4),
            horizontalGap: json.double("horizontalGap", default: 4),
            topPadding: json.double("topPadding", default: 14),
            horizontalPadding: json.double("horizontalPadding", default: 10)
        )
    }
}

struct StoryOverlayButtonConfig: Equatable {
    var visible: Bool = false
    var iconColor: String = "#FFFFFF"
    var backgroundColor: String = "#000000"
    var size: Double = 36

    static func fromJson(_ json: [String: Any]?) -> StoryOverlayButtonConfig {
        guard let json else { return StoryOverlayButtonConfig() }
        let size = json.double("size", default: 36)
        return StoryOverlayButtonConfig(
            visible: json.bool("visible", default: false),
            iconColor: json.nonBlankString("iconColor") ?? "#FFFFFF",
            backgroundColor: json.nonBlankString("backgroundColor") ?? "#000000",
            size: size.isFinite && size > 0 ? size : 36
        )
    }
}

struct InlineStoryConfig: Equatable {
    let slotKey: String
    var defaultDuration: Int = 5000
    var restartOnCompleted: Bool = false
    var startMuted: Bool = false
    /// D31 `playVideoCards`: false keeps the strip's video cards on their stills.
    var playVideoCards: Bool = true
    var card: StoryCardConfig = StoryCardConfig()
    /// Set only for `previewMode: "singleImage"` with a usable `previewImage`; otherwise the strip.
    var previewImage: StoryPreviewImageConfig?
    var indicator: StoryIndicatorDisplayConfig = StoryIndicatorDisplayConfig()
    var closeButton: StoryOverlayButtonConfig = StoryOverlayButtonConfig()
    var muteButton: StoryOverlayButtonConfig = StoryOverlayButtonConfig()
    let items: [StoryItemConfig]
    var variableSchemas: [VariableSchema] = []
    /// The posters the backend generated for this campaign's videos (`videoPosters`), set by
    /// `CampaignModel.fromJson`; a video with no image of the creator's own shows its entry.
    var videoPosters: VideoPosters = .empty

    static func fromJson(_ json: [String: Any]) -> InlineStoryConfig? {
        guard let slotKey = json.nonBlankString("slotKey") else { return nil }
        let items = json.objectArray("items").compactMap { StoryItemConfig.fromJson($0) }
        if items.isEmpty { return nil }
        return InlineStoryConfig(
            slotKey: slotKey,
            defaultDuration: json.positiveInt("defaultDuration") ?? 5000,
            restartOnCompleted: json.bool("restartOnCompleted", default: false),
            startMuted: json.bool("startMuted", default: false),
            playVideoCards: railPlaysVideoCards(json["playVideoCards"]),
            card: StoryCardConfig.fromJson(json.object("card")),
            previewImage: json.string("previewMode", default: "") == "singleImage"
                ? StoryPreviewImageConfig.fromJson(json.object("previewImage"))
                : nil,
            indicator: StoryIndicatorDisplayConfig.fromJson(json.object("indicator")),
            closeButton: StoryOverlayButtonConfig.fromJson(json.object("closeButton")),
            muteButton: StoryOverlayButtonConfig.fromJson(json.object("muteButton")),
            items: items,
            variableSchemas: NudgeConfig.parseVariableSchemas(json)
        )
    }
}
