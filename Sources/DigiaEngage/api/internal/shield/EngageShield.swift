import Foundation

#if canImport(DigiaEngageObjC)
internal import DigiaEngageObjC
#endif

/// An `NSException` caught at a leaf Objective-C boundary.
///
/// Carries only the exception *name* (a framework constant such as
/// `NSInvalidArgumentException`) — never the reason or `userInfo`, which can
/// embed server or host strings. The default ``EngageShield/onFailure`` logs
/// this as `NSException.<name>` (the name *is* the exception's type name).
struct ObjCExceptionFailure: Error, Sendable {
    let name: String
}

/// How ``EngageShield`` names an error for the record: the Swift type name, or
/// `NSException.<name>` for a caught ObjC exception. Never message text.
enum ShieldErrorName {
    static func of(_ error: any Error) -> String {
        if let failure = error as? ObjCExceptionFailure {
            return "NSException.\(failure.name)"
        }
        return String(describing: type(of: error))
    }
}

/// Entry-point taxonomy for shield reports. Stable string tokens — the
/// `rawValue` is what a record carries, never a message.
enum ShieldSource: String, Sendable {
    /// A `Digia.*` public API call from the host app or a wrapper SDK.
    case publicAPI
    /// Core calling into a CEP plugin implementation (CleverTap/WebEngage/
    /// MoEngage wrappers around ObjC SDKs whose leaf calls can raise).
    case cepCallback
    /// Delivery routing (`deliver`, `routeNow`, `triggerCampaign`, live-test).
    case route
    /// A campaign surface starting, showing, or dismissing.
    case surface
    /// An async `Task` body at the top of a chain.
    case task
    /// A framework delegate callback (`WKNavigationDelegate`, etc.).
    case delegate
    /// A `NotificationCenter` observer or Combine publisher handler.
    case observer
    /// A host-supplied closure invoked by the SDK (action handlers).
    case hostCallback
}

/// The iOS analogue of Android's `CrashShield.guard` — for the failures Swift
/// lets us catch. A Swift runtime trap (`!` on nil, an OOB subscript,
/// `Int(.infinity)`) is `brk #1` and uncatchable by design: traps are closed
/// by prevention (total parsers, ``DigiaSafe``, the trap lint), and this
/// boundary catches only `throws` plus leaf ObjC exceptions (via
/// ``ObjCGuard``).
///
/// Rules carried from Android: the fallback is lazy and itself non-throwing;
/// `CancellationError` is never reported (a cancelled `Task.sleep` is normal
/// teardown, not a failure); no message text is ever recorded, only the error
/// type name and the ``ShieldSource``.
///
/// Honest scope: most entry-point bodies cannot throw today, and the wrappers
/// below say so at each site. This boundary exists so a *future* `throws` is
/// caught in one place — and so Phase 3 has one hook where "report" lives.
///
/// All entry points funnel through the main actor (the SDK, the plugins and
/// the host-action handlers are all `@MainActor`), so the whole boundary is
/// `@MainActor` — which also keeps the closures' isolation honest.
@MainActor
enum EngageShield {
    /// Single hook for entry-point failures. Default: an error-level log line
    /// carrying only the source token and the error's type name. Phase 3 sets
    /// this hook to dismiss the implicated campaign.
    ///
    /// Set once at startup (or in tests); read from any thread.
    nonisolated(unsafe) static var onFailure: ((ShieldSource, any Error) -> Void)? = { source, error in
        log.e(
            "Shield caught entry-point failure",
            extras: ["source": source.rawValue, "error": ShieldErrorName.of(error)]
        )
    }

    /// Runs `body`; on a thrown Swift error, reports and returns `fallback()`.
    /// Never throws. `CancellationError` runs the fallback without reporting.
    @discardableResult
    static func run<T>(_ source: ShieldSource, fallback: () -> T, _ body: () throws -> T) -> T {
        do {
            return try body()
        } catch is CancellationError {
            return fallback()
        } catch {
            report(source, error)
            return fallback()
        }
    }

    /// Runs `body` even when the shield is otherwise disabled (there is no
    /// disable flag in Phase 2 — this matches the Android `guardCleanup`
    /// contract for when Phase 3 adds one). Reports but has no fallback.
    static func runCleanup(_ source: ShieldSource, _ body: () throws -> Void) {
        do {
            try body()
        } catch is CancellationError {
            // Cancelled teardown is not a failure.
        } catch {
            report(source, error)
        }
    }

    /// Async variant of ``run(_:fallback:_:)`` for `Task` bodies.
    @discardableResult
    static func runAsync<T>(
        _ source: ShieldSource, fallback: () -> T, _ body: () async throws -> T
    ) async -> T {
        do {
            return try await body()
        } catch is CancellationError {
            return fallback()
        } catch {
            report(source, error)
            return fallback()
        }
    }

    /// A core → plugin leaf call: plugin implementations wrap ObjC CEP SDKs,
    /// so the call crosses into code that can raise `NSException`. Runs it on
    /// the ``ObjCGuard`` trampoline and reports a raise via the hook. Swift
    /// `throw`s cannot cross these protocol methods (they are non-throwing by
    /// type), so only the ObjC path is guarded here.
    static func runPluginCall(_ body: () -> Void) {
        let outcome = ObjCGuard.run(body)
        if !outcome.completed {
            report(.cepCallback, ObjCExceptionFailure(name: outcome.exception ?? "NSException"))
        }
    }

    /// Reports an entry-point failure to the hook. `CancellationError` is
    /// silently ignored. Prefer ``run(_:fallback:_:)`` at new call sites; this
    /// is for boundaries that already own a `do/catch` (live-test routing,
    /// host action handlers), so the hook fires without restructuring them.
    static func report(_ source: ShieldSource, _ error: any Error) {
        if error is CancellationError { return }
        onFailure?(source, error)
    }
}

private let log = DigiaLogger()
