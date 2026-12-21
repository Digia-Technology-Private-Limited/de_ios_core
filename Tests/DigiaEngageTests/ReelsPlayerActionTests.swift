import Testing

@testable import DigiaEngage

/// How a reel's overlay and chrome clicks reach the player (reels plan I6; port of the Android `ReelsVideoPageTest` cases
/// "an overlay dismiss closes the player", "an overlay next moves on and leaves the player open", and the close path):
/// the hook sees the click before its actions run, `dismiss` closes once, `next` and `previous` move the session, and
/// anything else leaves the player open.
@MainActor
@Suite("Reels player actions", .tags(.unit, .actions))
struct ReelsPlayerActionTests {
    private final class Log {
        var dismissals: [DismissReason] = []
        var hooks: [Int] = []
        var order: [String] = []
    }

    private func model(_ log: Log, count: Int = 3, start: Int = 0) -> ReelsPlayerModel {
        var host = ReelsPlayerHost()
        host.onDismiss = { log.dismissals.append($0) }
        host.onAction = { page, _ in
            log.hooks.append(page)
            log.order.append("hook")
        }
        host.runActions = { actions, executor, _, _ in
            log.order.append("run")
            for action in actions { _ = executor.execute(action) }
        }
        let reels = (0 ..< count).map {
            Reel(id: "r\($0)", videoUrl: "https://cdn.test/\($0).mp4", posterUrl: nil, overlay: nil)
        }
        return ReelsPlayerModel(reels: reels, startIndex: start, config: ReelsPlayerConfig(), lowClass: false, host: host)
    }

    private func request(_ actions: [EngageAction]) -> CampaignCanvasActionRequest {
        CampaignCanvasActionRequest(actions: actions, elementId: "e")
    }

    // Fails if the hook sees a click after its actions ran (an analytics click would then follow a close), or not at all.
    @Test("the click hook sees every click before its actions run")
    func hookFirst() {
        let log = Log()
        let model = model(log)
        model.runPageAction(0, request([.next]), fromChrome: false)
        #expect(log.order == ["hook", "run"])
        #expect(log.hooks == [0])
    }

    // Fails if an overlay's dismiss stops closing the player, is reported as the person's close (it is a call to action
    // taken), or if the chrome's own close is reported as one; or closes twice.
    @Test("dismiss closes the player once, as a call to action from an overlay and as a close from the chrome")
    func dismiss() {
        let overlay = Log()
        let fromOverlay = model(overlay)
        fromOverlay.runPageAction(0, request([.dismiss]), fromChrome: false)
        fromOverlay.runPageAction(0, request([.dismiss]), fromChrome: false)
        fromOverlay.close(.backGesture)
        #expect(overlay.dismissals == [.ctaAction], "once, whoever asks next")

        let chrome = Log()
        let fromChrome = model(chrome)
        fromChrome.runPageAction(0, request([.dismiss]), fromChrome: true)
        #expect(chrome.dismissals == [.userClose])
    }

    // Fails if next or previous stop moving the session, do not clamp at the ends, or close the player.
    @Test("next and previous ask the session to move one reel and leave the player open")
    func nextAndPrevious() {
        let log = Log()
        let model = model(log, count: 3, start: 1)
        model.runPageAction(1, request([.next]), fromChrome: false)
        #expect(model.session.moveRequest == 2)
        model.session.moveTaken()
        model.session.settle(2)
        model.runPageAction(2, request([.next]), fromChrome: false)
        #expect(model.session.moveRequest == nil, "nothing after the last reel")
        model.runPageAction(2, request([.previous]), fromChrome: false)
        #expect(model.session.moveRequest == 1)
        #expect(log.dismissals.isEmpty)
    }

    // Fails if a link or a share closes the player (PRD §5: they leave it open).
    @Test("an action that is not the player's own leaves it open")
    func othersLeaveItOpen() {
        let log = Log()
        let model = model(log)
        model.runPageAction(0, request([.openUrl("https://a.test")]), fromChrome: false)
        #expect(log.dismissals.isEmpty)
        #expect(model.session.moveRequest == nil)
    }
}
