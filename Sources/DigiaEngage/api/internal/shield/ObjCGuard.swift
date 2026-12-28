import Foundation

#if canImport(DigiaEngageObjC)
internal import DigiaEngageObjC
#endif

/// Swift face of the `DigiaTry` trampoline. Wrap one leaf Objective-C call only:
/// unwinding an exception through Swift logic leaves it in an undefined state.
enum ObjCGuard {
    /// Nil when `body` completed; the failure when it raised. Under SwiftPM and
    /// xcodegen the shim is the `DigiaEngageObjC` module; in the CocoaPods
    /// source build it compiles into this target.
    static func run(_ body: () -> Void) -> ObjCExceptionFailure? {
        var caught: NSException?
        guard !DigiaTry(body, &caught), let exception = caught else { return nil }
        return ObjCExceptionFailure(
            name: exception.name.rawValue,
            frames: ShieldFrames.sdkSymbols(from: exception.callStackSymbols))
    }
}
