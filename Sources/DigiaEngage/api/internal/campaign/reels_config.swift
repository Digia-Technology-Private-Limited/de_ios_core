import Foundation

/// The SDK's one logging style — see ``DigiaLogger``.
private let log = DigiaLogger()

// Ported from Android `ReelsConfig.kt`. A reels campaign (`campaignType == "reels"`) is a vertical,
// full-screen video player with an entry point. Partial degrades (a reel left out, the cap, a
// non-boolean `showSeekBar`, an unreadable overlay or chrome, a second rail) are PARSE logs with no
// health reason; an unrenderable campaign is `Result.invalid`, which the trigger reports as the one
// health signal (`invalid_config`, cause `invalid_reels`).

/// How the player behaves at the end of a reel.
enum ReelsEndBehavior: Equatable {
    case loop
    case advance
}

/// How a reels campaign reaches the player. Each entry reuses the model its sibling campaign types
/// already have.
enum ReelsEntry: Equatable {
    /// The trigger opens the player.
    case direct
    /// A floating window (a story-less floater entry, as gamification uses) opens the player.
    case floating(FloaterStoryConfig)
    /// `inline` / `inSlot`: the reels player inside the slot (D16); it never opens a full-screen one. `heightPerWidth` is the
    /// slot height over its width the campaign sets (D17: `canvasHeight` over `designWidth`), nil when it sets none.
    ///
    /// `adaptToSlotHeight` (D25, `entry.adaptToSlotHeight`): the slot takes the height its host offers instead of capping the
    /// campaign's. Only a JSON boolean `true` is on; absent, `false`, or any other type is off, and it is read for this entry only.
    case inSlot(slotKey: String, heightPerWidth: CGFloat? = nil, adaptToSlotHeight: Bool = false)
    /// `inline` / `canvas`: a designed card, with at most one reels rail widget. Carries its own slot key.
    case inlineCanvas(InlineCanvasConfig)
}

/// The slot content of a reels `inSlot` entry (reels plan I8, D16): the SDK draws the reels player in the slot. It carries
/// nothing else: the reels come from the entry's snapshot (``ReelsSurface``), so the slot and the
/// player read one list. A `canvas` entry is an ordinary ``InlineCanvasConfig`` instead. `CampaignModel.inlineSlotKey` reads the slot key
/// of the entry (the rule picker's slot grouping).
struct InlineReelsSlotConfig: Equatable {
    let slotKey: String
    /// D25: the entry's `adaptToSlotHeight` flag (see ``ReelsEntry/inSlot(slotKey:heightPerWidth:adaptToSlotHeight:)``).
    var adaptToSlotHeight = false
}

/// The slot height range an author can set (D17): design pixels at ``reelsSlotDefaultDesignWidth``, scaled with `designWidth`.
let reelsSlotMinHeight = 48.0
let reelsSlotMaxHeight = 800.0
let reelsSlotDefaultDesignWidth = 360.0

/// An image reel stays this long by default and within these bounds, in seconds (D17).
let reelImageDefaultSec = 5.0
let reelImageMinSec = 1.0
let reelImageMaxSec = 60.0

struct ReelsPlayerConfig: Equatable {
    var startMuted = true
    var endBehavior = ReelsEndBehavior.loop
    var showSeekBar = true
    /// The chrome's `digia/playButton` (D21): on at its default when the chrome has none, or when the chrome is unreadable
    /// or too new (the canvas parser rejects it): then no element is read from it.
    var playButton = CampaignCanvasPlayButton.standard
    /// The chrome's `digia/seekBar` (D21); nil when the chrome has none: today's bar.
    var seekBar: CampaignCanvasSeekBar?
    /// The chrome's `digia/storyMute` (D22a), read only by the `inSlot` player; nil when the chrome has none: the SDK's default mute.
    var muteButton: CampaignCanvasMuteButton?
}

struct Reel: Equatable {
    let id: String
    /// `https` only. Nil for an image reel (D17), which has ``imageUrl`` instead.
    let videoUrl: String?
    /// The author's own poster override; nil unless it is an `https` string. Poster order is this,
    /// then ``poster`` (P10).
    let posterUrl: String?
    /// The backend-cut poster for ``videoUrl`` from the campaign's `videoPosters`, if any. Set by
    /// ``ReelsConfig/withVideoPosters(_:)``.
    var poster: VideoPoster? = nil
    /// Drawn over the video, transparent: its stored background is ignored. Nil when absent or unreadable.
    let overlay: CampaignCanvas?
    /// The picture of an image reel (D17), `https` only; nil for a video reel.
    var imageUrl: String? = nil
    /// How long an image reel stays on screen, 1 to 60 s (default 5 s); unused by a video.
    var imageDurationMs = 5_000
    /// How the video or the picture fills the page (D17): the story's own fit, `cover` unless the reel says otherwise.
    var fit = StoryMediaFit.cover
    /// The rail card's own poster (D20): `https` only, video reels only. The rail tile alone draws it; the player never reads it.
    var railPosterUrl: String? = nil

    var isImage: Bool { imageUrl != nil }
}

/// A reels campaign's config. ``reels`` is never empty and holds at most ``ReelsConfig/maxReels``.
struct ReelsConfig: Equatable {
    /// The most reels one campaign plays (reels plan §2.2, PRD limits).
    static let maxReels = 20

    var entry: ReelsEntry
    let player: ReelsPlayerConfig
    /// The chrome drawn over every reel; nil means the SDK's own close alone (P9).
    let chrome: CampaignCanvas?
    var reels: [Reel]
    /// The campaign's whole `videoPosters` map, for the videos of the overlays and the chrome: a player with no
    /// presenting view (a `direct` entry) hands it to them through the environment (P0r3-08). Empty when the
    /// campaign has none.
    var videoPosters = VideoPosters.empty

    enum Result: Equatable {
        case ok(ReelsConfig)
        /// The campaign cannot render: a trigger drops with `invalid_config`. The payload is the detail.
        case invalid(String)
    }

    /// This config carrying the campaign's `videoPosters`: each reel's backend-cut poster, and the
    /// posters of the entry's own canvas videos.
    func withVideoPosters(_ posters: VideoPosters) -> ReelsConfig {
        var copy = self
        copy.videoPosters = posters
        copy.reels = reels.map { reel in
            var reel = reel
            reel.poster = reel.videoUrl.flatMap { posters.poster(forVideoUrl: $0) }
            return reel
        }
        switch entry {
        case .floating(var floater):
            floater.videoPosters = posters
            copy.entry = .floating(floater)
        case .inlineCanvas(var card):
            card.videoPosters = posters
            copy.entry = .inlineCanvas(card)
        case .direct, .inSlot:
            break
        }
        return copy
    }

    /// Never throws for data reasons: anything unreadable degrades, or is `.invalid`. Only a nested
    /// parser's `ReportedParseFailure` (a canvas version this build cannot read, already reported)
    /// passes through, as it does for every other campaign type.
    static func fromJson(
        _ json: [String: Any]?,
        campaignKey: String,
        designTokens: DesignTokenCatalog = .empty
    ) throws -> Result {
        guard let json else { return invalid(campaignKey, "reels campaign has no templateConfig") }
        let entry: ReelsEntry
        switch try parseEntry(json, designTokens: designTokens, campaignKey: campaignKey) {
        case .ok(let parsed): entry = parsed
        case .bad(let reason): return invalid(campaignKey, reason)
        }
        let reels = parseReels(json, campaignKey: campaignKey, designTokens: designTokens)
        if reels.isEmpty { return invalid(campaignKey, "reels campaign has no valid reel") }
        let chrome = (json["chrome"] as? [String: Any]).flatMap {
            parseCanvas(
                CampaignCanvasParser(designTokens: designTokens, ignoreEntryActions: true),
                $0, campaignKey: campaignKey, what: "chrome")
        }
        var player = parsePlayer(json["player"] as? [String: Any], campaignKey: campaignKey)
        // A chrome the canvas parser rejected is no chrome: the default button and today's bar (design 4).
        if chrome != nil {
            player.playButton = CampaignCanvasPlayButton.parse(chrome: json["chrome"] as? [String: Any], designTokens: designTokens)
            player.seekBar = CampaignCanvasSeekBar.parse(chrome: json["chrome"] as? [String: Any], designTokens: designTokens)
            player.muteButton = CampaignCanvasMuteButton.parse(chrome: json["chrome"] as? [String: Any], designTokens: designTokens)
        }
        // A reels campaign was read: the link monitor starts now, seconds before any slot shows, so the first path (metered or not)
        // is there when the first in-slot player decides whether to start by itself (D6; its first update comes after `start()`).
        ReelsLinkSource.start()
        return .ok(ReelsConfig(
            entry: entry,
            player: player,
            chrome: chrome,
            reels: reels))
    }

    private static func invalid(_ campaignKey: String, _ reason: String) -> Result {
        log.e("Dropped — \(reason)", campaign: campaignKey, stage: .parse)
        return .invalid(reason)
    }

    private enum EntryResult {
        case ok(ReelsEntry)
        case bad(String)
    }

    private static func parseEntry(
        _ json: [String: Any], designTokens: DesignTokenCatalog, campaignKey: String
    ) throws -> EntryResult {
        guard let entry = json["entry"] as? [String: Any] else { return .bad("reels campaign has no entry") }
        let kind = entry["kind"] as? String
        switch kind {
        case "direct":
            return .ok(.direct)
        case "floating":
            guard let teaser = json["teaser"] as? [String: Any],
                  var floater = try parseOrNil({
                      try FloaterStoryConfig.fromJson(teaser, designTokens: designTokens, requiresStory: false)
                  })
            else { return .bad("reels floating entry has no valid teaser canvas") }
            // The entry's text resolves against the campaign's variables, which sit beside the teaser.
            floater.variableSchemas = NudgeConfig.parseVariableSchemas(json)
            return .ok(.floating(floater))
        case "inline":
            guard let slotKey = trimmedNonBlank(json["slotKey"]) else {
                return .bad("reels inline entry has no slotKey")
            }
            let style = entry["inlineStyle"] as? String
            switch style {
            case "inSlot":
                return .ok(.inSlot(
                    slotKey: slotKey, heightPerWidth: slotHeightPerWidth(entry, campaignKey: campaignKey),
                    adaptToSlotHeight: strictBool(entry["adaptToSlotHeight"]) == true))
            case "canvas":
                // The card is the inline canvas payload; its slot key sits beside it.
                guard var cardJson = json["card"] as? [String: Any] else {
                    return .bad("reels canvas entry has no readable card")
                }
                cardJson["slotKey"] = slotKey
                guard var card = try InlineCanvasConfig.fromJson(
                    cardJson, designTokens: designTokens, allowReelsRail: true)
                else { return .bad("reels canvas entry has no readable card") }
                card.canvas = card.canvas.withOneRail(campaignKey: campaignKey)
                card.variableSchemas = NudgeConfig.parseVariableSchemas(json)
                return .ok(.inlineCanvas(card))
            default:
                return .bad("reels inline entry has unknown inlineStyle '\(style ?? "")'")
            }
        default:
            return .bad("reels entry kind is missing or unknown ('\(kind ?? "")')")
        }
    }

    /// The slot height over the slot width the campaign sets (D17): `canvasHeight` in design pixels against `designWidth` (360
    /// when missing), kept inside 48 to 800 at 360. Nil (no height set, the old slot rule) when `canvasHeight` is missing or
    /// not a number, or `designWidth` is present and not a positive number. A `canvas` entry never reads them.
    static func slotHeightPerWidth(_ entry: [String: Any], campaignKey: String) -> CGFloat? {
        guard entry["canvasHeight"] != nil else { return nil }
        let height = strictNumber(entry["canvasHeight"])
        let designWidth = entry["designWidth"] == nil ? reelsSlotDefaultDesignWidth : strictNumber(entry["designWidth"])
        guard let height, let designWidth, designWidth > 0 else {
            log.w(
                "inSlot canvasHeight or designWidth is unreadable; no slot height is set",
                campaign: campaignKey, stage: .parse)
            return nil
        }
        let limit = designWidth / reelsSlotDefaultDesignWidth
        let clamped = min(max(height, reelsSlotMinHeight * limit), reelsSlotMaxHeight * limit)
        return CGFloat(clamped / designWidth)
    }

    /// `durationSec` of an image reel in ms: missing, not a number or not positive is 5 s; outside 1 to 60 s is clamped (D17).
    static func imageDurationMs(_ raw: Any?) -> Int {
        let seconds = strictNumber(raw).flatMap { $0 > 0 ? $0 : nil } ?? reelImageDefaultSec
        return Int((min(max(seconds, reelImageMinSec), reelImageMaxSec) * 1000).rounded())
    }

    private static func parsePlayer(_ json: [String: Any]?, campaignKey: String) -> ReelsPlayerConfig {
        var player = ReelsPlayerConfig()
        guard let json else { return player }
        if let startMuted = strictBool(json["startMuted"]) { player.startMuted = startMuted }
        if json["endBehavior"] as? String == "advance" { player.endBehavior = .advance }
        if let seekBar = strictBool(json["showSeekBar"]) {
            player.showSeekBar = seekBar
        } else if json["showSeekBar"] != nil {
            log.w("showSeekBar is not a boolean; the seek bar stays on", campaign: campaignKey, stage: .parse)
        }
        return player
    }

    /// The reels that can play, in order. A reel without an id, with a non-`https` link, or
    /// repeating an earlier id is left out and logged; the cap counts what remains.
    private static func parseReels(
        _ json: [String: Any], campaignKey: String, designTokens: DesignTokenCatalog
    ) -> [Reel] {
        guard let array = json["reels"] as? [Any] else { return [] }
        let overlayParser = CampaignCanvasParser(designTokens: designTokens, ignoreEntryActions: true)
        var reels: [Reel] = []
        var seen = Set<String>()
        for (index, raw) in array.enumerated() {
            guard let item = raw as? [String: Any] else {
                skipReel(campaignKey, index, "is not an object")
                continue
            }
            guard let id = trimmedNonBlank(item["id"]) else {
                skipReel(campaignKey, index, "has no id")
                continue
            }
            // `type` missing or null is a video; anything but `video` or `image` leaves the reel out (D17).
            let type = item["type"]
            if let type, !(type is NSNull), (type as? String) != "video", (type as? String) != "image" {
                skipReel(campaignKey, index, "'\(id)' has an unknown type")
                continue
            }
            let isImage = (type as? String) == "image"
            let linkKey = isImage ? "imageUrl" : "videoUrl"
            guard let link = (item[linkKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  isHttps(link)
            else {
                skipReel(campaignKey, index, "'\(id)' has no https \(linkKey)")
                continue
            }
            if seen.contains(id) {
                skipReel(campaignKey, index, "'\(id)' repeats an earlier id")
                continue
            }
            if reels.count == maxReels {
                log.w(
                    "More than \(maxReels) reels; the first \(maxReels) are kept",
                    campaign: campaignKey, stage: .parse)
                break
            }
            seen.insert(id)
            let overlay = (item["overlay"] as? [String: Any])
                .flatMap { parseCanvas(overlayParser, $0, campaignKey: campaignKey, what: "reel '\(id)' overlay") }
                // Transparent over the video; a stored background is not drawn (PRD §4).
                .map { CampaignCanvas(version: $0.version, width: $0.width, height: $0.height,
                                      background: .none, children: $0.children) }
            reels.append(Reel(
                id: id,
                videoUrl: isImage ? nil : link,
                posterUrl: isImage ? nil : (item["posterUrl"] as? String)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .flatMap { isHttps($0) ? $0 : nil },
                overlay: overlay,
                imageUrl: isImage ? link : nil,
                imageDurationMs: imageDurationMs(item["durationSec"]),
                // The story's own reading of the wire fit, with the image rule for both types: a reel video may be stretched (O40).
                fit: StoryMediaFit.fromWireValue((item["fit"] as? String) ?? "", mediaType: .image),
                railPosterUrl: isImage ? nil : railPosterUrlOf(item["railPosterUrl"])))
        }
        return reels
    }

    private static func skipReel(_ campaignKey: String, _ index: Int, _ why: String) {
        log.w("Reel at index \(index) left out — it \(why)", campaign: campaignKey, stage: .parse)
    }

    /// A canvas, or nil (logged) when this build cannot read it: the reels keep playing without it.
    private static func parseCanvas(
        _ parser: CampaignCanvasParser, _ json: [String: Any], campaignKey: String, what: String
    ) -> CampaignCanvas? {
        do {
            return try parser.parse(json)
        } catch {
            log.w(
                "Reels \(what) is unreadable and is left out",
                campaign: campaignKey, error: error, stage: .parse)
            return nil
        }
    }

    private static func isHttps(_ url: String) -> Bool { url.lowercased().hasPrefix("https://") }

    private static func trimmedNonBlank(_ raw: Any?) -> String? {
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
        else { return nil }
        return text
    }

    /// A finite JSON number only: a boolean bridges to `NSNumber` too, and is not one.
    private static func strictNumber(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        return value.isFinite ? value : nil
    }

    /// A JSON boolean only: `0` and `1` bridge to `Bool` through `NSNumber`, and are not booleans.
    private static func strictBool(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

private extension CampaignCanvas {
    /// Keeps the first reels rail and skips (and logs) any later one: a card shows one rail.
    func withOneRail(campaignKey: String) -> CampaignCanvas {
        var seen = false
        let kept = children.filter { child in
            guard case .widget(_, _, .reelsRail) = child else { return true }
            if seen {
                log.w(
                    "Second reels rail on the card skipped; the first is kept",
                    campaign: campaignKey, stage: .parse)
                return false
            }
            seen = true
            return true
        }
        return kept.count == children.count
            ? self
            : CampaignCanvas(version: version, width: width, height: height, background: background, children: kept)
    }
}
