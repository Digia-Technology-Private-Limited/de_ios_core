import Foundation

#if canImport(DigiaEngageObjC)
internal import DigiaEngageObjC
#endif

/// Swift face of the `DigiaTry` ObjC trampoline (`Sources/DigiaEngageObjC`).
///
/// Every `JSONSerialization` site the audit found is pre-guarded with
/// `isValidJSONObject`, so no *known* site needs this today. It exists for the
/// calls that cannot be pre-validated: core calling into CEP plugin
/// implementations (they wrap the CleverTap/WebEngage/MoEngage ObjC SDKs) and
/// any UIKit/Foundation leaf call that can raise `NSException`.
///
/// Rules (unwinding an ObjC exception through Swift frames leaves Swift in an
/// undefined state, so only this shape is defensible):
/// - Wrap only *leaf* calls — one Foundation/UIKit/ObjC call, no Swift logic
///   around it. Never wrap a large Swift closure.
/// - Only the exception *name* leaves the trampoline (a framework constant);
///   the reason and `userInfo` can embed server or host strings and are
///   dropped at the boundary.
enum ObjCGuard {
    /// Runs `body`; `completed == false` (plus the exception name) when a leaf
    /// ObjC call inside it raised. `frames` is the caught exception's own
    /// stack reduced to SDK symbol names (no addresses/args/reason), capped
    /// at ``ShieldFrames/maxFrames`` — `nil` exception and empty frames when
    /// the body completes. Under SPM the shim is the `DigiaEngageObjC`
    /// module (imported above); in same-target builds (CocoaPods source,
    /// xcodegen) it compiles into `DigiaEngage` itself and the symbol is
    /// visible without an import. A build with neither fails loudly here,
    /// which is intended: silently running the body would drop the catch.
    static func run(_ body: () -> Void) -> (completed: Bool, exception: String?, frames: [String]) {
        var caught: NSException?
        let completed = DigiaTry(body, &caught)
        guard !completed, let exception = caught else {
            return (true, nil, [])
        }
        return (false, exception.name.rawValue, ShieldFrames.sdkSymbols(from: exception.callStackSymbols))
    }
}
