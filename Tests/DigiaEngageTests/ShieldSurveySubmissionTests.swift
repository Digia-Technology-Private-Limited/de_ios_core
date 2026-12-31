import Testing
@testable import DigiaEngage

@MainActor
@Suite("Survey submission encoding")
struct ShieldSurveySubmissionTests {
    // Production line: the `JSONSafe.data(body)` guard in `submit`. With a bare
    // `JSONSerialization` call the raised NSException ends the test process.
    @Test("a NaN or infinite answer is dropped, not fatal")
    func nonFiniteAnswer() {
        let storage = InMemoryLocalStorage()
        let queue = SubmissionQueue(
            storage: storage, networkClient: MockNetworkClient(),
            networkMonitor: FakeNetworkMonitor(online: false))
        for answer in [Double.nan, .infinity, -.infinity] {
            queue.submit(body: ["submissionKey": "s", "answers": [["value": answer]]], campaignKey: "k")
        }
        #expect(storage.backing.keys.isEmpty)
    }
}
