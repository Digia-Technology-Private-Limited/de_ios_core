import Foundation

// Ported from Android `InlineCarouselConfig.kt`.

enum CarouselItemFit: String, Equatable {
    case cover
    case contain
    case fill

    static func fromJson(_ value: String) -> CarouselItemFit {
        CarouselItemFit(rawValue: value.lowercased()) ?? .cover
    }
}

struct CarouselItem: Equatable {
    let imageUrl: String
    let deepLink: String?
    let fit: CarouselItemFit
    /// Loading placeholder shown while `imageUrl` loads; `nil` when none.
    let placeholder: ImagePlaceholder?
    let actions: [EngageAction]
}

struct CarouselIndicatorConfig: Equatable {
    var showIndicator: Bool = true
    var dotHeight: Double = 8
    var dotWidth: Double = 8
    var spacing: Double = 12
    var dotColor: String = "#CBD5E1"
    var activeDotColor: String = "#4945FF"
    var indicatorEffectType: String = "slide"
}

struct InlineCarouselConfig: Equatable {
    let slotKey: String
    let items: [CarouselItem]
    var height: Int = 180
    var aspectRatio: Double = 0
    var autoPlay: Bool = true
    var autoPlayInterval: Int64 = 3000
    var animationDuration: Int = 700
    var infiniteScroll: Bool = true
    var viewportFraction: Double = 0.88
    var itemSpacing: Double = 12
    var cornerRadius: Double = 12
    var indicator: CarouselIndicatorConfig = CarouselIndicatorConfig()
    /// Dashboard-declared variable schemas (name, type, fallback). Combined with
    /// the CEP trigger's runtime variables at render time via `buildVariableContext()`
    /// to interpolate `{{ }}` placeholders in image URLs / deep links — same as nudge & guide.
    var variableSchemas: [VariableSchema] = []

    static func fromJson(_ json: [String: Any]) -> InlineCarouselConfig? {
        guard let slotKey = json.nonBlankString("slotKey") else { return nil }

        let items: [CarouselItem] = json.objectArray("items").compactMap { itemJson in
            guard let imageUrl = itemJson.nonBlankString("imageUrl") else { return nil }
            let deepLink = itemJson.nonBlankString("deepLink")
            let actions = itemJson.object("onClick").map { EngageActionParser().parse($0) }
                ?? deepLink.map { [.openDeeplink($0)] } ?? []
            return CarouselItem(
                imageUrl: imageUrl,
                deepLink: deepLink,
                fit: CarouselItemFit.fromJson(itemJson.string("fit", default: "cover")),
                placeholder: ImagePlaceholder.from(itemJson.object("placeholder")),
                actions: actions
            )
        }
        if items.isEmpty { return nil }

        let indicator: CarouselIndicatorConfig
        if let indicatorJson = json.object("indicator") {
            indicator = CarouselIndicatorConfig(
                showIndicator: indicatorJson.bool("showIndicator", default: true),
                dotHeight: indicatorJson.double("dotHeight", default: 8),
                dotWidth: indicatorJson.double("dotWidth", default: 8),
                spacing: indicatorJson.double("spacing", default: 12),
                dotColor: indicatorJson.string("dotColor", default: "#CBD5E1"),
                activeDotColor: indicatorJson.string("activeDotColor", default: "#4945FF"),
                indicatorEffectType: indicatorJson.string("indicatorEffectType", default: "slide")
            )
        } else {
            indicator = CarouselIndicatorConfig()
        }

        let rawHeight = json.int("height", default: 180)
        let rawAspectRatio = json.double("aspectRatio", default: 0)

        // Audit C-4/H-02: clamp at parse. long() saturates huge JSON to
        // Int64.max; a zero/tiny interval becomes a ~10 kHz timer storm.
        // double() is finite-only since C-1; the fraction range is enforced
        // again at the loopClones sink (audit P0-13).
        let autoPlayIntervalMs = min(
            max(json.long("autoPlayInterval", default: 3000), ClientLimits.minAutoPlayIntervalMs),
            ClientLimits.maxAutoPlayIntervalMs)
        let animationDurationMs = min(max(json.int("animationDuration", default: 700), 0), ClientLimits.animationDurationMs)
        let viewportFraction = min(max(json.double("viewportFraction", default: 0.88), 0.1), 1)

        return InlineCarouselConfig(
            slotKey: slotKey,
            items: items,
            height: rawHeight > 0 ? rawHeight : 180,
            aspectRatio: rawAspectRatio.isFinite && rawAspectRatio > 0 ? rawAspectRatio : 0,
            autoPlay: json.bool("autoPlay", default: true),
            autoPlayInterval: autoPlayIntervalMs,
            animationDuration: animationDurationMs,
            infiniteScroll: json.bool("infiniteScroll", default: true),
            viewportFraction: viewportFraction,
            itemSpacing: json.double("itemSpacing", default: 12),
            cornerRadius: json.double("cornerRadius", default: 12),
            indicator: indicator,
            variableSchemas: NudgeConfig.parseVariableSchemas(json)
        )
    }
}
