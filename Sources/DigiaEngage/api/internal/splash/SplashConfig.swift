import Foundation
import SwiftUI

/// A parsed splash campaign: the canvas it draws and how long it stays.
///
/// The dashboard's wire shape is `templateConfig = { templateType: "splash", designWidth, container, canvas }`
/// with no `layoutMode`, so the nudge parser's canvas check does not apply. This reads the canvas
/// itself and takes the duration from `container.durationMs`. `{{ }}` tokens are never resolved:
/// user data is not loaded at cold start.
struct SplashConfig: Equatable {
    static let defaultDurationMs = 1500
    static let minDurationMs = 500
    static let maxDurationMs = 10_000
    /// The backend's default priority, read when a campaign carries none.
    static let defaultPriority = 600

    let canvas: CampaignCanvas
    let designWidth: CGFloat
    /// Already clamped to 500 to 10000 ms.
    let durationMs: Int
    let priority: Int

    /// The fixed full-screen surface the canvas draws in: no close control, no barrier.
    var surface: NudgeSurface {
        NudgeSurface.fromJson(["displayType": "fullScreen"], canvasMode: true)
    }

    static func clampDuration(_ raw: Int?) -> Int {
        guard let raw else { return defaultDurationMs }
        return min(max(raw, minDurationMs), maxDurationMs)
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
        let duration = (container?["durationMs"] as? NSNumber).flatMap { number -> Int? in
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
            return Int(max(min(number.doubleValue, 1e9), -1e9))
        }
        let priority = (campaign["priority"] as? NSNumber).flatMap { number -> Int? in
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
            return Int(max(min(number.doubleValue, 1e9), -1e9))
        } ?? defaultPriority
        return SplashConfig(
            canvas: canvas,
            designWidth: rawWidth.isFinite && rawWidth > 0 ? rawWidth : defaultCampaignCanvasDesignWidth,
            durationMs: clampDuration(duration),
            priority: priority
        )
    }
}
