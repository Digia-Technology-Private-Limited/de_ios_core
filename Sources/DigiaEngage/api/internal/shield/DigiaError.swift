import Foundation

/// Errors for the SDK crash shield's total (non-trapping) conversions.
///
/// A Swift runtime trap (`Int(Double.infinity)`, an inverted `ClosedRange`,
/// `UInt64` overflow) is `brk #1` — uncatchable by design. These errors are the
/// opposite: ordinary `throw`s that a `do/catch` boundary (Phase 2b) can catch,
/// so server-fed values degrade to a fallback instead of killing the host app.
///
/// No message text is ever built from server data — only static hints and
/// counts — so recording one of these cannot leak PII into logs or telemetry.
enum DigiaError: Error, Sendable {
    case unexpectedNil(String)
    case indexOutOfBounds(index: Int, count: Int)
    case castFailed(from: Any.Type, to: Any.Type)
    case invalidJSON
    case nonFiniteNumber
}
