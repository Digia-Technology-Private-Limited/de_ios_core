import Foundation

/// `JSONSerialization` encoding that cannot raise `NSInvalidArgumentException`.
///
/// `try? JSONSerialization.data(withJSONObject:)` does **not** catch the
/// ObjC exception raised for a non-finite number (`-inf` from `-1e999`, `NaN`
/// pasted by a user into a survey answer): the process aborts with
/// `SIGABRT` straight through the `try?` (audit RC-4, probe-verified).
/// Every encode of parsed, persisted, or user-typed JSON must go through
/// here: the `isValidJSONObject` guard up front makes the encode safe.
enum JSONSafe {
    /// Encoded JSON, or `nil` when `value` is not valid JSON (non-finite
    /// numbers, non-JSON roots). Never throws, never raises.
    static func data(
        _ value: Any, options: JSONSerialization.WritingOptions = []
    ) -> Data? {
        guard JSONSerialization.isValidJSONObject(value) else { return nil }
        return try? JSONSerialization.data(withJSONObject: value, options: options)
    }
}
