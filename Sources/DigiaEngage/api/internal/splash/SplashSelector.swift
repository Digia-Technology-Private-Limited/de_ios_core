import Foundation

/// What the selector needs to know about one splash campaign. A small value, so the rules run
/// without any campaign or UI type.
struct SplashCandidate: Equatable, Sendable {
    let id: String
    let campaignKey: String
    let audienceGated: Bool
    let priority: Int
    /// As the server sent it. Compared as a date for the tie-break, as text for cache equality.
    let updatedAt: String?
}

enum SplashSelector {
    /// The backend's default priority, read when a campaign carries none or a bad one.
    static let defaultPriority = 600

    /// A whole number from the wire, else the default. Booleans, text and non-finite values count as missing.
    static func priority(from raw: Any?) -> Int {
        SplashNumber.int(raw) ?? defaultPriority
    }

    /// Picks the one splash to cache for this user.
    ///
    /// Eligible are every candidate with no audience, plus every audience candidate whose key is in
    /// `eligibleKeys`. Among those the highest priority wins, then the newest `updatedAt` (a missing
    /// or unreadable one counts as oldest), then the smallest `id` by plain byte order. Having an
    /// audience gives no advantage.
    static func select(_ candidates: [SplashCandidate], eligibleKeys: [String]) -> SplashCandidate? {
        let eligible = candidates.filter { !$0.audienceGated || eligibleKeys.contains($0.campaignKey) }
        return eligible.min { isBetter($0, than: $1) }
    }

    private static func isBetter(_ a: SplashCandidate, than b: SplashCandidate) -> Bool {
        if a.priority != b.priority { return a.priority > b.priority }
        let dateA = parse(a.updatedAt), dateB = parse(b.updatedAt)
        if dateA != dateB { return dateA > dateB }
        return Array(a.id.utf8).lexicographicallyPrecedes(Array(b.id.utf8))
    }

    // Built once: a formatter is costly to make and `date(from:)` is thread-safe.
    private nonisolated(unsafe) static let withFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private nonisolated(unsafe) static let plain = ISO8601DateFormatter()

    private static func parse(_ text: String?) -> Date {
        guard let text else { return .distantPast }
        return withFraction.date(from: text) ?? plain.date(from: text) ?? .distantPast
    }
}

/// What to do with the cached splash after a selection.
enum SplashCacheAction: Equatable {
    case keep
    case download
    case clear
}

enum SplashCachePlan {
    /// The identity of the stored chosen entry, as far as the decision cares.
    struct Stored: Equatable, Sendable {
        let id: String
        let updatedAt: String?
        let ownerUserId: String?
    }

    /// - Parameters:
    ///   - winner: the selected splash, nil when the bundle had none.
    ///   - stored: the chosen entry on disk, nil when there is none.
    ///   - ownerNow: the current user id, nil for an anonymous user.
    ///   - deferSelection: an identified user whose audience context is missing, so the selection
    ///     cannot be trusted. Nothing changes.
    static func decide(
        winner: SplashCandidate?, stored: Stored?, ownerNow: String?, deferSelection: Bool
    ) -> SplashCacheAction {
        if deferSelection { return .keep }
        guard let winner else { return stored == nil ? .keep : .clear }
        guard let stored else { return .download }
        if stored.id != winner.id || stored.updatedAt != winner.updatedAt { return .download }
        // An audience splash belongs to the user it was chosen for.
        if winner.audienceGated && stored.ownerUserId != ownerNow { return .download }
        return .keep
    }
}

/// Reads a JSON number as an `Int` without trusting it: no booleans, no text, no infinities.
enum SplashNumber {
    static func int(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return Int(max(min(number.doubleValue, 1e9), -1e9))
    }
}
