#if DEBUG || DIGIA_FAULT_INJECTION
import Foundation

/// The error a fault point throws, so a test's report is never taken for a real crash.
struct DigiaInjectedFault: Error {}

/// Fault injection (contract §8), compiled out of release builds.
///
/// Arm string: `<surface>.<phase>[@<campaignKey>][#<count>][:objc]`, several
/// separated by commas, empty to disarm. SDK-wide points: `api.setUserId`,
/// `api.setCurrentScreen`, `network.campaigns`, `storage.read`.
@MainActor
enum DigiaFault {
    struct Arm: Equatable {
        let point: String
        let campaignKey: String?
        /// Fires left; nil fires every time.
        var count: Int?
        let objc: Bool
    }

    private(set) static var arms: [Arm] = []

    static func arm(_ spec: String) {
        arms = spec.split(separator: ",").compactMap { parse(String($0)) }
    }

    /// Launch environment `DIGIA_FAULT`, else user default `digia.debug.fault`.
    static func armFromEnvironment() {
        let spec = ProcessInfo.processInfo.environment["DIGIA_FAULT"]
            ?? UserDefaults.standard.string(forKey: "digia.debug.fault")
        if let spec { arm(spec) }
    }

    static func parse(_ raw: String) -> Arm? {
        var rest = raw.trimmingCharacters(in: .whitespaces)
        let objc = rest.hasSuffix(":objc")
        if objc { rest.removeLast(5) }
        var count: Int?
        if let hash = rest.lastIndex(of: "#") {
            count = Int(rest[rest.index(after: hash)...])  // trap-safe: failable parse of a string
            rest = String(rest[..<hash])
        }
        var key: String?
        if let at = rest.firstIndex(of: "@") {
            key = String(rest[rest.index(after: at)...])
            rest = String(rest[..<at])
        }
        return rest.isEmpty ? nil : Arm(point: rest, campaignKey: key, count: count, objc: objc)
    }

    static func isArmed(_ point: String, campaignKey: String?) -> Bool {
        index(point, campaignKey) != nil
    }

    /// Uses up one firing of `point`; nil when nothing armed matches.
    static func consume(_ point: String, campaignKey: String?) -> Arm? {
        guard let i = index(point, campaignKey) else { return nil }
        let arm = arms[i]
        if let count = arm.count { arms[i].count = count - 1 }
        return arm
    }

    private static func index(_ point: String, _ campaignKey: String?) -> Int? {
        arms.firstIndex {
            $0.point == point && ($0.campaignKey == nil || $0.campaignKey == campaignKey)
                && ($0.count ?? 1) > 0
        }
    }

    /// The error of a consumed arm: a Swift error, or the `NSException` an
    /// `:objc` arm raises in a leaf call.
    static func error(for arm: Arm) -> any Error {
        guard arm.objc else { return DigiaInjectedFault() }
        let raised = ObjCGuard.run {
            NSException(name: .init("DigiaInjectedFault"), reason: nil, userInfo: nil).raise()
        }
        return raised ?? DigiaInjectedFault()
    }
}
#endif
