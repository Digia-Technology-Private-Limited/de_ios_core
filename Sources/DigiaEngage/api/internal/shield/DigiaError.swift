/// A request body that is not valid JSON (a non-finite number in host-typed values).
/// Raised as a Swift error so `JSONSerialization` never raises an `NSException`.
enum DigiaError: Error, Sendable {
    case invalidJSON
}
