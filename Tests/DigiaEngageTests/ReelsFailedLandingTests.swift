import Testing

@testable import DigiaEngage

/// D29 wiring: what the player model and an image page's load tell the showing's numbers about a failed reel. Only a FINAL failure
/// the person landed on is reported; each test names the production line whose change fails it.
@MainActor
@Suite("Reels failed landing", .tags(.unit))
struct ReelsFailedLandingTests {
    private final class Recorder: ReelsPlayerObserver {
        var failedLanded: [Int] = []
        func onFailedLanded(_ page: Int) { failedLanded.append(page) }
    }

    private func model(start: Int, recorder: Recorder) -> ReelsPlayerModel {
        let reels = (0..<3).map { Reel(id: "r\($0)", videoUrl: "https://cdn.test/\($0).mp4", posterUrl: nil, overlay: nil) }
        var host = ReelsPlayerHost()
        host.observer = recorder
        let model = ReelsPlayerModel(reels: reels, startIndex: start, config: ReelsPlayerConfig(), lowClass: false, host: host)
        model.playerAppeared()
        return model
    }

    // Fails if the settled page's final failure is not reported (`onFailed` handler in ReelsPlayerModel.callbacks).
    @Test("the settled page failing for good is reported")
    func settledFailureIsReported() {
        let recorder = Recorder()
        let m = model(start: 1, recorder: recorder)
        m.callbacks(for: 1).onFailed(nil)
        #expect(recorder.failedLanded == [1])
    }

    // Fails if a neighbour's failure is reported when it fails (it must wait for the person to land on it), or if landing on it
    // later reports nothing (`reportFailedLanding` in `pagerSettled`).
    @Test("a neighbour failing off-screen is reported only once the person lands on it")
    func neighbourFailureWaitsForTheLanding() {
        let recorder = Recorder()
        let m = model(start: 0, recorder: recorder)
        m.callbacks(for: 1).onFailed(nil)
        #expect(recorder.failedLanded.isEmpty, "a neighbour that fails is not landed on")
        m.pagerSettled(1)
        #expect(recorder.failedLanded == [1])
    }

    // Fails if a landing on a healthy page reports a failure.
    @Test("landing on a page that did not fail reports nothing")
    func healthyLandingReportsNothing() {
        let recorder = Recorder()
        let m = model(start: 0, recorder: recorder)
        m.pagerSettled(2)
        #expect(recorder.failedLanded.isEmpty)
    }

    // Fails if an image's temporary transport failure is reported as final (`didFail` network branch must not reach
    // `failForGood`), or a final one / a link the session already knows is not.
    @Test("an image's network failure is not final; a 4xx and a known failure are")
    func imageFinality() {
        var heard: [String] = []
        let retrying = ReelsImageLoad()
        retrying.onFailedForGood = { heard.append($0) }
        retrying.didFail(kind: "network", url: "https://cdn.test/a.png")
        #expect(heard.isEmpty)
        #expect(retrying.failedKind == nil)

        let final = ReelsImageLoad()
        final.onFailedForGood = { heard.append($0) }
        final.didFail(kind: "http_4xx", url: "https://cdn.test/b.png", status: 404)
        #expect(heard == ["http_4xx"])

        let known = ReelsImageLoad(knownFailure: true)
        known.onFailedForGood = { heard.append($0) }
        known.reportKnownFailure()
        #expect(heard == ["http_4xx", "http_4xx"])
    }
}
