@testable import DigiaEngage
import Foundation
import UIKit
import WebKit

/// The gamification commands (`commands-gamification.yaml`). The iOS game runs a real `WKWebView` on the cached
/// skin (design §7.2 of `ai_docs/yaml/gamification-yaml-test-design.md`): the stub skin pushes every `__receive`
/// argument onto `window.__digiaLog`, which the driver reads back; skin messages go in through the real `digia`
/// script message handler. Mirrors the Android `handlers/Gamification.kt`.
let yamlGamificationHandlers: [String: YamlHandler] = [
    "mockSkin": mockSkin,
    "skinPage": skinPage,
    "skinSend": skinSend,
    "assertSkin": assertSkin,
    "assertGame": assertGame,
    "assertSkinCache": assertSkinCache,
    "seedSkinCache": seedSkinCache,
    "setGameDevice": setGameDevice,
    "emitMotionSample": emitMotionSample,
    "assertGameSensors": assertGameSensors,
    "assertGamePrewarm": assertGamePrewarm,
    "emitMemoryWarning": emitMemoryWarning,
    "openRewards": openRewards,
    "mockRewardsPage": mockRewardsPage,
    "rewardsPageSend": rewardsPageSend,
    "assertRewardsPage": assertRewardsPage,
]

/// The test's fake skin, made on first use (a gamification command or a game `mockApi` endpoint): only a
/// gamification test ever makes one, so no other test's code path changes.
@MainActor func yamlGame(_ world: YamlWorld) -> YamlGameSession {
    if let game = world.game { return game }
    let game = YamlGameSession(world: world)
    world.game = game
    return game
}

/// One gamification test's skin behaviour and what the driver has read back from the game web views.
@MainActor final class YamlGameSession {
    private weak var world: YamlWorld?

    /// `mockSkin ready`: nil auto (on the first `init`), a negative value never, else that many ms after the first
    /// `init` on the test clock.
    var readyDelayMs: Int64?

    /// Every game presentation seen, oldest first, with what its page logged. A torn-down page loses its log, so
    /// the last read is kept.
    private var views: [(game: GamePresentation, log: [[String: Any]], firstInitAt: TimeInterval?, readied: Bool)] = []

    /// `assertSkin since: lastCheck`: the message count at the previous `assertSkin`.
    var lastCheck = 0

    private var poller: Task<Void, Never>?

    /// `setGameDevice`: the facts so far (a profile resets them, every other key overrides).
    var deviceFacts: [String: Any]?

    /// The motion streams the SDK opened and closed, and what each motion source runs now (design §7.3).
    var motionStarted: [(sensor: String, hz: Double)] = []
    var motionStopped: [String] = []
    private var motionRunning: [(source: WeakMotionSource, running: [String: Double])] = []

    /// The haptic styles that reached the platform, in order.
    var hapticsPlayed: [String] = []

    /// `mockRewardsPage`: how the stub rewards page answers its load, and what the driver read back from it.
    var rewardsLoadMode = "auto"
    var rewardsReadyDelayMs: Int64?
    var rewardsLoads = 0
    var rewardsLoadedUrl: String?
    var rewardsLog: [[String: Any]] = []
    var rewardsLastCheck = 0
    private var rewardsInitAt: TimeInterval?
    private var rewardsReadied = false

    /// `mockSkin load`: auto, hold or fail.
    var skinLoadMode = "auto"

    /// The game's skin load (seam `GameWebCoordinator.skinLoadForTesting`): auto loads the file as the SDK would;
    /// hold reports nothing until a `skinPage` step; fail reports a main-frame load error, as `skinPage: error` does.
    private func loadSkin(_ view: WKWebView, _ file: URL, _ root: URL) {
        switch skinLoadMode {
        case "hold": return
        case "fail":
            DispatchQueue.main.async {
                (view.navigationDelegate as? GameWebCoordinator)?.webView(
                    view, didFailProvisionalNavigation: nil,
                    withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost))
            }
        default: view.loadFileURL(file, allowingReadAccessTo: root)
        }
    }

    /// Serves the stub page at the page URL (seam `RewardsPageViewController.pageLoadForTesting`).
    private func loadRewardsPage(_ view: WKWebView, _ url: URL) {
        rewardsLoads += 1
        rewardsLoadedUrl = url.absoluteString
        rewardsLog = []
        rewardsInitAt = nil
        rewardsReadied = false
        switch rewardsLoadMode {
        case "hold": return
        case "fail":
            let page = RewardsPageViewController.currentForTesting
            DispatchQueue.main.async {
                page?.webView(view, didFailProvisionalNavigation: nil,
                              withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost))
            }
        default:
            let stub = FixtureLoader.workspaceURL()
                .flatMap { try? String(contentsOf: $0.appendingPathComponent(YamlNetworkFake.defaultSkinPath), encoding: .utf8) }
            view.loadHTMLString(stub ?? "", baseURL: url)
        }
    }

    /// Reads the rewards page's log and answers its `init` with `ready` as `mockRewardsPage` says.
    private func pollRewards() async {
        guard let world, let page = RewardsPageViewController.currentForTesting else { return }
        let view = page.webViewForTesting
        let log = await Self.readLog(view)
        if log.count >= rewardsLog.count { rewardsLog = log }
        guard !rewardsReadied, rewardsLoadMode == "auto" else { return }
        if rewardsInitAt == nil, rewardsLog.contains(where: { $0["type"] as? String == "init" }) {
            rewardsInitAt = world.clock.nowSeconds
        }
        guard let initAt = rewardsInitAt else { return }
        if let delay = rewardsReadyDelayMs {
            if delay < 0 || world.clock.nowSeconds - initAt < Double(delay) / 1000 { return }
        }
        rewardsReadied = true
        await Self.post(view, #"{"type":"ready"}"#)
    }

    /// The open rewards page is still on its way to `ready` (auto), unless the test holds `getRewards`.
    private var rewardsBusy: Bool {
        guard let page = RewardsPageViewController.currentForTesting, page.state == .loading,
              rewardsLoadMode == "auto", rewardsReadyDelayMs == nil,
              world?.network.isHolding("gamificationGetRewards") != true
        else { return false }
        return true
    }

    var motionActive: [String] {
        motionRunning.filter { $0.source.value != nil }.flatMap { $0.running.keys.sorted() }
    }

    /// The live motion sources running [sensor].
    func motionSources(running sensor: String) -> [GameMotionSource] {
        motionRunning.compactMap { $0.running[sensor] != nil ? $0.source.value : nil }
    }

    private func motionChanged(_ source: GameMotionSource, _ running: [String: Double]) {
        let index = motionRunning.firstIndex { $0.source.value === source }
        let before = index.map { motionRunning[$0].running } ?? [:]
        for (sensor, hz) in running.sorted(by: { $0.key < $1.key }) where before[sensor] == nil {
            motionStarted.append((sensor, hz))
        }
        for sensor in before.keys.sorted() where running[sensor] == nil { motionStopped.append(sensor) }
        if let index { motionRunning[index].running = running } else {
            motionRunning.append((WeakMotionSource(source), running))
        }
    }

    init(world: YamlWorld) {
        self.world = world
        let clock = world.clock
        // The game's 15 s load, 5 s ready, 30 s skin `http` and 5 s device-facts timers count on the test clock.
        GameTimerSleep.forTesting = { try await clock.sleep(nanoseconds: $0) }
        GameTimerSleep.nowForTesting = { clock.nowSeconds }
        // The phone's motion hardware and haptic engine are fakes the driver reads (design §7.3).
        GameMotionSource.hardwareForTesting = { [weak self] source, running in self?.motionChanged(source, running) }
        GameHaptics.fireOverrideForTesting = { [weak self] style in self?.hapticsPlayed.append(style.rawValue) }
        RewardsPageViewController.pageLoadForTesting = { [weak self] view, url in self?.loadRewardsPage(view, url) }
        GameWebCoordinator.skinLoadForTesting = { [weak self] view, file, root in
            MainActor.assumeIsolated { self?.loadSkin(view, file, root) }
        }
        poller = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }

    /// Teardown: no game, timer seam or poller outlives the test.
    func end() {
        poller?.cancel()
        poller = nil
        GameTimerSleep.forTesting = nil
        GameTimerSleep.nowForTesting = nil
        GameAvailability.resetForTesting()
        GameMotionSource.hardwareForTesting = nil
        GameHaptics.fireOverrideForTesting = nil
        GameDeviceInfo.fakePhoneForTesting = nil
        SDKInstance.shared.gamificationSurface.isOsSupported = GamificationSurface(SDKInstance.shared).isOsSupported
        RewardsPageViewController.pageLoadForTesting = nil
        GameWebCoordinator.skinLoadForTesting = nil
        RewardsPageViewController.currentForTesting?.dismiss(animated: false)
        GamePresenter.dismiss(reason: "user")
        // `SDKInstance.resetForTesting` leaves the presenter's statics: the next test must not find this game busy.
        for game in [SDKInstance.shared.controller.activeGame, GamePresenter.loading].compactMap({ $0 }) {
            game.webCoordinator?.view.removeFromSuperview()
            game.webCoordinator?.teardown()
        }
        GamePresenter.loading = nil
        GamePresenter.pendingTestOpen = nil
        SDKInstance.shared.controller.dismissGame()
    }

    /// The game on screen, loading, or the last one seen.
    var newest: GamePresentation? {
        SDKInstance.shared.controller.activeGame ?? GamePresenter.loading ?? views.last?.game
    }

    /// Settle waits while a game is closing (it still owns the surface, so a new open would be `busy`) or its page is
    /// still loading: the web content process takes real time, and Android's fake page commits at once, so a test's
    /// next step (`background`, `advanceTime`) expects the commit already done.
    var isBusy: Bool {
        if rewardsBusy { return true }
        // A skin download writes its file off the main actor after the fake network answered: wait for the write,
        // unless the test holds the skin download on purpose.
        if SDKInstance.shared.gamification.hasPrefetchInFlightForTesting,
           world?.network.isHolding("skinBundle") != true { return true }
        // A game trigger asks for its grant off the main actor, so the fake network can look idle before the request
        // reaches it: wait while a gamification delivery is still pending, unless a game is loading (its own wait
        // above) or the test holds the grant, or a skin download the open waits for is already parked (the grant
        // came back; a hang rule armed before the grant request arrived is not enough).
        if GamePresenter.loading == nil, world?.network.isHolding("gamificationGrantChance") != true,
           world?.network.hasParked("skinBundle") != true, let world {
            let gameKeys = Set(world.campaigns.filter { $0["campaignType"] as? String == "gamification" }
                .compactMap { $0["campaignKey"] as? String })
            if world.cep.deliveries.contains(where: {
                gameKeys.contains($0.trigger.campaignKey) && $0.presentation.state == .pending
                    && $0.presentation.outcome.settledValue == nil
            }) { return true }
        }
        // A held skin load (`mockSkin load: hold`) has nothing to wait for until a `skinPage` step.
        if let loading = GamePresenter.loading, !loading.didFinish, skinLoadMode != "hold" {
            // The page still loading, or (auto ready) the skin's `ready` round trip still to come.
            if loading.webCoordinator?.view.isLoading == true || readyDelayMs == nil { return true }
        }
        return [SDKInstance.shared.controller.activeGame, GamePresenter.loading].contains { game in
            guard let game else { return false }
            return game.isClosing || game.didFinish
        }
    }

    /// Every message the SDK sent to any game page, in order.
    var sent: [[String: Any]] { views.flatMap(\.log) }

    /// Notes a new game, reads the newest page's log, and answers `init` with `ready` as `mockSkin` says.
    func poll() async {
        guard let world else { return }
        await pollRewards()
        if let live = SDKInstance.shared.controller.activeGame ?? GamePresenter.loading,
           !views.contains(where: { $0.game === live })
        {
            views.append((live, [], nil, false))
        }
        guard let index = views.indices.last,
              !views[index].game.didFinish,
              let view = views[index].game.webCoordinator?.view
        else { return }
        let game = views[index].game
        let log = await Self.readLog(view)
        // The game may have changed while the script ran.
        guard let at = views.firstIndex(where: { $0.game === game }) else { return }
        if log.count >= views[at].log.count { views[at].log = log }
        guard !views[at].readied else { return }
        if views[at].firstInitAt == nil, views[at].log.contains(where: { $0["type"] as? String == "init" }) {
            views[at].firstInitAt = world.clock.nowSeconds
        }
        guard let initAt = views[at].firstInitAt else { return }
        let delay = readyDelayMs
        if let delay, delay < 0 { return }
        if let delay, world.clock.nowSeconds - initAt < Double(delay) / 1000 { return }
        views[at].readied = true
        await Self.post(view, #"{"type":"ready","payload":{"bridgeVersion":2}}"#)
    }

    static func readLog(_ view: WKWebView) async -> [[String: Any]] {
        guard let text = try? await view.evaluateJavaScript("JSON.stringify(window.__digiaLog || [])") as? String,
              let items = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any]
        else { return [] }
        return items.compactMap { item in
            guard let json = item as? String else { return item as? [String: Any] }
            return (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        }
    }

    /// Posts `raw` as the skin's `window.webkit.messageHandlers.digia.postMessage(raw)`.
    static func post(_ view: WKWebView, _ raw: String) async {
        guard let data = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed]),
              let literal = String(data: data, encoding: .utf8)
        else { return }
        _ = try? await view.evaluateJavaScript("window.webkit.messageHandlers.digia.postMessage(\(literal)); 0")
    }

    // MARK: - The skin disk cache

    static var skinsDir: URL? {
        SkinFileCache.defaultCachesDirectory?.appendingPathComponent("digia-engage-skins")
    }

    static func clearSkinCache() {
        if let dir = skinsDir { try? FileManager.default.removeItem(at: dir) }
    }
}

// MARK: - mockSkin, skinPage, skinSend

@MainActor private func mockSkin(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let game = yamlGame(world)
    if let load = args["load"] as? String {
        guard ["auto", "hold", "fail"].contains(load) else {
            throw YamlTestFailure("mockSkin: bad load \"\(load)\"", expected: "auto, hold or fail", line: world.step.line)
        }
        game.skinLoadMode = load
    }
    if args["httpStatus"] != nil {
        throw YamlTestFailure("unsupported on ios: mockSkin httpStatus (the skin loads from a file, with no HTTP status)",
                              line: world.step.line)
    }
    // `available` is what iOS always has: a WKWebView init cannot fail, so the SDK has no unavailable path to reach.
    if let webView = args["webView"] as? String, webView != "available" {
        throw YamlTestFailure("unsupported on ios: mockSkin webView \(webView) (WKWebView creation cannot fail)",
                              line: world.step.line)
    }
    if args.keys.contains("ready") {
        switch args["ready"] {
        case let text as String where text == "auto": game.readyDelayMs = nil
        case let text as String where text == "never": game.readyDelayMs = -1
        case let ms as Int: game.readyDelayMs = Int64(ms)
        case let text as String:
            guard let ms = yamlDurationMs(text) else {
                throw YamlTestFailure("mockSkin: bad ready \"\(text)\"", expected: "auto, never or a duration like 2s",
                                      line: world.step.line)
            }
            game.readyDelayMs = ms
        default:
            throw YamlTestFailure("mockSkin: bad ready", expected: "auto, never or a duration like 2s",
                                  line: world.step.line)
        }
    }
}

private func yamlDurationMs(_ text: String) -> Int64? {
    let units: [(String, Int64)] = [("ms", 1), ("s", 1_000), ("m", 60_000), ("h", 3_600_000), ("d", 86_400_000)]
    for (unit, scale) in units where text.hasSuffix(unit) {
        if let n = Int64(text.dropLast(unit.count)) { return n * scale }
    }
    return nil
}

@MainActor private func newestView(_ world: YamlWorld, _ command: String) throws -> (GamePresentation, WKWebView) {
    guard let game = world.game?.newest, let view = game.webCoordinator?.view else {
        throw YamlTestFailure("\(command): no game web view exists", expected: "a game opened first",
                              line: world.step.line)
    }
    return (game, view)
}

/// Waits for the poller's next pass, so a message the page logged is read.
@MainActor private func settleGame(_ world: YamlWorld) async {
    await world.settle()
    await world.game?.poll()
    await world.settle()
}

@MainActor private func skinPage(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let event = args["event"] as? String ?? ""
    let (_, view) = try newestView(world, "skinPage")
    guard let coordinator = view.navigationDelegate as? GameWebCoordinator else {
        throw YamlTestFailure("skinPage: the game web view is torn down", line: world.step.line)
    }
    switch event {
    case "commit": coordinator.webView(view, didCommit: nil)
    case "finish": coordinator.webView(view, didFinish: nil)
    case "error":
        coordinator.webView(view, didFailProvisionalNavigation: nil,
                            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost))
    case "processGone": coordinator.webViewWebContentProcessDidTerminate(view)
    default:
        throw YamlTestFailure("skinPage: unknown event \"\(event)\"", expected: "commit, finish, error or processGone",
                              line: world.step.line)
    }
    try? await Task.sleep(nanoseconds: 20_000_000)
    await settleGame(world)
}

@MainActor private func skinSend(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let game = yamlGame(world)
    await settleGame(world)
    let (_, view) = try newestView(world, "skinSend")
    let raw: String
    var httpId: String?
    if let text = args["raw"] as? String {
        raw = text
    } else {
        guard let type = args["type"] as? String else {
            throw YamlTestFailure("skinSend: needs type or raw", expected: "skinSend: { type: ready } or { raw: ... }",
                                  line: world.step.line)
        }
        var message: [String: Any] = ["type": type]
        if let id = args["id"] as? String { message["id"] = id }
        var payload = try world.json(args["payload"]) as? [String: Any]
        if payload == nil, args["padTo"] != nil { payload = [:] }
        if let padTo = args["padTo"] as? Int, var padded = payload {
            let field = type == "storage" ? "value" : "message"
            padded[field] = ""
            message["payload"] = padded
            let size = (try? JSONSerialization.data(withJSONObject: message).count) ?? 0
            if padTo > size { padded[field] = String(repeating: "x", count: padTo - size) }
            payload = padded
        }
        if let payload { message["payload"] = payload }
        if type == "http" { httpId = args["id"] as? String }
        let data = try JSONSerialization.data(withJSONObject: message)
        raw = String(decoding: data, as: UTF8.self)
    }
    let before = game.sent.count
    await YamlGameSession.post(view, raw)
    // The handler hops to the main actor; a skin `http` call then crosses the fake network.
    try? await Task.sleep(nanoseconds: 30_000_000)
    await settleGame(world)
    if let httpId {
        // Settled when the skin got its answer, unless its endpoint is held or the game closed.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if game.sent.dropFirst(before).contains(where: { $0["id"] as? String == httpId }) { break }
            if GamePresenter.isBusy == false { break }
            if YamlNetworkFake.gameApiEndpoints.contains(where: { world.network.isHolding($0) }) { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
            await settleGame(world)
        }
    }
}

// MARK: - assertSkin, assertGame

@MainActor private func assertSkin(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let game = yamlGame(world)
    if let since = args["since"], since as? String != "lastCheck" {
        throw YamlTestFailure("assertSkin: unknown since \"\(since)\"", expected: "lastCheck", line: world.step.line)
    }
    let listArgs = args.filter { ["contains", "notContains", "inOrder", "exactly"].contains($0.key) }
    let from = game.lastCheck
    var all: [[String: Any]] = []
    var messages: [[String: Any]] = []
    // The page's script round trips land a little after the SDK acts: retry the list check for a while.
    let deadline = Date().addingTimeInterval(listArgs.isEmpty && args["count"] == nil ? 0 : 5)
    while true {
        await settleGame(world)
        all = game.sent
        messages = args["since"] != nil ? Array(all.dropFirst(min(from, all.count))) : all
        do {
            try await checkYamlList(world, "messages sent to the skin", messages, listArgs)
            try checkCount(world, messages, args["count"])
            break
        } catch {
            if Date() > deadline { game.lastCheck = all.count; throw error }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
    game.lastCheck = all.count
    if args["served"] != nil || args["loads"] != nil || args["loadedUrl"] != nil {
        let (presentation, view) = try newestView(world, "assertSkin")
        let html = (try? String(contentsOf: presentation.entryFile, encoding: .utf8)) ?? ""
        // iOS always loads the cached file; its CSP is the meta tag the cache wrote into it.
        let served: [String: Any] = [
            "source": "cache",
            "csp": html.contains("http-equiv=\"Content-Security-Policy\""),
        ]
        if let want = args["served"], !YamlMatch.matches(served, want) {
            throw YamlTestFailure("assertSkin served", expected: YamlMatch.json(want), actual: YamlMatch.json(served),
                                  line: world.step.line)
        }
        let loads = view.backForwardList.backList.count + (view.backForwardList.currentItem == nil ? 0 : 1)
        if let want = args["loads"] as? Int, want != loads {
            throw YamlTestFailure("assertSkin loads", expected: "\(want)", actual: "\(loads)", line: world.step.line)
        }
        if let want = args["loadedUrl"] as? String, want != presentation.entryFile.absoluteString {
            throw YamlTestFailure("assertSkin loadedUrl", expected: want, actual: presentation.entryFile.absoluteString,
                                  line: world.step.line)
        }
    }
}

/// `count: { match, equals }` over [messages].
@MainActor func checkCount(_ world: YamlWorld, _ messages: [[String: Any]], _ count: Any?) throws {
    guard let count else { return }
    guard let map = count as? [String: Any], let want = map["equals"] as? Int, let match = map["match"] else {
        throw YamlTestFailure("count needs match and equals", expected: "count: { match: {...}, equals: 1 }",
                              line: world.step.line)
    }
    let got = messages.filter { YamlMatch.matches($0, match) }.count
    if got != want {
        throw YamlTestFailure(
            "count: \(YamlMatch.json(match)) matched \(got) messages", expected: "\(want)",
            actual: "\(got) of \(messages.count) messages:\n" +
                messages.enumerated().map { "    \($0.offset + 1). \(YamlMatch.json($0.element))" }.joined(separator: "\n"),
            line: world.step.line)
    }
}

/// Whether any window of the app shows an element labelled `label`.
@MainActor func yamlAnyWindowHasLabel(_ label: String) -> Bool {
    let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    return windows.contains { window in
        !window.isHidden && YamlWorld.find(in: window, where: { object in
            object.accessibilityLabel == label && !object.accessibilityFrame.isEmpty
        }) != nil
    }
}

@MainActor private func assertGame(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    _ = yamlGame(world)
    func read() -> [String: Any] {
        let active = SDKInstance.shared.controller.activeGame
        let current = active ?? GamePresenter.loading
        let muteButton = yamlAnyWindowHasLabel("Unmute") ? "unmute" : yamlAnyWindowHasLabel("Mute") ? "mute" : "none"
        var have: [String: Any] = [
            "open": GamePresenter.isBusy,
            "shown": active.map { $0.isReady && !$0.isClosing && !$0.didFinish } ?? false,
            "spinner": yamlAnyWindowHasLabel("Loading"),
            "closeButton": yamlAnyWindowHasLabel("Close"),
            "muteButton": muteButton,
            "muted": current?.isMuted ?? false,
        ]
        if let chanceId = current?.request.chanceId { have["chanceId"] = chanceId }
        return have
    }
    // The open runs through the grant, the skin download and the page's round trips: wait for a while.
    let deadline = Date().addingTimeInterval(5)
    var have: [String: Any] = [:]
    while true {
        await settleGame(world)
        have = read()
        let snapshot = have
        let problems = args.filter { key, want in !YamlMatch.matches(snapshot[key], want) }
        if problems.isEmpty { return }
        if Date() > deadline {
            throw YamlTestFailure(
                "assertGame: " + problems.keys.sorted()
                    .map { "\($0): expected \(YamlMatch.json(args[$0])), got \(YamlMatch.json(snapshot[$0]))" }
                    .joined(separator: "; "),
                expected: YamlMatch.json(args), actual: YamlMatch.json(have), line: world.step.line)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
}

// MARK: - The skin disk cache

/// `<skinId>/<version>` to the cache's entry file.
@MainActor private func skinFile(_ world: YamlWorld, _ skin: String) throws -> URL {
    let parts = skin.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count >= 2, let version = Int(parts.last!), let dir = YamlGameSession.skinsDir else {
        throw YamlTestFailure("bad skin \"\(skin)\"", expected: "<skinId>/<version>, like wheel/3", line: world.step.line)
    }
    let id = parts.dropLast().joined(separator: "/")
    return dir.appendingPathComponent(SkinFileCache.directoryName(skinId: id, version: version))
        .appendingPathComponent(SkinFileCache.fileName)
}

@MainActor private func assertSkinCache(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = yamlGame(world)
    await settleGame(world)
    let fm = FileManager.default
    func size(_ url: URL) -> Int? {
        (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
    }
    var problems: [String] = []
    if let skin = args["skin"] as? String {
        let file = try skinFile(world, skin)
        let got = size(file)
        if let want = args["present"] as? Bool, (got != nil) != want {
            problems.append("\(skin) present: expected \(want), got \(got != nil)")
        }
        if args.keys.contains("bytes"), !YamlMatch.matches(got, args["bytes"]) {
            problems.append("\(skin) bytes: expected \(YamlMatch.json(args["bytes"])), got \(got.map(String.init) ?? "null")")
        }
    }
    var entries: [URL] = []
    if let dir = YamlGameSession.skinsDir, let walk = fm.enumerator(at: dir, includingPropertiesForKeys: nil) {
        for case let url as URL in walk where url.lastPathComponent == SkinFileCache.fileName { entries.append(url) }
    }
    if args.keys.contains("files"), !YamlMatch.matches(entries.count, args["files"]) {
        problems.append("files: expected \(YamlMatch.json(args["files"])), got \(entries.count)")
    }
    if args.keys.contains("totalBytes") {
        let total = entries.compactMap(size).reduce(0, +)
        if !YamlMatch.matches(total, args["totalBytes"]) {
            problems.append("totalBytes: expected \(YamlMatch.json(args["totalBytes"])), got \(total)")
        }
    }
    if !problems.isEmpty {
        throw YamlTestFailure(
            "assertSkinCache: " + problems.joined(separator: "; "),
            actual: entries.map { "\($0.path) (\(size($0) ?? 0) bytes)" }.joined(separator: ", "),
            line: world.step.line)
    }
}

@MainActor private func seedSkinCache(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = yamlGame(world)
    var files: [(file: URL, bytes: Int, idleDays: Int)] = []
    for item in args["files"] as? [Any] ?? [] {
        guard let map = item as? [String: Any], let skin = map["skin"] as? String else {
            throw YamlTestFailure("seedSkinCache: an item needs skin", expected: "{ skin: wheel/3, bytes: 1000 }",
                                  line: world.step.line)
        }
        files.append((try skinFile(world, skin), map["bytes"] as? Int ?? 1_000, map["idleDays"] as? Int ?? 0))
    }
    let clear = args["clear"] as? Bool == true
    let write: @MainActor () async -> Void = {
        let fm = FileManager.default
        if clear { YamlGameSession.clearSkinCache() }
        for (file, bytes, idleDays) in files {
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: file.path, contents: nil)
            // Sparse: the cache reads only sizes and times, never these bytes.
            if let handle = try? FileHandle(forWritingTo: file) {
                try? handle.truncate(atOffset: UInt64(bytes))
                try? handle.close()
            }
            try? fm.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-Double(idleDays) * 86_400)], ofItemAtPath: file.path)
        }
    }
    // Before launchApp the files are what earlier sessions left: written by the launch, after its clearState wipe.
    if world.launched { await write() } else { world.preLaunch.append(write) }
}

final class WeakMotionSource {
    weak var value: GameMotionSource?
    init(_ value: GameMotionSource) { self.value = value }
}

// MARK: - Device, sensors, prewarm

/// The `setGameDevice` profiles (`commands-gamification.yaml`). iOS reads only what `UIDevice` / `ProcessInfo`
/// report: `lowMemory`, `lowRamDevice` (iOS derives it from RAM), `memoryClassMb`, `soundOn` (iOS has no mute-switch
/// API) and `haptics` (iOS has no readable haptics setting; `hapticsAllowed` is `!reducedMotion`) are accepted and have
/// no iOS fact to pin.
private let gameDeviceProfiles: [String: [String: Any]] = {
    let flagship: [String: Any] = [
        "ramMb": 12288, "availableRamMb": 6144, "lowMemory": false, "lowRamDevice": false, "memoryClassMb": 512,
        "cores": 8, "batteryPercent": 90, "charging": false, "powerSave": false, "thermal": "nominal",
        "reducedMotion": false, "haptics": true, "soundOn": true, "sensors": [String](),
    ]
    return [
        "flagship": flagship,
        "mid": flagship.merging(["ramMb": 3072, "availableRamMb": 1536, "memoryClassMb": 192]) { $1 },
        "low": flagship.merging([
            "ramMb": 1536, "availableRamMb": 768, "memoryClassMb": 96, "cores": 4, "lowRamDevice": true,
        ]) { $1 },
    ]
}()

private let gameThermal: [String: ProcessInfo.ThermalState] = [
    "nominal": .nominal, "fair": .fair, "serious": .serious, "critical": .critical,
]

@MainActor private func setGameDevice(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let game = yamlGame(world)
    var facts = game.deviceFacts ?? gameDeviceProfiles["flagship"]!
    if let profile = args["profile"] as? String {
        guard let base = gameDeviceProfiles[profile] else {
            throw YamlTestFailure("setGameDevice: unknown profile \"\(profile)\"", expected: "flagship, mid or low",
                                  line: world.step.line)
        }
        facts = base
    }
    for (key, value) in args where key != "profile" { facts[key] = value }
    guard let thermal = gameThermal[facts["thermal"] as? String ?? ""] else {
        throw YamlTestFailure("setGameDevice: unknown thermal \"\(facts["thermal"] ?? "")\"",
                              expected: "nominal, fair, serious or critical", line: world.step.line)
    }
    let sensors = facts["sensors"] as? [String] ?? []
    for sensor in sensors where !GameMotionSource.allSensorNames.contains(sensor) {
        throw YamlTestFailure("setGameDevice: unknown sensor \"\(sensor)\"",
                              expected: GameMotionSource.orderedSensorNames.joined(separator: ", "), line: world.step.line)
    }
    game.deviceFacts = facts
    // The OS floor the surface checks before any grant (`GamificationSurface.isOsSupported`, a test seam): pinned
    // false while the facts say so, else the real floor. The surface outlives `resetForTesting`, so `end` restores it.
    let realFloor = GamificationSurface(SDKInstance.shared).isOsSupported
    SDKInstance.shared.gamificationSurface.isOsSupported = { [weak game] in
        (game?.deviceFacts?["osSupported"] as? Bool ?? true) && realFloor()
    }
    GameDeviceInfo.fakePhoneForTesting = GameDeviceInfo.FakePhone(
        ramMb: facts["ramMb"] as? Int ?? 0,
        availableRamMb: facts["availableRamMb"] as? Int,
        cores: facts["cores"] as? Int ?? 0,
        batteryPercent: facts["batteryPercent"] as? Int,
        charging: facts["charging"] as? Bool,
        powerSave: facts["powerSave"] as? Bool ?? false,
        thermal: thermal,
        reducedMotion: facts["reducedMotion"] as? Bool ?? false,
        sensors: sensors)
}

/// A gamification test that never calls `setGameDevice` runs on the flagship phone, as on every stack: without a fake
/// phone the SDK reads the simulator, whose Reduce Motion switch would decide haptics and the tier. Called at launchApp.
@MainActor func pinDefaultGamePhone(_ world: YamlWorld) async throws {
    guard world.yamlDir.lastPathComponent == "gamification", yamlGame(world).deviceFacts == nil else { return }
    try await setGameDevice(world, ["profile": "flagship"])
}

@MainActor private func emitMotionSample(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let game = yamlGame(world)
    let sensor = args["sensor"] as? String ?? ""
    guard GameMotionSource.allSensorNames.contains(sensor) else {
        throw YamlTestFailure("emitMotionSample: unknown sensor \"\(sensor)\"",
                              expected: GameMotionSource.orderedSensorNames.joined(separator: ", "), line: world.step.line)
    }
    func number(_ key: String) -> Double { (args[key] as? Double) ?? (args[key] as? Int).map(Double.init) ?? 0 }
    // Reaches only a source running this sensor: none while unsubscribed or in the background.
    for source in game.motionSources(running: sensor) {
        source.emitForTesting(sensor: sensor, x: number("x"), y: number("y"), z: number("z"))
    }
    try? await Task.sleep(nanoseconds: 20_000_000)
    await settleGame(world)
}

@MainActor private func assertGameSensors(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let game = yamlGame(world)
    await settleGame(world)
    let have: [String: Any] = [
        "haptics": ["played": game.hapticsPlayed, "count": game.hapticsPlayed.count],
        "motion": [
            "started": game.motionStarted.map { start -> [String: Any] in
                let hz: Any = start.hz == start.hz.rounded() ? Int(start.hz) : start.hz
                return ["sensor": start.sensor, "hz": hz]
            },
            "stopped": game.motionStopped,
            "active": game.motionActive,
        ],
    ]
    if !YamlMatch.matches(have, args) {
        throw YamlTestFailure("assertGameSensors", expected: YamlMatch.json(args), actual: YamlMatch.json(have),
                              line: world.step.line)
    }
}

@MainActor private func assertGamePrewarm(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    _ = yamlGame(world)
    let key = args["campaignKey"] as? String ?? ""
    let want = args["kind"] as? String ?? ""
    // The engine is built and a game warmed off the next main-actor turns: wait for a while.
    let deadline = Date().addingTimeInterval(5)
    var got = ""
    while true {
        await settleGame(world)
        got = GamePrewarmer.warmKind(campaignKey: key)
        if got == want { return }
        if Date() > deadline { break }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    throw YamlTestFailure("assertGamePrewarm: \(key)", expected: want, actual: got, line: world.step.line)
}

@MainActor private func emitMemoryWarning(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    await settleGame(world)
}

// MARK: - The rewards page

@MainActor private func openRewards(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    _ = yamlGame(world)
    Digia.openRewards()
    // The page is presented after getRewards resolves its URL.
    try? await world.waitUntil("the rewards page", timeout: 5) {
        RewardsPageViewController.currentForTesting != nil || world.network.isHolding("gamificationGetRewards")
    }
    await settleGame(world)
}

@MainActor private func mockRewardsPage(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let game = yamlGame(world)
    if let load = args["load"] as? String {
        guard ["auto", "hold", "fail"].contains(load) else {
            throw YamlTestFailure("mockRewardsPage: unknown load \"\(load)\"", expected: "auto, hold or fail",
                                  line: world.step.line)
        }
        game.rewardsLoadMode = load
    }
    if args["httpStatus"] != nil || args["webView"] != nil {
        throw YamlTestFailure("unsupported on ios: mockRewardsPage httpStatus / webView need an SDK seam",
                              line: world.step.line)
    }
    if args.keys.contains("ready") {
        switch args["ready"] {
        case let text as String where text == "auto": game.rewardsReadyDelayMs = nil
        case let text as String where text == "never": game.rewardsReadyDelayMs = -1
        case let ms as Int: game.rewardsReadyDelayMs = Int64(ms)
        case let text as String:
            guard let ms = yamlDurationMs(text) else {
                throw YamlTestFailure("mockRewardsPage: bad ready \"\(text)\"",
                                      expected: "auto, never or a duration like 2s", line: world.step.line)
            }
            game.rewardsReadyDelayMs = ms
        default:
            throw YamlTestFailure("mockRewardsPage: bad ready", expected: "auto, never or a duration like 2s",
                                  line: world.step.line)
        }
    }
}

@MainActor private func rewardsPageSend(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    _ = yamlGame(world)
    guard let page = RewardsPageViewController.currentForTesting else {
        throw YamlTestFailure("rewardsPageSend: the rewards page is not open", expected: "openRewards first",
                              line: world.step.line)
    }
    let raw: String
    if let text = args["raw"] as? String {
        raw = text
    } else {
        var message: [String: Any] = ["type": args["type"] as? String ?? ""]
        if let payload = try world.json(args["payload"]) { message["payload"] = payload }
        raw = String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self)
    }
    await YamlGameSession.post(page.webViewForTesting, raw)
    try? await Task.sleep(nanoseconds: 30_000_000)
    await settleGame(world)
}

@MainActor private func assertRewardsPage(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let game = yamlGame(world)
    if let received = args["received"] as? [String: Any], let since = received["since"],
       since as? String != "lastCheck" {
        throw YamlTestFailure("assertRewardsPage: unknown since \"\(since)\"", expected: "lastCheck",
                              line: world.step.line)
    }
    let from = game.rewardsLastCheck
    func read() -> [String: Any] {
        let page = RewardsPageViewController.currentForTesting
        let open = page.map { $0.view.window != nil && !$0.isBeingDismissed } ?? false
        var have: [String: Any] = ["open": open, "loads": game.rewardsLoads]
        have["state"] = open ? "\(page!.state)" : "closed"
        if let url = game.rewardsLoadedUrl { have["loadedUrl"] = url }
        return have
    }
    var plain = args.filter { $0.key != "received" }
    // `default`: the SDK's own default rewards page for the environment it booted with.
    if plain["loadedUrl"] as? String == "default" {
        plain["loadedUrl"] = RewardsPageURL.resolve(
            pageUrl: nil, environment: SDKInstance.shared.config?.environment ?? .production).absoluteString
    }
    let deadline = Date().addingTimeInterval(5)
    while true {
        await settleGame(world)
        let have = read()
        var failure: Error?
        let problems = plain.filter { key, want in !YamlMatch.matches(have[key], want) }
        if !problems.isEmpty {
            failure = YamlTestFailure(
                "assertRewardsPage: " + problems.keys.sorted()
                    .map { "\($0): expected \(YamlMatch.json(plain[$0])), got \(YamlMatch.json(have[$0]))" }
                    .joined(separator: "; "),
                expected: YamlMatch.json(plain), actual: YamlMatch.json(have), line: world.step.line)
        } else if let received = args["received"] as? [String: Any] {
            let all = game.rewardsLog
            let messages = received["since"] != nil ? Array(all.dropFirst(min(from, all.count))) : all
            do {
                try await checkYamlList(world, "messages sent to the rewards page", messages,
                                        received.filter { ["contains", "notContains", "inOrder", "exactly"].contains($0.key) })
                try checkCount(world, messages, received["count"])
            } catch {
                failure = error
            }
        }
        guard let failure else { break }
        if Date() > deadline { game.rewardsLastCheck = game.rewardsLog.count; throw failure }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    game.rewardsLastCheck = game.rewardsLog.count
}
