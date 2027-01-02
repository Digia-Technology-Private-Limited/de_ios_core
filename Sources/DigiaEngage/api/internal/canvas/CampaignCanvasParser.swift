import Foundation

private let log = DigiaLogger()

private extension CampaignTimerUnit {
    var defaultLabel: String {
        switch self {
        case .days: "Days"
        case .hours: "Hrs"
        case .minutes: "Min"
        case .seconds: "Sec"
        }
    }
}

struct CampaignCanvasParser {
    let designTokens: DesignTokenCatalog
    /// True for a canvas drawn over a reel: it may not open another entry point, so `Action.showStory`,
    /// `Action.openGame` and `Action.openReels` are left out and logged (reels plan §2.2, PRD §5), and
    /// the `digia/canvasStory` widget is skipped as an unsupported one.
    let ignoreEntryActions: Bool
    /// True only for the inline canvas card of a reels campaign: the one place `digia/reelsRail`
    /// means something. Everywhere else it stays an unsupported widget (skipped and reported).
    let allowReelsRail: Bool
    init(
        designTokens: DesignTokenCatalog = .empty,
        ignoreEntryActions: Bool = false,
        allowReelsRail: Bool = false
    ) {
        self.designTokens = designTokens
        self.ignoreEntryActions = ignoreEntryActions
        self.allowReelsRail = allowReelsRail
    }

    /// The actions of one `onClick`, without the entry actions when this canvas may not open an entry point.
    private func parseActions(_ onClick: [String: Any]?) -> [EngageAction] {
        let actions = EngageActionParser().parse(onClick)
        guard ignoreEntryActions else { return actions }
        return actions.filter { action in
            let wireType: String
            switch action {
            case .showStory: wireType = "Action.showStory"
            case .openGame: wireType = "Action.openGame"
            case .openReels: wireType = "Action.openReels"
            default: return true
            }
            log.w(
                "Action ignored in the reels player (type=\(wireType))",
                campaign: CampaignParseScope.current?.campaignKey,
                stage: .parse,
                reason: TimelineReason.unsupportedActionType,
                extras: ["action_type": wireType]
            )
            return false
        }
    }

    /// Optional: a carousel with no readable slides, or a story with no readable
    /// pages or chrome, has nothing to draw. Dropping the widget is the right
    /// failure — the campaign renders without it rather than as a broken strip.
    ///
    /// Depth-aware (audit H-05/N-03): carousel/story/timer recurse, so the
    /// nesting level threads through to `parse`, which degrades past
    /// `ClientLimits.maxCanvasDepth` instead of overflowing the stack.
    private func widgetParsers(depth: Int)
        -> [String: (CampaignCanvasBox, [String: Any]) throws -> CampaignCanvasWidget?]
    {
        var parsers = baseWidgetParsers(depth: depth)
        // A canvas drawn over a reel may not open another entry point: its story rail is skipped
        // (as an unsupported widget) like its entry actions.
        if ignoreEntryActions { parsers["digia/canvasStory"] = nil }
        if allowReelsRail && !ignoreEntryActions { parsers["digia/reelsRail"] = parseReelsRail }
        return parsers
    }

    private func baseWidgetParsers(depth: Int)
        -> [String: (CampaignCanvasBox, [String: Any]) throws -> CampaignCanvasWidget?]
    {
        [
            "digia/text": parseText,
            "digia/image": parseImage,
            "digia/button": parseButton,
            "digia/linearProgressBar": parseProgress,
            "digia/lottie": parseLottie,
            "digia/videoPlayer": parseVideo,
            "digia/canvasContainer": parseContainer,
            "digia/styledHorizontalDivider": parseDivider,
            "digia/canvasCarousel": { try self.parseCarousel($0, $1, depth: depth) },
            "digia/canvasStory": { try self.parseStory($0, $1, depth: depth) },
            "digia/storyProgress": parseStoryProgress,
            "digia/storyClose": parseStoryClose,
            "digia/storyMute": parseStoryMute,
            "digia/timer": { try self.parseTimer($0, $1, depth: depth) },
            // Reels chrome elements (D21): read by the reels config, drawn by the page; on a canvas stage they draw nothing,
            // and they are known, so they raise no `unsupported_widget_type` signal.
            "digia/playButton": { _, _ in nil },
            "digia/seekBar": { _, _ in nil },
        ]
    }

    /// Parses a carousel and its nested slides.
    ///
    /// All-or-nothing: rendering the slides that happened to parse would give the
    /// marketer a carousel quietly missing one, with no signal that anything went
    /// wrong. Slides recurse through `parse`, so a nested carousel is possible in
    /// principle and simply never authored.
    private func parseCarousel(_ box: CampaignCanvasBox, _ props: [String: Any], depth: Int) throws
        -> CampaignCanvasWidget?
    {
        guard depth < ClientLimits.maxCanvasDepth else { return nil }
        guard let raw = props["slides"] as? [[String: Any]], !raw.isEmpty else { return nil }
        var slides: [CampaignCanvas] = []
        // Audit H-01: cap slides — unbounded slides hang the renderer.
        for slide in raw.prefix(ClientLimits.maxCarouselSlides) {
            guard let parsed = try? parse(slide, depth: depth + 1) else { return nil }
            slides.append(parsed)
        }
        let fraction = CGFloat(propertyNumber(props["viewportFraction"]) ?? 0.88)
        let itemSpacing = CGFloat(propertyNumber(props["itemSpacing"]) ?? 12)
        // Audit C-4/H-02: clamp at parse — propertyNumber is finite-only, but a
        // zero/tiny interval becomes a ~10 kHz main-thread timer storm.
        let autoPlayIntervalMs = min(
            max(propertyNumber(props["autoPlayInterval"]) ?? 3000,
                Double(ClientLimits.minAutoPlayIntervalMs)),
            Double(ClientLimits.maxAutoPlayIntervalMs))
        let animationDurationMs = min(
            max(propertyNumber(props["animationDuration"]) ?? 700, 0),
            Double(ClientLimits.animationDurationMs))
        let cornerRadius = CGFloat(propertyNumber(props["cornerRadius"]) ?? 12)
        let dotWidth = CGFloat(propertyNumber(props["dotWidth"]) ?? 8)
        let dotHeight = CGFloat(propertyNumber(props["dotHeight"]) ?? 8)
        let dotSpacing = CGFloat(propertyNumber(props["dotSpacing"]) ?? 12)
        return .carousel(
            box: box,
            slides: slides,
            // A non-positive or over-unity fraction would make every slide vanish
            // or overflow the viewport; fall back rather than trust the payload.
            viewportFraction: fraction >= 0.1 && fraction <= 1 ? fraction : 0.88,
            itemSpacing: itemSpacing >= 0 ? itemSpacing : 12,
            autoPlay: props["autoPlay"] as? Bool ?? true,
            // Clamped above: always in 500…600_000 ms, so always positive.
            autoPlayInterval: autoPlayIntervalMs / 1000,
            animationDuration: animationDurationMs / 1000,
            infiniteScroll: props["infiniteScroll"] as? Bool ?? true,
            cornerRadius: cornerRadius >= 0 ? cornerRadius : 12,
            showIndicator: props["showIndicator"] as? Bool ?? true,
            dotWidth: dotWidth > 0 ? dotWidth : 8,
            dotHeight: dotHeight > 0 ? dotHeight : 8,
            dotSpacing: dotSpacing >= 0 ? dotSpacing : 12,
            dotColor: try designTokens.resolveColor(props["dotColor"]),
            activeDotColor: try designTokens.resolveColor(props["activeDotColor"]),
            indicatorEffect: props["indicatorEffect"] as? String ?? "slide",
            slideAlignment: slideAlignment(props["slideAlignment"])
        )
    }

    /// Absent reads as `center`, the carousel every older campaign was authored for. An unknown
    /// value (`end` is reserved for later) also falls back to `center`, logged rather than dropped.
    private func slideAlignment(_ raw: Any?) -> CampaignCanvasSlideAlignment {
        guard let raw else { return .center }
        if let value = raw as? String, let alignment = CampaignCanvasSlideAlignment(rawValue: value) {
            return alignment
        }
        log.w(
            "Canvas carousel slideAlignment unknown, using center (slideAlignment=\(raw))",
            campaign: CampaignParseScope.current?.campaignKey,
            stage: .parse
        )
        return .center
    }

    /// Parses a standalone story block — pages and chrome, with no rail.
    ///
    /// The story-floater template carries its story beside the window canvas rather
    /// than inside it (`FloaterStoryConfig`), but the block itself is the
    /// `digia/canvasStory` widget's props minus the rail fields. Reading it through
    /// the same parser keeps one definition of "a story" in the SDK: the rail-only
    /// values fall back to their defaults and are never read, because nothing draws
    /// a rail from this.
    ///
    /// Returns `nil` on the same terms `parseStory` does — no readable page, or no
    /// chrome to close the viewer with.
    func parseStandaloneStory(_ props: [String: Any]?) -> CampaignCanvasWidget? {
        guard let props, let widget = try? parseStory(.none, props, depth: 0), case .story = widget else {
            return nil
        }
        return widget
    }

    /// Parses a story rail, its nested pages and the chrome layer over them.
    ///
    /// A story with no readable chrome would open with no way out, so it is
    /// rejected the way an unreadable page is.
    private func parseStory(_ box: CampaignCanvasBox, _ props: [String: Any], depth: Int) throws
        -> CampaignCanvasWidget?
    {
        guard depth < ClientLimits.maxCanvasDepth else { return nil }
        guard let rawPages = props["pages"] as? [[String: Any]], !rawPages.isEmpty else { return nil }
        // Resolved once: a page that sets no duration of its own inherits this,
        // exactly as a media story item does. Clamped (audit P0-07/C-4):
        // Int(seconds * 1000) traps past ~2^63 ms.
        let fallbackSeconds = min(max(propertyNumber(props["defaultDurationSeconds"]) ?? 5, 0.1),
                                  ClientLimits.storyDurationSeconds)

        let playVideoCards = railPlaysVideoCards(props["playVideoCards"])
        var pages: [CampaignCanvasStoryPage] = []
        // Audit H-01: cap pages.
        for page in rawPages.prefix(ClientLimits.maxStoryPages) {
            guard let canvasJSON = propertyObject(page["canvas"]),
                  let canvas = try? parse(canvasJSON, depth: depth + 1) else { return nil }
            let playback = propertyObject(page["thumbnailPlayback"]) ?? [:]
            let seconds = min(max(propertyNumber(page["durationSeconds"]) ?? 0, 0),
                              ClientLimits.storyDurationSeconds)
            pages.append(
                CampaignCanvasStoryPage(
                    thumbnailIsVideo: page["thumbnailType"] as? String == "video",
                    thumbnailUrl: page["thumbnailUrl"] as? String ?? "",
                    thumbnailFit: page["thumbnailFit"] as? String ?? "cover",
                    pageFit: page["pageFit"] as? String ?? "cover",
                    thumbnailPlayback: CampaignCanvasStoryThumbnailPlayback(
                        // Wire is milliseconds; clamp before the /1000 and the
                        // Int64(seconds * 1000) sink conversion (audit P0-07).
                        startTime: min(max(propertyNumber(playback["startTimeMs"]) ?? 0, 0),
                                       ClientLimits.storyStartTimeMs) / 1000,
                        fixedDuration: playback["durationMode"] as? String == "fixed",
                        duration: max(0.001, min(max(propertyNumber(playback["durationMs"]) ?? 5000, 0),
                                                 ClientLimits.storyDurationMs) / 1000)
                    ),
                    duration: seconds > 0 ? seconds : fallbackSeconds,
                    canvas: canvas,
                    thumbnailPoster: VideoPoster.from(propertyObject(page["thumbnailPoster"])),
                    railPosterUrl: page["thumbnailType"] as? String == "video" ? railPosterUrlOf(page["railPosterUrl"]) : nil,
                    playVideoCards: playVideoCards
                )
            )
        }

        guard let chromeJSON = propertyObject(props["chromeCanvas"]),
              let chrome = try? parse(chromeJSON) else { return nil }
        let cardRatio = CGFloat(propertyNumber(props["cardAspectRatio"]) ?? 0.72)
        return .story(
            box: box,
            pages: pages,
            cardAspectRatio: cardRatio > 0 ? cardRatio : 0.72,
            cardCornerRadius: CGFloat(propertyNumber(props["cardCornerRadius"]) ?? 12),
            cardSpacing: CGFloat(propertyNumber(props["cardSpacing"]) ?? 12),
            showRail: props["showRail"] as? Bool ?? true,
            restartOnCompleted: props["restartOnCompleted"] as? Bool ?? false,
            startMuted: props["startMuted"] as? Bool ?? true,
            chrome: chrome
        )
    }

    // The story rail's defaults, with a 9:16 card (reels plan §2.1).
    static let reelsRailAspectRatio = 0.5625
    static let reelsRailSpacing = 12.0
    static let reelsRailCornerRadius = 12.0

    /// The reels rail on an inline `canvas` card. It carries no reel list: the host hands the
    /// campaign's reels to its renderer. Always readable, so a card never drops over it; each prop
    /// falls back to its default.
    private func parseReelsRail(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget? {
        let ratio = propertyNumber(props["cardAspectRatio"]) ?? Self.reelsRailAspectRatio
        let spacing = propertyNumber(props["cardSpacing"]) ?? Self.reelsRailSpacing
        let radius = propertyNumber(props["cardCornerRadius"]) ?? Self.reelsRailCornerRadius
        return .reelsRail(
            box: box,
            showRail: isJSONBool(props["showRail"]) ? isJSONTrue(props["showRail"]) : true,
            cardAspectRatio: CGFloat(ratio > 0 ? ratio : Self.reelsRailAspectRatio),
            cardSpacing: CGFloat(spacing >= 0 ? spacing : Self.reelsRailSpacing),
            cardCornerRadius: CGFloat(radius >= 0 ? radius : Self.reelsRailCornerRadius),
            playVideoCards: railPlaysVideoCards(props["playVideoCards"])
        )
    }

    private func parseStoryProgress(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget? {
        .storyProgress(
            box: box,
            activeColor: try designTokens.resolveColor(props["activeColor"]),
            trackColor: try designTokens.resolveColor(props["trackColor"]),
            barHeight: CGFloat(propertyNumber(props["barHeight"]) ?? 3),
            cornerRadius: CGFloat(propertyNumber(props["cornerRadius"]) ?? 2),
            gap: CGFloat(propertyNumber(props["gap"]) ?? 4)
        )
    }

    private func parseStoryClose(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget? {
        .storyClose(
            box: box,
            visible: props["visible"] as? Bool ?? true,
            iconColor: try designTokens.resolveColor(props["iconColor"]),
            backgroundColor: try designTokens.resolveColor(props["backgroundColor"])
        )
    }

    private func parseStoryMute(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget? {
        .storyMute(
            box: box,
            visible: props["visible"] as? Bool ?? true,
            iconColor: try designTokens.resolveColor(props["iconColor"]),
            backgroundColor: try designTokens.resolveColor(props["backgroundColor"])
        )
    }

    func parse(_ json: [String: Any], depth: Int = 0) throws -> CampaignCanvas {
        // Audit H-05/N-03: in-process dictionaries bypass JSONSerialization's own
        // depth cap; degrade past the limit instead of overflowing the stack.
        guard depth <= ClientLimits.maxCanvasDepth else {
            throw DesignTokenError.invalid("Canvas nesting too deep")
        }
        let version = json.isAbsent("version") ? 2 : (json["version"] as? NSNumber)?.intValue ?? -1
        guard try CampaignParseScope.acceptsVersion(version, supported: 2) else {
            throw DesignTokenError.invalid("Unsupported canvas version \(version)")
        }
        let width = positive(propertyNumber(json["canvasWidth"]) ?? 360, fallback: 360)
        let height = positive(propertyNumber(json["canvasHeight"]) ?? 420, fallback: 420)
        var children: [CampaignCanvasChild] = []
        // Each child is skipped on its own: a non-object entry must not drop its valid siblings.
        // Audit H-01: cap children — 20k children renders ≥ 150 s at 3.3 GB (N-04).
        let rawChildren = (json["children"] as? [Any] ?? []).prefix(ClientLimits.maxCanvasChildren)
        for case let child as [String: Any] in rawChildren {
            guard let rectJSON = propertyObject(child["rect"]) else { continue }
            let rect = CampaignCanvasRect(
                x: CGFloat(propertyNumber(rectJSON["x"]) ?? 0) * width,
                y: CGFloat(propertyNumber(rectJSON["y"]) ?? 0) * height,
                width: max(0, CGFloat(propertyNumber(rectJSON["width"]) ?? 0) * width),
                height: max(0, CGFloat(propertyNumber(rectJSON["height"]) ?? 0) * height)
            )
            let id = child["id"] as? String ?? ""
            switch child["kind"] as? String {
            case "tapRegion":
                let actions = parseActions(child["onClick"] as? [String: Any])
                let isPrimary = child["isPrimary"] as? Bool ?? false
                if isPrimary || !actions.isEmpty { children.append(.tapRegion(id: id, rect: rect, actions: actions, isPrimary: isPrimary)) }
            case "widget":
                if let widget = try parseWidget(child["widget"] as? [String: Any], depth: depth) {
                    children.append(.widget(id: id, rect: rect, widget: widget))
                }
            default: continue
            }
        }
        return CampaignCanvas(
            version: version, width: width, height: height,
            background: try parseBackground(json["background"] as? [String: Any]),
            children: children
        )
    }

    private func parseWidget(_ json: [String: Any]?, depth: Int = 0) throws -> CampaignCanvasWidget? {
        guard let json, let type = json["type"] as? String else { return nil }
        guard let parser = widgetParsers(depth: depth)[type] else {
            // The campaign still shows without this widget, so the scope stays unreported.
            if !type.isEmpty { log.w(
                "Canvas widget skipped — unsupported type (type=\(type))",
                campaign: CampaignParseScope.current?.campaignKey,
                stage: .parse,
                reason: TimelineReason.unsupportedWidgetType,
                extras: ["widget_type": type]
            ) }
            return nil
        }
        let props = propertyObject(json["props"]) ?? [:]
        var box = type == "digia/canvasContainer" ? .none : try parseBox(propertyObject(json["containerProps"]))
        if type == "digia/button" { box.shadow = nil }
        return try parser(box, props)
    }

    private func parseTimer(
        _ box: CampaignCanvasBox,
        _ props: [String: Any],
        depth: Int = 0
    ) throws -> CampaignCanvasWidget? {
        let preset = props["preset"] as? String ?? "unitBoxes"
        guard preset == "text" || preset == "unitBoxes" else {
            // Bad input, not absent input: the timer is unreadable, so the
            // campaign is dropped whole at parse time (malformed_campaign_skipped),
            // like Flutter does — a card with a broken timer is worse than no card.
            throw CampaignParseScope.report(
                "Canvas timer skipped — unknown preset (preset=\(preset))",
                reason: TimelineReason.malformedCampaignSkipped,
                extras: ["preset": preset]
            )
        }
        let unitJSON = propertyObject(props["units"]) ?? [:]
        let labelJSON = propertyObject(props["labels"]) ?? [:]
        var units: [CampaignTimerUnit: CampaignTimerUnitVisibility] = [:]
        var labels: [CampaignTimerUnit: String] = [:]
        for unit in CampaignTimerUnit.allCases {
            let raw = unitJSON[unit.rawValue] ?? (unit == .days ? "autoHide" : true)
            switch raw {
            case let value as String where value == "autoHide": units[unit] = .autoHide
            case let value as Bool: units[unit] = value ? .show : .hide
            default:
                // Bad input, not absent input: drop the whole campaign
                // (malformed_campaign_skipped), like an unknown preset does.
                throw CampaignParseScope.report(
                    "Canvas timer skipped — unknown visibility for unit \(unit.rawValue)",
                    reason: TimelineReason.malformedCampaignSkipped,
                    extras: ["unit": unit.rawValue, "value": String(describing: raw)]
                )
            }
            labels[unit] = labelJSON[unit.rawValue] as? String ?? unit.defaultLabel
        }
        guard units.values.contains(where: { $0 != .hide }) else { return nil }
        let shared = try parseTimerStyle(props, fallback: nil)
        let rawOverrides = propertyObject(props["unitOverrides"]) ?? [:]
        var overrides: [CampaignTimerUnit: CampaignCanvasTimerUnitStyle] = [:]
        for (key, raw) in rawOverrides {
            guard let unit = CampaignTimerUnit(rawValue: key) else { continue }
            guard let value = propertyObject(raw) else { return nil }
            overrides[unit] = try parseTimerStyle(value, fallback: shared)
        }
        var labelSpans: [CampaignTimerUnit: [CampaignCanvasTextSpan]] = [:]
        let rawSpans = propertyObject(props["labelSpans"]) ?? [:]
        for unit in CampaignTimerUnit.allCases {
            if let spans = (rawSpans[unit.rawValue] as? [Any])?.compactMap({ $0 as? [String: Any] }) {
                labelSpans[unit] = try parseSpans(spans)
            }
        }
        var textWidgets: [CampaignTimerUnit: [String: CampaignCanvasWidget]] = [:]
        let rawNodes = propertyObject(props["textWidgets"]) ?? [:]
        for unit in CampaignTimerUnit.allCases {
            guard let parts = propertyObject(rawNodes[unit.rawValue]) else { continue }
            for part in ["digits", "label"] {
                guard var node = propertyObject(parts[part]), node["type"] as? String == "digia/text" else { continue }
                var textProps = propertyObject(node["props"]) ?? [:]
                if let spans = (textProps["spans"] as? [Any])?.compactMap({ $0 as? [String: Any] }) {
                    textProps["spans"] = spans.map { span in
                        var value = span
                        value.removeValue(forKey: "onClick")
                        return value
                    }
                }
                node["props"] = textProps
                if let text = try? parseWidget(node, depth: depth) { textWidgets[unit, default: [:]][part] = text }
            }
        }
        return .timer(
            box: box,
            preset: preset,
            separator: props["separator"] as? String ?? ":",
            units: units,
            labels: labels,
            labelSpans: labelSpans,
            textWidgets: textWidgets,
            style: shared,
            unitOverrides: overrides,
            layout: try parseTimerLayout(props, depth: depth)
        )
    }

    private func parseTimerLayout(_ props: [String: Any], depth: Int = 0) throws -> CampaignCanvasTimerLayout {
        var layout = CampaignCanvasTimerLayout()
        func horizontal(_ raw: Any?) -> CampaignCanvasHorizontalAlign {
            switch raw as? String { case "left": .left; case "right": .right; default: .center }
        }
        for unit in CampaignTimerUnit.allCases {
            if let node = propertyObject(propertyObject(props["unitContainers"])?[unit.rawValue]),
               node["type"] as? String == "digia/canvasContainer",
               let container = try? parseWidget(node, depth: depth) {
                layout.containers[unit] = container
                layout.padding[unit] = try parseBox(propertyObject(node["containerProps"])).padding
            }
            let size = propertyObject(propertyObject(props["unitSizes"])?[unit.rawValue])
            if let width = propertyNumber(size?["width"]), let height = propertyNumber(size?["height"]),
               width.isFinite, height.isFinite, width > 0, height > 0 {
                layout.sizes[unit] = CGSize(width: min(width, 10000), height: min(height, 10000))
            }
            if let alignment = propertyObject(propertyObject(props["unitContentAlignment"])?[unit.rawValue]) {
                layout.contentAlignment[unit] = CampaignCanvasTimerContentAlignment(
                    horizontal: horizontal(alignment["horizontal"]),
                    vertical: { switch alignment["vertical"] as? String { case "top": .top; case "bottom": .bottom; default: .center } }()
                )
            }
            if let gap = propertyNumber(propertyObject(props["unitGaps"])?[unit.rawValue]), gap.isFinite, gap >= 0 {
                layout.gaps[unit] = CGFloat(min(gap, 10000))
            }
        }
        layout.alignment = horizontal(props["alignment"])
        layout.separatorEnabled = props["separatorEnabled"] as? Bool
        layout.separatorColor = try designTokens.resolveColor(props["separatorColor"])
        return layout
    }

    private func parseTimerStyle(
        _ json: [String: Any],
        fallback: CampaignCanvasTimerUnitStyle?
    ) throws -> CampaignCanvasTimerUnitStyle {
        let digitTypography = fallback?.digitTypography ?? CampaignTypography(
            fontFamily: nil, fontSize: 20, fontWeight: 700, lineHeight: nil, letterSpacing: nil
        )
        let labelTypography = fallback?.labelTypography ?? CampaignTypography(
            fontFamily: nil, fontSize: 10, fontWeight: 400, lineHeight: nil, letterSpacing: nil
        )
        return CampaignCanvasTimerUnitStyle(
            digitTextStyle: try propertyObject(json["digitTextStyle"]).map { try parseSpan($0, text: "") }
                ?? fallback?.digitTextStyle,
            digitTypography: parseTimerTypography(json["digitTypography"], fallback: digitTypography),
            digitColor: try designTokens.resolveColor(json["digitColor"]) ?? fallback?.digitColor ?? .literal("#FFFFFFFF"),
            labelTypography: parseTimerTypography(json["labelTypography"], fallback: labelTypography),
            labelColor: try designTokens.resolveColor(json["labelColor"]) ?? fallback?.labelColor ?? .literal("#FFB9C6DA"),
            boxFill: json["boxFill"] != nil
                ? try parsePaint(propertyObject(json["boxFill"]), allowImage: false)
                : fallback?.boxFill ?? .none,
            cornerRadius: json["cornerRadius"] != nil
                ? parseCornerRadius(json["cornerRadius"], fallback: 6)
                : fallback?.cornerRadius ?? parseCornerRadius(nil, fallback: 6)
        )
    }

    private func parseTimerTypography(_ raw: Any?, fallback: CampaignTypography) -> CampaignTypography {
        var typography = (try? designTokens.resolveTypography(raw)) ?? fallback
        if let size = typography.fontSize, !size.isFinite || size <= 0 {
            typography.fontSize = fallback.fontSize
        }
        if let height = typography.lineHeight, !height.isFinite || height <= 0 {
            typography.lineHeight = fallback.lineHeight
        }
        if let spacing = typography.letterSpacing, !spacing.isFinite {
            typography.letterSpacing = fallback.letterSpacing
        }
        return typography
    }

    private func parseBackground(_ json: [String: Any]?) throws -> CampaignCanvasPaint {
        let paint = try parsePaint(json, allowImage: true, imageScaleLimit: 10)
        return paint == .none ? .solid(.literal("#FFFFFFFF")) : paint
    }

    private func parseText(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget {
        .text(
            box: box,
            block: try parseTextBlock(props, buttonDefaults: false),
            shadow: try parseShadow(propertyObject(props["shadow"]))
        )
    }

    private func parseTextBlock(_ json: [String: Any], buttonDefaults: Bool) throws -> CampaignCanvasTextBlock {
        let defaultHorizontal = buttonDefaults ? "center" : "left"
        let horizontal = horizontalAlign(json["horizontalAlign"] as? String ?? defaultHorizontal)
        return CampaignCanvasTextBlock(
            horizontalAlign: horizontal,
            textAlign: horizontalAlign(json["textAlign"] as? String ?? (json["horizontalAlign"] as? String ?? defaultHorizontal)),
            verticalAlign: verticalAlign(json["verticalAlign"] as? String ?? (buttonDefaults ? "center" : "top")),
            // Audit H-02/N-01 class: NSNumber.intValue saturates past 2^63;
            // clamp so a huge maxLines cannot blow up layout.
            maxLines: min(max((json["maxLines"] as? NSNumber)?.intValue ?? (buttonDefaults ? 1 : 0), 0),
                          ClientLimits.maxLines),
            overflow: json["overflow"] as? String ?? (buttonDefaults ? "ellipsis" : "visible"),
            sizingMode: ["wrap", "hug", "fixed"].contains(json["sizingMode"] as? String ?? "wrap") ? (json["sizingMode"] as? String ?? "wrap") : "wrap",
            spans: try parseSpans((json["spans"] as? [Any])?.compactMap { $0 as? [String: Any] })
        )
    }

    private func parseSpans(_ raw: [[String: Any]]?) throws -> [CampaignCanvasTextSpan] {
        // Audit H-01: cap spans.
        try Array((raw ?? []).prefix(ClientLimits.maxTextSpans)).compactMap { span in
            guard let text = span["text"] as? String, !text.isEmpty else { return nil }
            return try parseSpan(span, text: text)
        }
    }

    private func parseSpan(_ span: [String: Any], text: String) throws -> CampaignCanvasTextSpan {
        let style = propertyObject(span["style"]) ?? [:]
        let composite = try designTokens.resolveTypography(span["typography"])
        let typography = CampaignTypography(
            fontFamily: nonBlankString(firstPresent(span["fontFamily"], style["fontFamily"])) ?? composite?.fontFamily,
            fontSize: propertyNumber(firstPresent(span["fontSize"], style["fontSize"])).map { CGFloat($0) } ?? composite?.fontSize,
            fontWeight: fontWeight(firstPresent(span["fontWeight"], style["fontWeight"])) ?? composite?.fontWeight,
            lineHeight: propertyNumber(firstPresent(span["lineHeight"], style["lineHeight"])).map { CGFloat($0) } ?? composite?.lineHeight,
            letterSpacing: propertyNumber(firstPresent(span["letterSpacing"], style["letterSpacing"])).map { CGFloat($0) } ?? composite?.letterSpacing
        )
        return CampaignCanvasTextSpan(
            text: text,
            typography: typography.isEmpty ? nil : typography,
            color: try designTokens.resolveColor(firstPresent(span["color"], span["textColor"], style["color"], style["textColor"])),
            highlightColor: try designTokens.resolveColor(firstPresent(span["highlightColor"], style["highlightColor"])),
            italic: isJSONTrue(span["italic"]) || ((style["fontStyle"] as? String) == "italic"),
            decoration: {
                switch rawString(firstPresent(style["decoration"], span["decoration"]), fallback: "none") {
                case "underline": .underline
                case "lineThrough", "line-through": .lineThrough
                default: .none
                }
            }(),
            decorationColor: try designTokens.resolveColor(firstPresent(span["decorationColor"], style["decorationColor"])),
            decorationThickness: propertyNumber(firstPresent(span["decorationThickness"], style["decorationThickness"]))
                .map { min(max(CGFloat($0), 1), 8) },
            actions: parseActions(span["onClick"] as? [String: Any]),
            decorationOffset: propertyNumber(span["decorationOffset"]).flatMap { $0.isFinite ? CGFloat(min(16, max(-16, $0))) : nil }
        )
    }

    private func parseImage(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget {
        .image(
            box: box, source: parseMediaSource(props["source"]), fit: parseFit(props["fit"] as? String),
            positionX: clamp(propertyNumber(props["positionX"]) ?? 0.5, 0, 1),
            positionY: clamp(propertyNumber(props["positionY"]) ?? 0.5, 0, 1),
            scale: clamp(propertyNumber(props["scale"]) ?? 1, 0.1, 4),
            tintColor: try designTokens.resolveColor(props["tintColor"])
        )
    }

    private func parseButton(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget {
        var label = try parseTextBlock(propertyObject(props["label"]) ?? [:], buttonDefaults: true)
        if label.spans.isEmpty {
            // An unlabeled button reads "Button", as on Flutter: the fallback
            // is the label's own text (what a click reports in `cta_label`),
            // not a render-time guess.
            label.spans = [CampaignCanvasTextSpan(
                text: "Button",
                typography: CampaignTypography(
                    fontFamily: nil, fontSize: 16, fontWeight: 600, lineHeight: nil, letterSpacing: nil
                ),
                color: nil, highlightColor: nil, italic: false, decoration: .none,
                decorationColor: nil, decorationThickness: nil, actions: []
            )]
        }
        let styleJSON = propertyObject(props["style"]) ?? [:]
        let style: CampaignCanvasButtonStyle
        let outlineJSON = propertyObject(styleJSON["outline"])
        let declaredVariant = rawString(firstPresent(styleJSON["variant"], props["variant"]), fallback: "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch declaredVariant.isEmpty && outlineJSON != nil ? "outline" : declaredVariant {
        case "outline":
            let outlineFill = try parsePaint(propertyObject(styleJSON["fill"]), allowImage: false)
            var missingColor = CampaignColor.literal("#FF4945FF")
            if case .solid(let color) = outlineFill { missingColor = color }
            let outline = try parseBorder(outlineJSON, missingColor: missingColor)
                ?? CampaignCanvasBorder(color: missingColor, width: 1.5)
            style = .outline(
                fill: outlineFill,
                outline: CampaignCanvasBorder(color: outline.color, width: outline.width > 0 ? outline.width : 1.5)
            )
        case "text": style = .text
        default:
            let fillJSON = propertyObject(styleJSON["fill"])
            let paint = try parsePaint(fillJSON, allowImage: false)
            if case .none = paint, fillJSON?["type"] as? String != "none" {
                style = .fill(fill: .solid(.literal("#FF4945FF")))
            } else {
                style = .fill(fill: paint)
            }
        }
        let confirm = propertyObject(props["confirm"]) ?? [:]
        return .button(
            box: box, label: label, cornerRadius: parseCornerRadius(props["cornerRadius"], fallback: 8), style: style,
            shadow: try parseShadow(propertyObject(props["shadow"])),
            isPrimary: props["isPrimary"] as? Bool ?? false,
            isDestructive: props["isDestructive"] as? Bool ?? false,
            applyDestructiveStyling: props["applyDestructiveStyling"] as? Bool ?? true,
            actions: parseActions(props["onClick"] as? [String: Any]),
            confirm: CampaignCanvasConfirmDialog(
                title: confirm.keys.contains("title") ? confirm["title"] as? String : nil,
                message: confirm.keys.contains("message") ? confirm["message"] as? String : nil,
                confirmLabel: confirm["confirmLabel"] as? String ?? "Yes",
                cancelLabel: confirm["cancelLabel"] as? String ?? "Cancel",
                titleFontWeight: DigiaFontWeight.value(confirm["titleFontWeight"], default: 700),
                messageFontWeight: DigiaFontWeight.value(confirm["messageFontWeight"], default: 400),
                buttonFontWeight: DigiaFontWeight.value(confirm["buttonFontWeight"], default: 600)
            )
        )
    }

    private static let progressTrackDefault = CampaignCanvasPaint.solid(.literal("#FFE0E0E0"))
    private static let progressIndicatorDefault = CampaignCanvasPaint.solid(.literal("#FF4945FF"))
    private static let progressCornerRadiusDefault: CGFloat = 4

    private func parseProgress(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget {
        let animation = propertyObject(props["animateOnAppear"]) ?? [:]
        return .progress(
            box: box, valueMode: (props["valueMode"] as? String) == "range" ? .range : .percent,
            percent: rawString(props["percent"], fallback: "0"),
            rangeStart: rawString(props["rangeStart"], fallback: "0"),
            rangeCurrent: rawString(props["rangeCurrent"], fallback: "0"),
            rangeEnd: rawString(props["rangeEnd"], fallback: "100"),
            indicator: parseProgressPaint(props["indicator"], fallback: Self.progressIndicatorDefault),
            track: parseProgressPaint(props["track"], fallback: Self.progressTrackDefault),
            cornerRadius: parseCornerRadius(props["cornerRadius"], fallback: Self.progressCornerRadiusDefault),
            animateOnAppear: CampaignCanvasAppearAnimation(
                enabled: animation["enabled"] as? Bool ?? false,
                durationMs: min(max((animation["durationMs"] as? NSNumber)?.intValue ?? 600, 0), 5000)
            )
        )
    }

    // A malformed colour must degrade to the authored default, not drop the whole campaign.
    private func parseProgressPaint(_ raw: Any?, fallback: CampaignCanvasPaint) -> CampaignCanvasPaint {
        do {
            return try parsePaint(propertyObject(raw), allowImage: false, fallback: fallback)
        } catch {
            log.e("Progress bar paint fallback: \(error)")
            return fallback
        }
    }

    private func parseLottie(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget {
        .lottie(box: box, source: parseMediaSource(props["source"]), autoplay: props["autoplay"] as? Bool ?? true, loop: props["loop"] as? Bool ?? true, fit: parseFit(props["fit"] as? String))
    }

    private func parseVideo(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget {
        .video(box: box, source: parseMediaSource(props["source"]), autoplay: props["autoplay"] as? Bool ?? false, loop: props["loop"] as? Bool ?? false, muted: props["muted"] as? Bool ?? false, showControls: props["showControls"] as? Bool ?? true, fit: (props["fit"] as? String) == "contain" ? "contain" : "cover", poster: VideoPoster.from(propertyObject(props["poster"])))
    }

    private func parseContainer(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget {
        .container(fill: try parsePaint(propertyObject(props["fill"]), allowImage: true), cornerRadius: parseCornerRadius(props["cornerRadius"], fallback: 0), border: try parseBorder(propertyObject(props["border"])), shadow: try parseShadow(propertyObject(props["shadow"])))
    }

    private func parseDivider(_ box: CampaignCanvasBox, _ props: [String: Any]) throws -> CampaignCanvasWidget {
        .divider(
            box: box, axis: (props["type"] as? String) == "vertical" ? .vertical : .horizontal,
            pattern: { switch props["style"] as? String { case "dashed": .dashed; case "dotted": .dotted; default: .solid } }(),
            strokeCap: { switch props["strokeCap"] as? String { case "round": .round; case "square": .square; default: .butt } }(),
            inset: max(0, CGFloat(propertyNumber(props["inset"]) ?? 0)),
            dashPattern: parseDashPattern(props["dashPattern"]),
            color: try designTokens.resolveColor(props["color"]) ?? .literal("#FFE0E0E0")
        )
    }

    private func parseBox(_ json: [String: Any]?) throws -> CampaignCanvasBox {
        guard let json else { return .none }
        let fillJSON = propertyObject(json["fill"])
        let fill = fillJSON?["type"] as? String == "solid" ? try parsePaint(fillJSON, allowImage: false) : .none
        return CampaignCanvasBox(fill: fill, padding: parseInsets(json["padding"]), cornerRadius: parseCornerRadius(json["cornerRadius"], fallback: 0), border: try parseBorder(propertyObject(json["border"])), shadow: try parseShadow(propertyObject(json["shadow"])))
    }

    private func parsePaint(
        _ json: [String: Any]?,
        allowImage: Bool,
        imageScaleLimit: Double = 4,
        fallback: CampaignCanvasPaint = .none
    ) throws -> CampaignCanvasPaint {
        guard let json else { return fallback }
        switch json["type"] as? String {
        case "none": return .none
        case "solid": return try designTokens.resolveColor(json["color"]).map(CampaignCanvasPaint.solid) ?? fallback
        case "gradient":
            return .gradient(
                type: { switch json["gradientType"] as? String { case "radial": .radial; case "sweep": .sweep; default: .linear } }(),
                angleDegrees: CGFloat(propertyNumber(json["angleDeg"]) ?? 180),
                centerX: clamp(propertyNumber(json["centerX"]) ?? 0.5, 0, 1),
                centerY: clamp(propertyNumber(json["centerY"]) ?? 0.5, 0, 1),
                radius: clamp(propertyNumber(json["radius"]) ?? 0.5, 0.1, 4),
                startAngleDegrees: CGFloat(propertyNumber(json["startAngleDeg"]) ?? 0),
                endAngleDegrees: CGFloat(propertyNumber(json["endAngleDeg"]) ?? 360),
                stops: try parseStops(propertyArray(json["stops"]))
            )
        case "image" where allowImage:
            return .image(source: parseMediaSource(json["source"]), positionX: clamp(propertyNumber(json["positionX"]) ?? 0.5, 0, 1), positionY: clamp(propertyNumber(json["positionY"]) ?? 0.5, 0, 1), scale: clamp(propertyNumber(json["scale"]) ?? 1, 0.1, imageScaleLimit))
        default: return fallback
        }
    }

    private func parseStops(_ raw: [[String: Any]]?) throws -> [CampaignCanvasGradientStop] {
        // Audit H-01: cap gradient stops.
        try Array((raw ?? []).prefix(ClientLimits.maxGradientStops)).compactMap { stop in
            guard let color = try designTokens.resolveColor(stop["color"]) else { return nil }
            return CampaignCanvasGradientStop(color: color, offset: clamp(propertyNumber(stop["offset"]) ?? 0, 0, 1))
        }.sorted { $0.offset < $1.offset }
    }

    private func parseMediaSource(_ raw: Any?) -> CampaignCanvasMediaSource {
        let json = propertyObject(raw) ?? [:]
        return CampaignCanvasMediaSource(url: json["url"] as? String ?? "", darkUrl: (json["darkUrl"] as? String)?.nilIfEmpty, placeholder: ImagePlaceholder.from(propertyObject(json["placeholder"])))
    }

    private func parseInsets(_ raw: Any?) -> CampaignCanvasEdgeInsets {
        let value = unwrapLiteral(raw)
        if let scalar = designNumber(value).map({ CGFloat($0) }) { return CampaignCanvasEdgeInsets(top: scalar, right: scalar, bottom: scalar, left: scalar) }
        guard let json = value as? [String: Any] else { return CampaignCanvasEdgeInsets() }
        return CampaignCanvasEdgeInsets(top: CGFloat(propertyNumber(json["top"]) ?? 0), right: CGFloat(propertyNumber(json["right"]) ?? 0), bottom: CGFloat(propertyNumber(json["bottom"]) ?? 0), left: CGFloat(propertyNumber(json["left"]) ?? 0))
    }

    private func parseCornerRadius(_ raw: Any?, fallback: CGFloat) -> CampaignCanvasCornerRadius {
        let value = unwrapLiteral(raw)
        if let scalar = designNumber(value).map({ CGFloat($0) }) { return CampaignCanvasCornerRadius(topLeft: scalar, topRight: scalar, bottomRight: scalar, bottomLeft: scalar) }
        guard let json = value as? [String: Any] else { return CampaignCanvasCornerRadius(topLeft: fallback, topRight: fallback, bottomRight: fallback, bottomLeft: fallback) }
        return CampaignCanvasCornerRadius(topLeft: CGFloat(propertyNumber(json["topLeft"]) ?? 0), topRight: CGFloat(propertyNumber(json["topRight"]) ?? 0), bottomRight: CGFloat(propertyNumber(json["bottomRight"]) ?? 0), bottomLeft: CGFloat(propertyNumber(json["bottomLeft"]) ?? 0))
    }

    private func parseBorder(
        _ json: [String: Any]?, missingColor: CampaignColor = .literal("#FFE5E7EB")
    ) throws -> CampaignCanvasBorder? {
        guard let json else { return nil }
        let color = try designTokens.resolveColor(json["color"]) ?? missingColor
        return CampaignCanvasBorder(color: color, width: max(0, CGFloat(propertyNumber(json["width"]) ?? 1)))
    }

    private func parseShadow(_ json: [String: Any]?) throws -> CampaignCanvasShadow? {
        guard let json else { return nil }
        return CampaignCanvasShadow(
            color: try designTokens.resolveColor(json["color"]) ?? .literal("#FF000000"),
            blur: min(max(0, CGFloat(propertyNumber(json["blur"]) ?? 0)), 200),
            spread: min(max(0, CGFloat(propertyNumber(json["spread"]) ?? 0)), 200),
            offsetX: CGFloat(propertyNumber(json["offsetX"]) ?? 0),
            offsetY: CGFloat(propertyNumber(json["offsetY"]) ?? 0)
        )
    }

    private func parseDashPattern(_ raw: Any?) -> [CGFloat] {
        let values: [CGFloat]
        if let list = raw as? [Any] { values = list.compactMap { designNumber($0).map { CGFloat($0) } } }
        else if let string = raw as? String { values = string.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { Double($0).map { CGFloat($0) } } }
        else { values = [] }
        // Audit H-01/H-03: cap entries and drop sub-point dashes — [1e-7] over a
        // 360 pt line asks CoreGraphics for ~3.6e9 dashes.
        let positive = values.filter { $0 >= ClientLimits.minDashLength }
        return positive.isEmpty ? [8, 4] : Array(positive.prefix(ClientLimits.maxDashEntries))
    }

    private func horizontalAlign(_ value: String) -> CampaignCanvasHorizontalAlign { switch value { case "center": .center; case "right": .right; default: .left } }
    private func verticalAlign(_ value: String) -> CampaignCanvasVerticalAlign { switch value { case "center": .center; case "bottom": .bottom; default: .top } }
    private func parseFit(_ value: String?) -> String { switch value { case "contain": "contain"; case "fill": "fill"; default: "cover" } }
    private func propertyNumber(_ raw: Any?) -> Double? {
        guard let value = designNumber(unwrapLiteral(raw)), value.isFinite else { return nil }
        return value
    }
    private func isJSONBool(_ raw: Any?) -> Bool {
        guard let number = raw as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }
    private func isJSONTrue(_ raw: Any?) -> Bool {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }
    private func propertyObject(_ raw: Any?) -> [String: Any]? { unwrapLiteral(raw) as? [String: Any] }
    private func propertyArray(_ raw: Any?) -> [[String: Any]]? { (unwrapLiteral(raw) as? [Any])?.compactMap { $0 as? [String: Any] } }
    private func positive(_ value: Double, fallback: CGFloat) -> CGFloat { value.isFinite && value > 0 ? CGFloat(value) : fallback }
    private func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> CGFloat { CGFloat(min(max(value, lower), upper)) }
    private func rawString(_ raw: Any?, fallback: String) -> String {
        switch unwrapLiteral(raw) {
        case let value as String: value
        case let value as NSNumber: value.stringValue
        default: fallback
        }
    }
    private func nonBlankString(_ raw: Any?) -> String? {
        guard let value = unwrapLiteral(raw), !(value is NSNull) else { return nil }
        let text = String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
    private func fontWeight(_ raw: Any?) -> Int? {
        guard let value = unwrapLiteral(raw), !(value is NSNull) else { return nil }
        if let string = value as? String, string.lowercased().hasPrefix("w") {
            return DigiaFontWeight.optional(String(string.dropFirst()))
        }
        return DigiaFontWeight.optional(value)
    }
    private func firstPresent(_ values: Any?...) -> Any? {
        values.first { value in
            guard let value else { return false }
            return !(value is NSNull)
        } ?? nil
    }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

private extension CampaignTypography {
    var isEmpty: Bool {
        fontFamily == nil && fontSize == nil && fontWeight == nil && lineHeight == nil && letterSpacing == nil
    }
}
