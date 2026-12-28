import Foundation
import Testing
@testable import DigiaEngage

/// The ObjC trampoline contract (production line: `ObjCGuard.run`'s `DigiaTry`
/// call in `Sources/DigiaEngageObjC/DigiaTry.m`).
///
/// Runs on the simulator: a raise that escaped the trampoline would abort the
/// test process (SIGABRT) instead of failing, so returning with
/// `completed == false` plus the exception name *is* the behaviour under test.
/// Only the exception name crosses the boundary — the reason never does.
///
/// Break-once validation: making `ObjCGuard.run` return `(true, nil)`
/// unconditionally makes `catchesRaisedNSException` fail (completed is true,
/// the name is nil); restoring the `DigiaTry` call makes it pass.
@Suite("DigiaTry trampoline")
struct DigiaTryTests {
    @Test("a raised NSException is caught and only its name is reported")
    func catchesRaisedNSException() {
        let outcome = ObjCGuard.run {
            NSException(
                name: NSExceptionName("TestShieldException"),
                reason: "s3cr3t-reason-text",
                userInfo: nil
            ).raise()
        }
        #expect(outcome.completed == false)
        #expect(outcome.exception == "TestShieldException")
    }

    @Test("a normal block completes with no exception")
    func normalBlockCompletes() {
        var ran = false
        let outcome = ObjCGuard.run { ran = true }
        #expect(outcome.completed == true)
        #expect(outcome.exception == nil)
        #expect(ran)
    }
}
