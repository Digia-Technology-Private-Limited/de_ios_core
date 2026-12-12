import Foundation
import SwiftUI

/// A parsed splash campaign: the canvas it draws and how long it stays.
///
/// The dashboard's wire shape is `templateConfig = { templateType: "splash", designWidth, container, canvas }`
/// with no `layoutMode`, so the nudge parser's canvas check does not apply. This reads the canvas
/// itself and takes the duration from `container.durationMs`. `{{ }}` tokens are never resolved:
/// user data is not loaded at cold start.
struct SplashConfig: Equatable {
    let canvas: CampaignCanvas
    let designWidth: CGFloat
    /// Already clamped to 500 to 10000 ms.
    let durationMs: Int
    let priority: Int
    /// `container.safeAreaMode`. `none`, `insetContent` or `insetSurface`; missing or unknown is `.none` (full bleed).
    var safeAreaMode: BottomSafeAreaMode = .none

    /// The fixed full-screen surface the canvas draws in: no close control, no barrier, and the
    /// splash's own `safeAreaMode` (the canvas fits inside the safe area in the inset modes).
    var surface: NudgeSurface {
        NudgeSurface.fromJson(
            ["displayType": "full_screen", "safeAreaMode": safeAreaMode.rawValue], canvasMode: true)
    }

    /// Nil when the canvas is missing or unreadable: the campaign is dropped, the others still load.
    /// `campaign` is the whole campaign object, because `priority` sits beside `templateConfig`.
    static func fromJson(
        templateConfig: [String: Any],
        campaign: [String: Any],
        designTokens: DesignTokenCatalog
    ) -> SplashConfig? {
        guard let rawCanvas = templateConfig["canvas"] as? [String: Any] else { return nil }
        guard let canvas = try? CampaignCanvasParser(designTokens: designTokens).parse(rawCanvas) else { return nil }
        let rawWidth = CGFloat(templateConfig.double("designWidth", default: Double(defaultCampaignCanvasDesignWidth)))
        let container = templateConfig["container"] as? [String: Any]
        return SplashConfig(
            canvas: canvas,
            designWidth: rawWidth.isFinite && rawWidth > 0 ? rawWidth : defaultCampaignCanvasDesignWidth,
            durationMs: SplashDuration.from(container?["durationMs"]),
            priority: splashJSONInt(campaign["priority"]) ?? Int(defaultPriority),
            safeAreaMode: (container?["safeAreaMode"] as? String).flatMap(BottomSafeAreaMode.init(rawValue:)) ?? .none
        )
    }
}

/// A JSON number as an `Int`, else nil. Clamped to ±1e9 first, so a huge value cannot trap.
func splashJSONInt(_ raw: Any?) -> Int? {
    guard let number = ruleJSONNumber(raw), number.isFinite else { return nil }
    return Int(max(min(number, 1e9), -1e9))
}
