import Foundation
import Testing
@testable import DigiaEngage

/// The ObjC trampoline contract (production line: `ObjCGuard.run`'s `DigiaTry`
/// call). A raise that escaped it would abort the test process, so returning
/// with the exception name is the behaviour under test. Only the name crosses
/// the boundary, never the reason.
@Suite("DigiaTry trampoline")
struct DigiaTryTests {
    @Test("a raised NSException is caught and only its name is reported")
    func catchesRaisedNSException() {
        let raised = ObjCGuard.run {
            NSException(
                name: NSExceptionName("TestShieldException"), reason: "s3cr3t-reason-text", userInfo: nil
            ).raise()
        }
        #expect(raised?.name == "TestShieldException")
        #expect(raised?.frames.contains { $0.contains("s3cr3t") } == false)
    }

    @Test("a normal block completes with no exception")
    func normalBlockCompletes() {
        var ran = false
        #expect(ObjCGuard.run { ran = true } == nil)
        #expect(ran)
    }
}
