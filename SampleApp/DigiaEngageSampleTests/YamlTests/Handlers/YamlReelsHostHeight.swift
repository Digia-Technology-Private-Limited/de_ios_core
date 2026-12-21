import SwiftUI

// D25: `mountSlot: { key, hostHeight }` and `mountSlot: { key, host: unbounded }`. The map form of `mountSlot` hosts the slot with a FIXED height in points; the string form (and a
// map without `hostHeight`) is today's unbounded host. Kept in this file so the host handlers and the world only carry the one
// call and the one modifier that read it.

@MainActor enum YamlReelsHostHeight {
    private static var heights: [String: CGFloat] = [:]
    private static var unbounded: Set<String> = []

    /// Remembers (or, when `args` carry none, forgets) the fixed height the host gives slot `args["key"]`. Called by every `mountSlot`.
    static func record(_ args: [String: Any]) {
        guard let key = args["key"] as? String else { return }
        // `host: unbounded`: the slot sits in a vertical scroll view, as in a customer's feed, so the host offers it no height.
        if args["host"] as? String == "unbounded" { unbounded.insert(key) } else { unbounded.remove(key) }
        let raw = args["hostHeight"]
        if let number = (raw as? Double) ?? (raw as? Int).map(Double.init), number.isFinite, number >= 0 {
            heights[key] = CGFloat(number)
        } else {
            heights[key] = nil
        }
    }

    static func height(of key: String) -> CGFloat? { heights[key] }
    static func isUnbounded(_ key: String) -> Bool { unbounded.contains(key) }
}

/// The host's fixed height around a mounted `DigiaSlot`, when the test gave one.
struct YamlSlotHostHeight: ViewModifier {
    let key: String

    @MainActor func body(content: Content) -> some View {
        if let height = YamlReelsHostHeight.height(of: key) {
            content.frame(height: height)
        } else if YamlReelsHostHeight.isUnbounded(key) {
            ScrollView { content }
        } else {
            content
        }
    }
}
