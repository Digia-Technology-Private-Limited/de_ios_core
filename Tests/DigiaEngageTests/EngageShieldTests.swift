import Foundation
import Testing
@testable import DigiaEngage

///Distinctive error so the "no message text" assertion is meaningful.
private struct TestShieldError: Error {
    let message: String
}

/// The EngageShield contract (production lines: `EngageShield.run`'s
/// `catch is CancellationError` clause and its `report` call, plus
/// `runAsync`/`runCleanup`/`runPluginCall`'s identical clauses).
///
/// Break-once validation: commenting out the `catch is CancellationError`
/// clause makes `cancellationIsNotReported` fail (the hook fires); restoring
/// it makes the suite pass again.
@Suite("EngageShield boundaries")
@MainActor
struct EngageShieldTests {
    /// Hook-call recorder. A class (not `inout`) because the hook fires while
    /// the recording call is still on the stack — an `inout` borrow would
    /// trap on exclusive access.
    final class Recorder {
        var items: [(ShieldSource, String)] = []
    }

    private func withHook(
        _ body: (Recorder) -> Void
    ) -> [(ShieldSource, String)] {
        let recorder = Recorder()
        let previous = EngageShield.onFailure
        EngageShield.onFailure = { source, error, _ in
            recorder.items.append((source, ShieldErrorName.of(error)))
        }
        defer { EngageShield.onFailure = previous }
        body(recorder)
        return recorder.items
    }

    // Production line: `run`'s `report` call on the generic-catch path.
    @Test("throw runs the fallback and reports once with the source and type name only")
    func throwReportsFallback() {
        let seen = withHook { _ in
            let value = EngageShield.run(.route, fallback: { 7 }) { () -> Int in
                throw TestShieldError(message: "s3cr3t-server-text")
            }
            #expect(value == 7)
        }
        #expect(seen.count == 1)
        #expect(seen[0].0 == .route)
        // The type name, never the message: the message never leaves the throw site.
        #expect(seen[0].1 == "TestShieldError")
        #expect(!seen[0].1.contains("s3cr3t"))
    }

    // Production line: `run`'s `catch is CancellationError` clause.
    @Test("CancellationError runs the fallback but is never reported")
    func cancellationIsNotReported() {
        var fallbackRan = false
        let seen = withHook { _ in
            let value = EngageShield.run(.task, fallback: { fallbackRan = true; return 3 }) { () -> Int in
                throw CancellationError()
            }
            #expect(value == 3)
        }
        #expect(fallbackRan)
        #expect(seen.isEmpty)
    }

    @Test("success returns the value, skips the fallback, and reports nothing")
    func successSkipsFallback() {
        var fallbackRan = false
        let seen = withHook { _ in
            let value = EngageShield.run(.publicAPI, fallback: { fallbackRan = true; return 1 }) { 2 }
            #expect(value == 2)
        }
        #expect(!fallbackRan)
        #expect(seen.isEmpty)
    }

    @Test("direct report drops CancellationError but forwards other errors")
    func directReportSemantics() {
        let cancelled = withHook { _ in
            EngageShield.report(.task, CancellationError())
        }
        #expect(cancelled.isEmpty)
        let thrown = withHook { _ in
            EngageShield.report(.route, TestShieldError(message: "z"))
        }
        #expect(thrown.count == 1)
        #expect(thrown[0].1 == "TestShieldError")
    }

    @Test("runCleanup reports a throw and stays silent on cancellation")
    func runCleanupSemantics() {
        let thrown = withHook { _ in
            EngageShield.runCleanup(.surface) { throw TestShieldError(message: "x") }
        }
        #expect(thrown.count == 1)
        #expect(thrown[0].0 == .surface)
        let cancelled = withHook { _ in
            EngageShield.runCleanup(.surface) { throw CancellationError() }
        }
        #expect(cancelled.isEmpty)
    }

    @Test("runAsync mirrors run for throw, cancellation, and success")
    func runAsyncSemantics() async {
        var seen: [(ShieldSource, String)] = []
        let previous = EngageShield.onFailure
        EngageShield.onFailure = { source, error, _ in
            seen.append((source, ShieldErrorName.of(error)))
        }
        defer { EngageShield.onFailure = previous }
        let thrownValue = await EngageShield.runAsync(.delegate, fallback: { 9 }) { () -> Int in
            throw TestShieldError(message: "y")
        }
        #expect(thrownValue == 9)
        #expect(seen.count == 1)
        #expect(seen[0].0 == .delegate)
        seen.removeAll()
        let cancelledValue = await EngageShield.runAsync(.delegate, fallback: { 9 }) { () -> Int in
            throw CancellationError()
        }
        #expect(cancelledValue == 9)
        #expect(seen.isEmpty)
    }

    // Production line: `EngageShield.runPluginCall`'s report of a caught raise.
    // A fake plugin whose `attach` raises NSException, invoked exactly the way
    // production invokes plugin callbacks. The host is never touched: `attach`
    // raises before reading it, so passing the shared instance mutates nothing
    // (no `register()`). If the trampoline failed, the test process would abort
    // instead of failing — survival plus the hook firing is the signal.
    @Test("a plugin callback that raises NSException is reported, not fatal")
    func pluginRaiseIsReported() {
        final class RaisingPlugin: DigiaCEPPlugin {
            let id = "test-raising-plugin"
            func attach(host _: DigiaCEPHost) {
                NSException(
                    name: NSExceptionName("TestShieldPluginRaise"),
                    reason: "s3cr3t-plugin-text",
                    userInfo: nil
                ).raise()
            }
            func detach() {}
        }
        let plugin = RaisingPlugin()
        let seen = withHook { _ in
            EngageShield.runPluginCall { plugin.attach(host: SDKInstance.shared) }
        }
        #expect(seen.count == 1)
        #expect(seen[0].0 == .cepCallback)
        #expect(seen[0].1 == "NSException.TestShieldPluginRaise")
        #expect(!seen[0].1.contains("s3cr3t"))
    }

    // Production line: `EngageShield.report`'s pass-through of `campaign` to
    // the hook. Break-once validation: dropping the `campaign:` argument at
    // the `onFailure?` call makes `reportForwardsCampaignHint` fail (the hook
    // sees nil); restoring it makes the suite pass again.
    @Test("report forwards the campaign hint to the hook")
    func reportForwardsCampaignHint() {
        final class Box { var campaign: String? = "unset" }
        let box = Box()
        let previous = EngageShield.onFailure
        EngageShield.onFailure = { _, _, campaign in box.campaign = campaign }
        defer { EngageShield.onFailure = previous }
        EngageShield.report(.route, TestShieldError(message: "z"), campaign: "cep-9")
        #expect(box.campaign == "cep-9")
        EngageShield.report(.route, TestShieldError(message: "z"))
        #expect(box.campaign == nil)
    }
}
