import CoreGraphics
import Foundation

/// The chrome elements of a reels campaign that the pages draw (D21, plan §2.6): the play button `digia/playButton` and the
/// seek bar `digia/seekBar`. Both are children of `templateConfig.chrome` stored like `digia/storyMute` (a `rect` as
/// fractions of the chrome canvas plus a `widget.props` bag). One pure resolver places either in the page's safe box; the same
/// cases (`testkit/contracts/chrome-element-cases.json`) run on Android and in the dashboard.

enum ChromeElementKind { case playButton, seekBar }

/// A valid `rect` as the wire carries it: fractions of the chrome canvas.
struct ChromeFractions: Equatable {
    let x: Double, y: Double, width: Double, height: Double
}

/// Where the element is drawn and where it takes touches, both in points inside the box (origin = the box's top-left).
struct ChromeResolved: Equatable {
    let rect: CGRect
    let touch: CGRect
}

private func chromeDefaultFractions(_ kind: ChromeElementKind) -> ChromeFractions {
    switch kind {
    case .playButton: return ChromeFractions(x: 0.4222, y: 0.4563, width: 0.1556, height: 0.0875)
    case .seekBar: return ChromeFractions(x: 0, y: 0.95625, width: 1, height: 0.04375)
    }
}

private let chromeButtonMin: Double = 24
private let chromeButtonMax: Double = 120
private let chromeBarMinWidth: Double = 64
private let chromeLegacyBarHeight: Double = 28

/// A wire member that is a finite number (not a boolean, not a string), as a double.
func chromeNumber(_ raw: Any?) -> Double? {
    guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let value = number.doubleValue
    return value.isFinite ? value : nil
}

/// The rect when it is four finite numbers with x and y in 0...1 and width and height in (0, 1]; anything else is nil and the
/// whole default applies (no partial repair).
func chromeValidRect(_ raw: Any?) -> ChromeFractions? {
    guard let rect = raw as? [String: Any],
          let x = chromeNumber(rect["x"]), let y = chromeNumber(rect["y"]),
          let width = chromeNumber(rect["width"]), let height = chromeNumber(rect["height"]),
          (0 ... 1).contains(x), (0 ... 1).contains(y), width > 0, width <= 1, height > 0, height <= 1
    else { return nil }
    return ChromeFractions(x: x, y: y, width: width, height: height)
}

func chromeClamp(_ value: Double, _ low: Double, _ high: Double) -> Double { max(low, min(value, high)) }

/// Places a chrome element in a safe box (design §5). `present` is whether the chrome has the child; `rect` its valid rect (nil =
/// the kind's default). An absent play button is on at the default; an absent seek bar is today's 28 pt strip, unscaled. The
/// numbers follow `chrome-element-cases.json`. Never throws: a box or canvas that is not usable resolves to an empty rect.
func resolveChromeElement(
    kind: ChromeElementKind, present: Bool, rect: ChromeFractions?, canvas: CGSize, box: CGSize, minTouch: CGFloat
) -> ChromeResolved {
    let bw = Double(box.width), bh = Double(box.height)
    guard bw.isFinite, bh.isFinite, bw > 0, bh > 0 else { return ChromeResolved(rect: .zero, touch: .zero) }
    if kind == .seekBar, !present {
        let strip = CGRect(x: 0, y: bh - min(chromeLegacyBarHeight, bh), width: bw, height: min(chromeLegacyBarHeight, bh))
        return ChromeResolved(rect: strip, touch: strip)
    }
    let fractions = (present ? rect : nil) ?? chromeDefaultFractions(kind)
    let cw = Double(canvas.width), ch = Double(canvas.height)
    let scale = cw.isFinite && cw > 0 ? bw / cw : 1
    let canvasHeight = ch.isFinite && ch > 0 ? ch : 640
    let width0 = fractions.width * bw
    let height0 = fractions.height * canvasHeight * scale
    let left0 = fractions.x * bw
    let touchMin = minTouch.isFinite ? Double(max(minTouch, 0)) : 0
    switch kind {
    case .playButton:
        let centreY = bh / 2 + ((fractions.y + fractions.height / 2) - 0.5) * canvasHeight * scale
        let centreX = left0 + width0 / 2
        let width = min(chromeClamp(width0, chromeButtonMin, chromeButtonMax), bw)
        let height = min(chromeClamp(height0, chromeButtonMin, chromeButtonMax), bh)
        let left = chromeClamp(centreX - width / 2, 0, bw - width)
        let top = chromeClamp(centreY - height / 2, 0, bh - height)
        let drawn = CGRect(x: left, y: top, width: width, height: height)
        // The touch box: grown about the centre to `minTouch`, clipped (not shifted) by the box.
        let touchW = max(width, touchMin), touchH = max(height, touchMin)
        let touchLeft = left + width / 2 - touchW / 2, touchTop = top + height / 2 - touchH / 2
        let x0 = max(0, touchLeft), y0 = max(0, touchTop)
        let x1 = min(bw, touchLeft + touchW), y1 = min(bh, touchTop + touchH)
        return ChromeResolved(rect: drawn, touch: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
    case .seekBar:
        let bottom0 = bh - (1 - fractions.y - fractions.height) * canvasHeight * scale
        let centreX = left0 + width0 / 2
        let width = min(max(width0, chromeBarMinWidth), bw)
        let height = min(height0, bh)
        let left = chromeClamp(centreX - width / 2, 0, bw - width)
        let top = chromeClamp(bottom0 - height, 0, bh - height)
        let drawn = CGRect(x: left, y: top, width: width, height: height)
        let touchH = min(max(height, touchMin), bh)
        let touchTop = max(0, top + height - touchH)
        return ChromeResolved(rect: drawn, touch: CGRect(x: left, y: touchTop, width: width, height: touchH))
    }
}

/// The chrome canvas the rect fractions are of: the chrome's own size when it is two positive numbers, else 360 x 640.
func chromeCanvasSize(_ chrome: [String: Any]) -> CGSize {
    var size = CGSize(width: 360, height: 640)
    if let width = chromeNumber(chrome["canvasWidth"]), width > 0 { size.width = CGFloat(width) }
    if let height = chromeNumber(chrome["canvasHeight"]), height > 0 { size.height = CGFloat(height) }
    return size
}

/// The play button of a reels campaign (`digia/playButton`, D21). No child at all is ON at the default place and look; a child
/// with `visible: false` is off, and no SDK default is drawn. A rect or a prop that cannot be read is the default (never an
/// error): the look is the floater's, white on `#8C000000`.
struct CampaignCanvasPlayButton: Equatable {
    var visible = true
    /// Nil: the default rect.
    var rect: ChromeFractions?
    var iconColor: CampaignColor?
    var backgroundColor: CampaignColor?
    /// The chrome canvas the rect's fractions are of (360 x 640 for every shipped campaign).
    var canvasSize = CGSize(width: 360, height: 640)

    static let standard = CampaignCanvasPlayButton()
    static let wireType = "digia/playButton"

    /// Reads the first `digia/playButton` child of the raw `chrome` object. Anything unreadable is the standard button.
    static func parse(chrome: [String: Any]?, designTokens: DesignTokenCatalog) -> CampaignCanvasPlayButton {
        guard let chrome else { return .standard }
        var button = CampaignCanvasPlayButton.standard
        button.canvasSize = chromeCanvasSize(chrome)
        for case let child as [String: Any] in chrome["children"] as? [Any] ?? [] {
            guard let widget = child["widget"] as? [String: Any], widget["type"] as? String == wireType else { continue }
            button.rect = chromeValidRect(child["rect"])
            let props = widget["props"] as? [String: Any] ?? [:]
            if let visible = props["visible"] as? NSNumber, CFGetTypeID(visible) == CFBooleanGetTypeID() {
                button.visible = visible.boolValue
            }
            button.iconColor = (try? designTokens.resolveColor(props["iconColor"])) ?? nil
            button.backgroundColor = (try? designTokens.resolveColor(props["backgroundColor"])) ?? nil
            break
        }
        return button
    }
}

/// The mute button of a reels campaign (`digia/storyMute`) as the `inSlot` player draws it (D22a): its rect, colours and `visible`.
/// A chrome with no such child has no `CampaignCanvasMuteButton` (nil: the SDK's default mute, top right). A child with `visible: false`
/// is no mute at all. A rect that cannot be read is nil: the default place, with the authored colours. The full-screen player draws
/// the canvas's own `storyMute` widget instead and never reads this.
struct CampaignCanvasMuteButton: Equatable {
    var visible = true
    /// Nil: the default place.
    var rect: ChromeFractions?
    var iconColor: CampaignColor?
    var backgroundColor: CampaignColor?
    var canvasSize = CGSize(width: 360, height: 640)

    static let wireType = "digia/storyMute"

    /// The first `digia/storyMute` child of the raw `chrome` object; nil when it has none.
    static func parse(chrome: [String: Any]?, designTokens: DesignTokenCatalog) -> CampaignCanvasMuteButton? {
        guard let chrome else { return nil }
        for case let child as [String: Any] in chrome["children"] as? [Any] ?? [] {
            guard let widget = child["widget"] as? [String: Any], widget["type"] as? String == wireType else { continue }
            var button = CampaignCanvasMuteButton()
            button.canvasSize = chromeCanvasSize(chrome)
            button.rect = chromeValidRect(child["rect"])
            let props = widget["props"] as? [String: Any] ?? [:]
            if let visible = props["visible"] as? NSNumber, CFGetTypeID(visible) == CFBooleanGetTypeID() {
                button.visible = visible.boolValue
            }
            button.iconColor = (try? designTokens.resolveColor(props["iconColor"])) ?? nil
            button.backgroundColor = (try? designTokens.resolveColor(props["backgroundColor"])) ?? nil
            return button
        }
        return nil
    }

    /// Where the authored mute is drawn in a slot box (origin = the box's top-left), or nil for the default place. The rect's
    /// fractions are of the chrome canvas scaled to the box's width, so the mute stays top-anchored whatever the slot's height
    /// (the same as the full-screen stage); the button is kept inside the box. Never throws.
    func place(in box: CGSize) -> CGRect? {
        guard let rect, box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { return nil }
        let cw = Double(canvasSize.width), ch = Double(canvasSize.height)
        let scale = cw.isFinite && cw > 0 ? Double(box.width) / cw : 1
        let canvasHeight = ch.isFinite && ch > 0 ? ch : 640
        let width = min(rect.width * Double(box.width), Double(box.width))
        let height = min(rect.height * canvasHeight * scale, Double(box.height))
        let left = chromeClamp(rect.x * Double(box.width), 0, Double(box.width) - width)
        let top = chromeClamp(rect.y * canvasHeight * scale, 0, Double(box.height) - height)
        return CGRect(x: left, y: top, width: width, height: height)
    }
}

/// The seek bar of a reels campaign (`digia/seekBar`, D21): its rect is the bar's place and touch box, the props its look. A
/// chrome with no such child has no `CampaignCanvasSeekBar` at all (nil: today's bar). Whether the bar shows stays
/// `player.showSeekBar`. A rect or a prop that cannot be read is the default; a number out of range is clamped. Never an error.
struct CampaignCanvasSeekBar: Equatable {
    /// Nil: the default rect.
    var rect: ChromeFractions?
    var activeColor: CampaignColor?
    var trackColor: CampaignColor?
    var thumbColor: CampaignColor?
    /// Design units (points on a 360-wide canvas), clamped.
    var barHeight: Double = 2
    var activeBarHeight: Double = 4
    var cornerRadius: Double = 0
    var thumbSize: Double = 12
    var canvasSize = CGSize(width: 360, height: 640)

    static let wireType = "digia/seekBar"

    /// The first `digia/seekBar` child of the raw `chrome` object; nil when it has none.
    static func parse(chrome: [String: Any]?, designTokens: DesignTokenCatalog) -> CampaignCanvasSeekBar? {
        guard let chrome else { return nil }
        for case let child as [String: Any] in chrome["children"] as? [Any] ?? [] {
            guard let widget = child["widget"] as? [String: Any], widget["type"] as? String == wireType else { continue }
            var bar = CampaignCanvasSeekBar()
            bar.canvasSize = chromeCanvasSize(chrome)
            bar.rect = chromeValidRect(child["rect"])
            let props = widget["props"] as? [String: Any] ?? [:]
            func number(_ key: String, _ fallback: Double, _ low: Double, _ high: Double) -> Double {
                chromeNumber(props[key]).map { chromeClamp($0, low, high) } ?? fallback
            }
            bar.barHeight = number("barHeight", bar.barHeight, 1, 16)
            bar.activeBarHeight = number("activeBarHeight", bar.activeBarHeight, 1, 24)
            bar.cornerRadius = number("cornerRadius", bar.cornerRadius, 0, 12)
            bar.thumbSize = number("thumbSize", bar.thumbSize, 0, 32)
            bar.activeColor = (try? designTokens.resolveColor(props["activeColor"])) ?? nil
            bar.trackColor = (try? designTokens.resolveColor(props["trackColor"])) ?? nil
            bar.thumbColor = (try? designTokens.resolveColor(props["thumbColor"])) ?? nil
            return bar
        }
        return nil
    }
}
