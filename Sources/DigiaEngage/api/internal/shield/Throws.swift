import Foundation

/// The throws toolkit: total replacements for Swift's trap-producing operators.
///
/// `!` (force unwrap), `array[i]` (out-of-bounds), `as!` (wrong-type cast) and
/// `try!` are CPU traps (`brk #1`) — `do/catch` cannot catch them. These
/// helpers convert the same operations into ordinary `throw`s of
/// ``DigiaError`` (Phase 2a), which an entry-point boundary
/// (``EngageShield``) *can* catch. In render paths — where nothing may throw
/// — use the non-throwing `safeAt` variants and degrade to a fallback view.
///
/// No message text is ever built from server data: hints are static strings
/// and `castFailed` records only the two type names, so reporting one of
/// these cannot leak PII into logs or telemetry.

/// Total replacement for `value!`: throws ``DigiaError/unexpectedNil`` on nil.
func unwrap<T>(_ value: T?, hint: String = "") throws -> T {
    guard let value else { throw DigiaError.unexpectedNil(hint) }
    return value
}

extension Collection where Index == Int {
    /// Total replacement for `self[index]`: throws
    /// ``DigiaError/indexOutOfBounds`` instead of trapping. Covers `Array` and
    /// `ArraySlice` (whose `Index` is `Int`); see `String.at(_:)` for strings.
    func at(_ index: Int) throws -> Element {
        guard indices.contains(index) else {
            throw DigiaError.indexOutOfBounds(index: index, count: count)
        }
        return self[index]
    }

    /// Non-throwing variant of ``at(_:)`` for render paths: `nil` instead of a
    /// trap, so the caller can degrade to `EmptyView()` or a fallback value.
    func safeAt(_ index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension String {
    /// Total replacement for integer-indexed string access: throws
    /// ``DigiaError/indexOutOfBounds`` instead of trapping. `index(_:offsetBy:)`
    /// without a limit traps on overshoot, so the limited form is used.
    func at(_ offset: Int) throws -> Character {
        guard offset >= 0,
              let index = self.index(startIndex, offsetBy: offset, limitedBy: endIndex),
              index < endIndex
        else {
            throw DigiaError.indexOutOfBounds(index: offset, count: count)
        }
        return self[index]
    }

    /// Non-throwing variant of ``at(_:)`` for render paths.
    func safeAt(_ offset: Int) -> Character? {
        guard offset >= 0,
              let index = self.index(startIndex, offsetBy: offset, limitedBy: endIndex),
              index < endIndex
        else { return nil }
        return self[index]
    }
}

/// Total replacement for `value as! T`: throws ``DigiaError/castFailed`` on a
/// type mismatch instead of trapping. Records only the two type names.
func safeCast<T>(_ value: Any, to type: T.Type = T.self) throws -> T {
    guard let casted = value as? T else {
        throw DigiaError.castFailed(from: Swift.type(of: value), to: type)
    }
    return casted
}
