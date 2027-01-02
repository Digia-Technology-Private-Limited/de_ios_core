import AVFoundation
@testable import DigiaVideoEngine
import Foundation
import UIKit
@testable import DigiaEngage

/// The reels commands of the fragment `testkit/sdk-tests/commands-reels.yaml` (reels plan I10; the Android twin is
/// `handlers/Reels.kt`): what the full-screen player and the entries' previews show, a real drag on the seek bar, the
/// video loads of one link and the impressions of a campaign. They read the real views the SDK drew (the pager's scroll
/// position, the accessibility elements of the settled page) and the pool's real players; the players are the harness's
/// fakes, which keep a frozen playhead and answer play, pause, seek and mute like a real one.
let yamlReelsHandlers: [String: YamlHandler] = [
    "assertReelsPlayer": assertReelsPlayer,
    "assertReelsPreview": assertReelsPreview,
    "wrapReelVideo": wrapReelVideo,
    "setReelsAudioInterruption": setReelsAudioInterruption,
    "setOtherAppAudio": setOtherAppAudio,
    "setOwnAudioListedEarly": setOwnAudioListedEarly,
    "setReelsVolumeLevel": setReelsVolumeLevel,
    "scrollToReelsExposure": scrollToReelsExposure,
    "activateReelsControl": activateReelsControl,
    "dragSeekBar": dragSeekBar,
    "assertVideoRequests": assertVideoRequests,
    "assertImpressions": assertImpressions,
    "setLinkMetered": setLinkMetered,
    "assertHostScroll": assertHostScroll,
]

// MARK: - Per-file state

/// The network class the reels tests report: unmetered and fast until `setLinkMetered` says otherwise.
final class YamlLinkNetwork: SlowNetworkSource, @unchecked Sendable {
    private let lock = NSLock()
    private var metered = false
    var isSlow: Bool { false }
    var isMetered: Bool { lock.withLock { metered } }
    func set(metered value: Bool) { lock.withLock { metered = value } }
}

/// Handed to every mounted slot of the plain host (`YamlHostHome.hostSlot`): the link the reels tests boot on, nil for every
/// other test (their slots keep the process's own network source).
nonisolated(unsafe) var yamlReelsLinkOverride: (any SlowNetworkSource)?

/// The hardware volume keys of the reels tests (`setReelsVolumeLevel`): the player's own observation boundary (`VolumeObserving`),
/// driven by the test. The system's observation stays beside it, so a step that sets no level leaves a reels test as it was.
@MainActor
final class YamlVolumeSeam: VolumeObserving {
    private final class Watch {
        let system: AnyObject
        let onChange: @MainActor (Float, Float) -> Void
        init(system: AnyObject, onChange: @escaping @MainActor (Float, Float) -> Void) {
            self.system = system
            self.onChange = onChange
        }
    }

    private let watches = NSHashTable<Watch>.weakObjects()
    private var level: Int?

    func observe(_ onChange: @escaping @MainActor (Float, Float) -> Void) -> AnyObject {
        let watch = Watch(system: SystemVolumeObserver().observe(onChange), onChange: onChange)
        watches.add(watch)
        return watch
    }

    /// The first level only sets where the volume stands; a later, different one is a change the watchers hear.
    func set(level new: Int) {
        let old = level
        level = new
        guard let old, old != new else { return }
        for watch in watches.allObjects { watch.onChange(Float(old) / 10, Float(new) / 10) }
    }
}

/// The volume seam the plain host's slots are given: nil for every test outside `reels/`.
nonisolated(unsafe) var yamlReelsVolumeOverride: YamlVolumeSeam?

/// What the reels driver remembers between the steps of one test file.
@MainActor
final class YamlReelsDriver {
    static let shared = YamlReelsDriver()

    let link = YamlLinkNetwork()
    var volume = YamlVolumeSeam()
    /// The phone's audio facts the engine asks about (`setOtherAppAudio`, `setOwnAudioListedEarly`).
    var otherAppAudio = false
    var ownAudioListedEarly = false
    /// The pager page the last `assertReelsPlayer` step saw, so a step that sees another one lets the visit's effects land.
    var seenPage: Int?
    /// Where the host's scroll was when the last `assertHostScroll` step passed.
    var hostOffset: CGFloat?
    /// `wrapReelVideo` turned UIKit animations on for the swipe hint that follows (the value to give back after the `peek` watch).
    var animationsBeforeWrap: Bool?
    /// The window's layer speed `wrapReelVideo` replaced (the world runs some windows at 100 times, which would end the 600 ms hint in 6 ms).
    var layerSpeedBeforeWrap: Float?

    /// A new test file: a reels file boots on an unmetered link, any other keeps the process's network.
    func begin(yamlDir: URL) {
        link.set(metered: false)
        seenPage = nil
        hostOffset = nil
        animationsBeforeWrap = nil
        layerSpeedBeforeWrap = nil
        otherAppAudio = false
        ownAudioListedEarly = false
        volume = YamlVolumeSeam()
        let reels = yamlDir.lastPathComponent == "reels"
        yamlReelsLinkOverride = reels ? link : nil
        yamlReelsVolumeOverride = reels ? volume : nil
    }

    func end() {
        yamlReelsLinkOverride = nil
        yamlReelsVolumeOverride = nil
        seenPage = nil
        hostOffset = nil
    }
}

/// The loads of each video link, since the pool was made (each launch makes a new one): every time the pool handed a
/// player an item for the link (`handed`) and, kept by the origin, every download the range cache started. A load shows in
/// both records, so the larger is the count.
enum YamlReelsLoads {
    nonisolated(unsafe) private static var handed: [String: Int] = [:]
    nonisolated(unsafe) private static var downloadsAtBoot = 0
    private static let lock = NSLock()

    /// A new process: the pool of this launch starts counting.
    static func bootMark() {
        // Every launch boots on an unmetered link, whatever the previous launch of the file set (`setLinkMetered` comes after launchApp).
        (yamlReelsLinkOverride as? YamlLinkNetwork)?.set(metered: false)
        lock.withLock {
            handed = [:]
            downloadsAtBoot = YamlTestkitVideoURLProtocol.requests.count
        }
    }

    static func noteHanded(_ url: String) {
        lock.withLock { handed[url, default: 0] += 1 }
    }

    static func count(of url: String) -> (handed: Int, downloads: Int) {
        let downloads = YamlTestkitVideoURLProtocol.requests.dropFirst(
            lock.withLock { min(downloadsAtBoot, YamlTestkitVideoURLProtocol.requests.count) }
        ).filter { $0 == url }.count
        return (lock.withLock { handed[url, default: 0] }, downloads)
    }
}

// MARK: - Finding what the SDK drew

private extension YamlWorld {
    func reelsFail(_ message: String, expected: String? = nil, actual: String? = nil) -> YamlTestFailure {
        YamlTestFailure(message, expected: expected, actual: actual, line: step.line)
    }

    /// Runs `check` now and again every 40 ms of real time until it passes or `timeout` ends; the last failure is thrown.
    /// The retry moves no SDK clock.
    func reelsPoll(timeout: TimeInterval = 6, _ check: () -> YamlTestFailure?) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        var last: YamlTestFailure?
        repeat {
            window?.layoutIfNeeded()
            last = check()
            if last == nil { return }
            try? await Task.sleep(nanoseconds: 40_000_000)
        } while Date() < deadline
        throw last!
    }

    /// Lets `ms` of the test's time pass: the wall clock and the SDK's fake sleeps together, as `advanceTime` does.
    func reelsAdvance(ms: Int64) async {
        time.advance(byMs: ms)
        await clock.advance(byNanoseconds: UInt64(ms) * 1_000_000)
        if launched { SDKInstance.shared.engine.waits.schedule() }
        await settle()
    }
}

/// Every view under `root`, depth first.
@MainActor private func views(under root: UIView) -> [UIView] {
    var out: [UIView] = []
    func walk(_ view: UIView) {
        out.append(view)
        for sub in view.subviews { walk(sub) }
    }
    walk(root)
    return out
}

/// What a reels pager reads: its page when it rests, `moving` while it does not.
private enum PagerPage: Equatable {
    case at(Int)
    case moving
}

@MainActor private func pageOf(_ pager: UIScrollView, count: Int) -> PagerPage {
    guard count > 1 else { return .at(0) }
    let height = pager.bounds.height
    guard height > 0 else { return .moving }
    if pager.isDragging || pager.isDecelerating || pager.isTracking { return .moving }
    let page = pager.contentOffset.y / height
    return abs(page - page.rounded()) < 0.01 ? .at(Int(page.rounded())) : .moving
}

/// The pager of the full-screen player: the one inside the story layer the surface presented.
@MainActor private func fullScreenPager(_ world: YamlWorld) -> ReelsPagerCollectionView? {
    guard let window = world.window, let layer = presentedStoryViewer(world) else { return nil }
    return views(under: layer.view).compactMap { $0 as? ReelsPagerCollectionView }.first
}

/// The frame of the element `slot:<key>`, in window coordinates (a slot below the fold has its place and size too).
@MainActor private func slotFrame(_ world: YamlWorld, _ key: String) -> CGRect? {
    guard let window = world.window,
          let element = YamlWorld.find(in: window, where: { YamlWorld.identifier(of: $0) == "slot:\(key)" })
    else { return nil }
    let frame = element.accessibilityFrame
    return frame.isEmpty ? nil : window.convert(frame, from: window.screen.coordinateSpace)
}

/// The pager of the `inSlot` player in slot `key`: the one whose centre is inside the slot.
@MainActor private func slotPager(_ world: YamlWorld, _ key: String) -> ReelsPagerCollectionView? {
    guard let window = world.window, let frame = slotFrame(world, key) else { return nil }
    return views(under: window).compactMap { $0 as? ReelsPagerCollectionView }.first { pager in
        // The pager's top edge: a slot shorter than its campaign cuts the pager's bottom off, so its middle can sit outside.
        let bounds = pager.convert(pager.bounds, to: window)
        return frame.insetBy(dx: -1, dy: -1).contains(CGPoint(x: bounds.midX, y: bounds.minY + 1))
    }
}

/// The settled page's cell (nil: the pager has not laid it out).
@MainActor private func cell(_ pager: UICollectionView, page: Int) -> UIView? {
    pager.cellForItem(at: IndexPath(item: page, section: 0))
}

/// The elements of `root` with the accessibility identifier `id` that draw something on screen.
@MainActor private func elements(in root: UIView, id: String) -> [NSObject] {
    YamlWorld.findAll(in: root, where: { YamlWorld.identifier(of: $0) == id })
}

@MainActor private func hasElement(in root: UIView, id: String) -> Bool {
    !elements(in: root, id: id).isEmpty
}

/// An element carrying the accessibility label `label` (SwiftUI buttons expose theirs this way) anywhere under `root`.
@MainActor private func hasLabel(in root: UIView, _ labels: Set<String>) -> Bool {
    YamlWorld.find(in: root, where: { object in
        guard let label = object.accessibilityLabel else { return false }
        return labels.contains(label) && !object.accessibilityFrame.isEmpty
    }) != nil
}

/// The first element under `root` with one of `labels` whose centre is inside `box` (window coordinates; an empty box takes any).
/// The slot's controls are views of the slot player, a sibling of its pager: a slot is searched from the window and held to its box.
@MainActor private func labelled(in root: UIView, _ labels: Set<String>, inside box: CGRect) -> NSObject? {
    let window = root.window ?? (root as? UIWindow)
    return YamlWorld.find(in: root, where: { object in
        guard let label = object.accessibilityLabel, labels.contains(label), !object.accessibilityFrame.isEmpty else { return false }
        guard !box.isEmpty, let window else { return true }
        let frame = window.convert(object.accessibilityFrame, from: window.screen.coordinateSpace)
        return box.contains(CGPoint(x: frame.midX, y: frame.midY))
    })
}

/// The ids of the widgets of `canvas` whose type is `digia/storyMute`: the chrome's own mute toggle has no label of its own,
/// only the id the author gave its element.
private func storyMuteIds(_ canvas: CampaignCanvas?) -> Set<String> {
    guard let canvas else { return [] }
    var out: Set<String> = []
    for child in canvas.children {
        if case let .widget(id, _, .storyMute(_, _, _, _)) = child { out.insert(id) }
    }
    return out
}

/// The ids of every element of `canvas` (what a reel's overlay draws).
private func elementIds(_ canvas: CampaignCanvas?) -> Set<String> {
    guard let canvas else { return [] }
    var out: Set<String> = []
    for child in canvas.children {
        switch child {
        case let .widget(id, _, _): out.insert(id)
        default: break
        }
    }
    return out
}

/// What a reel's page shows, read from the elements of its cell.
@MainActor private func pageShows(
    _ args: [String: Any], reel: Reel, cell: UIView, chromeRoot: UIView, chrome: CampaignCanvas?,
    muteLabelRoot: UIView, box: CGRect, seekBar: CampaignCanvasSeekBar? = nil, playerHeld: Bool = true,
    failure: (String, String?, String?) -> YamlTestFailure
) -> YamlTestFailure? {
    if args["seekBarAt"] != nil || args["seekBarRect"] != nil {
        guard let bar = elements(in: cell, id: "ReelSeekBar").first, !box.isEmpty, let window = cell.window else {
            return failure("the page draws no seek bar", "seekBarAt / seekBarRect", "no seek bar")
        }
        // The bar's frame is its touch box; the drawn rect sits in it where the resolver puts it (the bottom, or higher at the top edge).
        let touch = window.convert(bar.accessibilityFrame, from: window.screen.coordinateSpace)
        let placed = resolveChromeElement(
            kind: .seekBar, present: seekBar != nil, rect: seekBar?.rect, canvas: seekBar?.canvasSize ?? CGSize(width: 360, height: 640),
            box: box.size, minTouch: seekBarMinTouch)
        let drawn = CGRect(
            x: touch.minX, y: touch.minY + (placed.rect.minY - placed.touch.minY), width: touch.width, height: placed.rect.height)
        func percent(_ value: CGFloat, _ origin: CGFloat, _ size: CGFloat) -> Double { Double((value - origin) / size * 100) }
        func number(_ dictionary: [String: Any], _ key: String) -> Double { (dictionary[key] as? NSNumber)?.doubleValue ?? .nan }
        if let at = args["seekBarAt"] as? [String: Any] {
            let x = percent(drawn.midX, box.minX, box.width), y = percent(drawn.midY, box.minY, box.height)
            let tolerance = (at["tolerancePercent"] as? NSNumber)?.doubleValue ?? 2
            if !(abs(x - number(at, "x")) <= tolerance && abs(y - number(at, "y")) <= tolerance) {
                return failure(
                    "the seek bar's centre is at \(String(format: "%.1f", x)) %, \(String(format: "%.1f", y)) % of the box",
                    "seekBarAt: \(number(at, "x")), \(number(at, "y")) +-\(tolerance)", String(format: "%.1f, %.1f", x, y))
            }
        }
        if let want = args["seekBarRect"] as? [String: Any] {
            let tolerance = (want["tolerancePercent"] as? NSNumber)?.doubleValue ?? 2
            let got = [
                "x": percent(drawn.minX, box.minX, box.width), "y": percent(drawn.minY, box.minY, box.height),
                "width": Double(drawn.width / box.width * 100), "height": Double(drawn.height / box.height * 100),
            ]
            // Any subset of the members: the ones the step leaves out are not checked.
            for (key, value) in got where want[key] != nil && !(abs(value - number(want, key) * 100) <= tolerance) {
                return failure(
                    "the seek bar's \(key) is \(String(format: "%.1f", value)) % of the box",
                    "seekBarRect.\(key): \(number(want, key)) +-\(tolerance) %", String(format: "%.1f", value / 100))
            }
        }
    }
    if let want = args["userPaused"] as? Bool {
        // The page's tap control says "Play" exactly while the person's tap has paused it (the gate's `tapPaused`).
        let paused = hasLabel(in: cell, ["Play"])
        if paused != want { return failure("the page \(paused ? "is" : "is not") paused by the user", "userPaused: \(want)", "userPaused: \(paused)") }
    }
    if let want = args["playButton"] as? Bool {
        let drawn = hasElement(in: cell, id: "ReelPlayButton")
        if drawn != want { return failure("the page \(drawn ? "draws" : "draws no") play button", "playButton: \(want)", "playButton: \(drawn)") }
    }
    if let at = args["playButtonAt"] as? [String: Any] {
        guard let button = elements(in: cell, id: "ReelPlayButton").first, !box.isEmpty,
              let window = cell.window
        else { return failure("the page draws no play button", "playButtonAt: \(at)", "no play button") }
        let frame = window.convert(button.accessibilityFrame, from: window.screen.coordinateSpace)
        let x = Double((frame.midX - box.minX) / box.width * 100), y = Double((frame.midY - box.minY) / box.height * 100)
        let tolerance = (at["tolerancePercent"] as? NSNumber)?.doubleValue ?? 2
        let wantX = (at["x"] as? NSNumber)?.doubleValue ?? .nan, wantY = (at["y"] as? NSNumber)?.doubleValue ?? .nan
        if !(abs(x - wantX) <= tolerance && abs(y - wantY) <= tolerance) {
            return failure(
                "the play button's centre is at \(String(format: "%.1f", x)) %, \(String(format: "%.1f", y)) % of the box",
                "playButtonAt: \(wantX), \(wantY) +-\(tolerance)", String(format: "%.1f, %.1f", x, y))
        }
    }
    if let want = args["failed"] as? Bool {
        let failed = hasElement(in: cell, id: "ReelFailure")
        if failed != want {
            return failure("the page \(failed ? "is" : "is not") in the failure state", "failed: \(want)", "failed: \(failed)")
        }
    }
    if let want = args["seekBar"] as? Bool {
        let bar = hasElement(in: cell, id: "ReelSeekBar")
        if bar != want { return failure("the page \(bar ? "shows" : "shows no") seek bar", "seekBar: \(want)", "seekBar: \(bar)") }
    }
    if let want = args["image"] as? Bool {
        let image = hasElement(in: cell, id: "ReelImage")
        if image != want { return failure("the page \(image ? "shows" : "shows no") image", "image: \(want)", "image: \(image)") }
    }
    if let want = args["muteControl"] as? Bool {
        let sdk = labelled(in: muteLabelRoot, ["Mute reels", "Unmute reels"], inside: box) != nil
        let own = storyMuteIds(chrome).contains { hasElement(in: chromeRoot, id: $0) }
        let control = sdk || own
        if control != want {
            return failure("the player \(control ? "shows" : "shows no") mute control", "muteControl: \(want)", "muteControl: \(control)")
        }
    }
    if let want = args["closeControl"] as? Bool {
        let close = labelled(in: muteLabelRoot, ["Close reels"], inside: box) != nil
        if close != want { return failure("the player \(close ? "shows" : "shows no") close control", "closeControl: \(want)", "closeControl: \(close)") }
    }
    if let at = args["muteControlAt"] as? [String: Any] {
        // The mute's touch frame is centred on its disc: its centre is where the control sits.
        guard let mute = labelled(in: muteLabelRoot, ["Mute reels", "Unmute reels"], inside: box), !box.isEmpty, let window = cell.window
        else { return failure("the player draws no mute control", "muteControlAt: \(at)", "no mute control") }
        let frame = window.convert(mute.accessibilityFrame, from: window.screen.coordinateSpace)
        let x = Double((frame.midX - box.minX) / box.width * 100), y = Double((frame.midY - box.minY) / box.height * 100)
        let tolerance = (at["tolerancePercent"] as? NSNumber)?.doubleValue ?? 2
        let wantX = (at["x"] as? NSNumber)?.doubleValue ?? .nan, wantY = (at["y"] as? NSNumber)?.doubleValue ?? .nan
        if !(abs(x - wantX) <= tolerance && abs(y - wantY) <= tolerance) {
            return failure(
                "the mute control's centre is at \(String(format: "%.1f", x)) %, \(String(format: "%.1f", y)) % of the box",
                "muteControlAt: \(wantX), \(wantY) +-\(tolerance)", String(format: "%.1f, %.1f", x, y))
        }
    }
    if let want = args["overlay"] as? Bool {
        let ids = elementIds(reel.overlay)
        let overlay = ids.contains { hasElement(in: cell, id: $0) }
        if overlay != want { return failure("the page \(overlay ? "draws" : "draws no") overlay", "overlay: \(want)", "overlay: \(overlay)") }
    }
    if let want = args["poster"] as? Bool {
        // A SwiftUI picture with no label is not an accessibility element, so the poster is never found by its id. It is drawn
        // exactly while the page has no first frame: a page with no player of its own (a poster-only slot) always has one.
        let poster = hasElement(in: cell, id: "ReelPoster") || (reelPoster(reel).url != nil && !playerHeld)
        if poster != want { return failure("the page \(poster ? "shows" : "shows no") poster", "poster: \(want)", "poster: \(poster)") }
    }
    return nil
}

/// The pool player the reel at `index` of campaign `campaignKey` holds.
@MainActor private func playerOf(campaignKey: String, index: Int) -> DigiaVideoPlayer? {
    MediaServices.current.videoPool.heldPlayer(for: reelsPoolKey(namespace: campaignKey, index: index))
}

@MainActor private func playerKeys(_ campaignKey: String, _ count: Int) -> String {
    (0 ..< count).map { index in
        let player = playerOf(campaignKey: campaignKey, index: index)
        return "\(index): " + (player.map { "playing=\($0.isPlaying) audible=\($0.isAudible) pos=\($0.positionMs)" } ?? "none")
    }.joined(separator: "; ")
}

@MainActor private func playbackChecks(
    _ args: [String: Any], player: DigiaVideoPlayer?, page: Int, campaignKey: String, count: Int, what: String,
    failure: (String, String?, String?) -> YamlTestFailure
) -> YamlTestFailure? {
    if let want = args["playing"] as? Bool {
        let playing = player?.isPlaying == true
        if playing != want {
            return failure(
                "\(what) reel \(page) \(playing ? "plays" : "does not play")", "playing: \(want)",
                "playing: \(playing); players \(playerKeys(campaignKey, count))")
        }
    }
    if let want = args["muted"] as? Bool {
        guard let player else {
            return failure("\(what) reel \(page) has no player yet", "muted: \(want)", "no player")
        }
        let muted = !player.isAudible
        if muted != want {
            return failure("\(what) reel \(page) plays \(muted ? "muted" : "with sound")", "muted: \(want)", "muted: \(muted)")
        }
    }
    if args.keys.contains("positionPercent") {
        let want = args["positionPercent"]
        guard let player, let duration = player.durationMs, duration > 0 else {
            return failure("\(what) reel \(page) has no playhead", "positionPercent: \(String(describing: want))", "no duration")
        }
        let percent = Double(player.positionMs) * 100 / Double(duration)
        let ok = matchesWanted(percent, want)
        if !ok {
            return failure(
                "the playhead of \(what) reel \(page) is at \(String(format: "%.1f", percent)) %",
                "positionPercent: \(String(describing: want))", String(format: "%.1f", percent))
        }
    }
    return nil
}

/// Whether `got` is what the step wants: a number or a value matcher (`{ $gte: 40, $lte: 60 }`).
private func matchesWanted(_ got: Any, _ want: Any?) -> Bool {
    if let matcher = YamlMatch.valueMatcher(want) { return YamlMatch.matchValue(matcher, got, present: true) }
    return YamlMatch.matches(got, want)
}

// MARK: - wrapReelVideo

/// `wrapReelVideo` (D23, commands-reels.yaml): the harness's fake players keep a frozen playhead, so a looping reel video never wraps by itself.
/// Every video playing in the window (the full-screen player's page or a slot's) is put 600 ms before its end (a seek into the last half second
/// would be the end of the item, which the engine's loop restarts at once, before any poll read the end), the page's playhead poll gets 300 ms
/// to read it there, then it restarts at 0, as a real player's repeat does. For loop analytics, sample the frozen
/// playhead 100 ms before the end without issuing a seek that would trigger the test player's early wrap.
@MainActor private func wrapReelVideo(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    if let showing = SDKInstance.shared.reelsSurface.player, showing.config.player.endBehavior != .loop {
        throw world.reelsFail("wrapReelVideo: the reels player does not loop", expected: "endBehavior loop", actual: "advance")
    }
    func playing() -> [(player: AVPlayer, durationS: Double)] {
        guard let window = world.window else { return [] }
        return views(under: window).compactMap { view in
            guard let layer = view.layer as? AVPlayerLayer ?? view.layer.sublayers?.compactMap({ $0 as? AVPlayerLayer }).first,
                  let player = layer.player, player.timeControlStatus == .playing,
                  let seconds = player.currentItem?.duration.seconds, seconds.isFinite, seconds > 1
            else { return nil }
            return (player, seconds)
        }
    }
    let found = playing()
    guard !found.isEmpty else {
        throw world.reelsFail("wrapReelVideo: no looping reel video plays", expected: "a playing reel video", actual: "none")
    }
    let timescale: CMTimeScale = 600
    for entry in found {
        if args["nearEnd"] as? Bool == true {
            guard let fake = entry.player as? YamlFakePlayer else {
                throw world.reelsFail("nearEnd needs the frozen YAML player")
            }
            fake.setPlaybackPosition(entry.durationS - 0.1)
        } else {
            entry.player.seek(to: CMTime(seconds: entry.durationS - 0.6, preferredTimescale: timescale), toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: { _ in })
        }
    }
    // The page's poll runs in real time: give it its turns, and the test's clock the same time.
    try? await Task.sleep(nanoseconds: 300_000_000)
    await world.reelsAdvance(ms: 300)
    // The hint that the wrap starts is an animation: animations stay on until the `peek` watch that follows has seen it.
    let driver = YamlReelsDriver.shared
    if driver.animationsBeforeWrap == nil { driver.animationsBeforeWrap = UIView.areAnimationsEnabled }
    if driver.layerSpeedBeforeWrap == nil { driver.layerSpeedBeforeWrap = world.window?.layer.speed }
    UIView.setAnimationsEnabled(true)
    world.window?.layer.speed = 1
    for entry in found { entry.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: { _ in }) }
}

@MainActor private func setReelsAudioInterruption(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard let active = args["active"] as? Bool else {
        throw world.reelsFail("setReelsAudioInterruption needs an active flag")
    }
    let type: AVAudioSession.InterruptionType = active ? .began : .ended
    var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
    if active {
        info[AVAudioSessionInterruptionReasonKey] = AVAudioSession.InterruptionReason.default.rawValue
    } else {
        info[AVAudioSessionInterruptionOptionKey] = AVAudioSession.InterruptionOptions.shouldResume.rawValue
    }
    NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: info)
    await world.settle()
}

// MARK: - The phone's audio, volume and accessibility

/// What the engine's question "does another app play?" answers for the pool of this launch: the test's `setOtherAppAudio`, and with
/// `setOwnAudioListedEarly` a paused video's own audio, listed as soon as it plays again. Put on the pool's sound session by the
/// two commands only; the pool is made again at every launch, so it never outlives the launch it was set on.
@MainActor private func installAudioFacts() {
    MediaServices.current.videoPool.soundSession.operations.isOtherAudioPlaying = {
        let driver = YamlReelsDriver.shared
        if driver.otherAppAudio { return true }
        return driver.ownAudioListedEarly && YamlFakePlayer.live.allObjects.contains { $0.playStarts > 1 && $0.playsAudibly }
    }
}

@MainActor private func setOtherAppAudio(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard let playing = args["playing"] as? Bool else { throw world.reelsFail("setOtherAppAudio needs a playing flag") }
    YamlReelsDriver.shared.otherAppAudio = playing
    installAudioFacts()
}

@MainActor private func setOwnAudioListedEarly(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard let on = args["on"] as? Bool else { throw world.reelsFail("setOwnAudioListedEarly needs an on flag") }
    YamlReelsDriver.shared.ownAudioListedEarly = on
    installAudioFacts()
}

/// A simulated music volume, 0 to 10. The first call sets where it stands, later ones are the hardware keys: the player's
/// observation boundary hears the change (old and new as the 0 to 1 `outputVolume`).
@MainActor private func setReelsVolumeLevel(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard let level = args["level"] as? Int, (0 ... 10).contains(level) else {
        throw world.reelsFail("music volume level must be between 0 and 10", expected: "0 to 10", actual: "\(args["level"] as Any)")
    }
    guard let seam = yamlReelsVolumeOverride else {
        throw world.reelsFail("setReelsVolumeLevel is for the reels tests", expected: "a test in a reels folder", actual: world.testStem)
    }
    seam.set(level: level)
}

/// Scrolls the host so that `percent` of the below-fold slot's height shows, counted from its top, and waits for the slot to stand
/// there within one point.
@MainActor private func scrollToReelsExposure(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let key = args["key"] as? String ?? ""
    let percent = args["percent"] as? Int ?? -1
    guard world.mounts.belowFold.contains(YamlHostMounts.Item(kind: "slot", key: key)) else {
        throw world.reelsFail("no below-fold slot \"\(key)\" is mounted", expected: "mountSlotBelowFold: \(key) before this step")
    }
    guard (0 ... 100).contains(percent) else {
        throw world.reelsFail("slot exposure must be between 0 and 100 percent", expected: "0 to 100", actual: "\(percent)")
    }
    var slot = CGRect.null
    try await world.reelsPoll {
        guard let frame = slotFrame(world, key) else {
            return world.reelsFail("slot \"\(key)\" has no place on screen yet", expected: "a slot with a size", actual: "none")
        }
        slot = frame
        return nil
    }
    guard let host = hostScroll(world), let window = world.window else {
        throw world.reelsFail("no vertically scrolling host for slot \"\(key)\"", expected: "a scrollable host", actual: "none")
    }
    let viewport = host.convert(host.bounds, to: window)
    let exposed = slot.height * CGFloat(percent) / 100
    let end = host.contentSize.height - host.bounds.height + host.adjustedContentInset.bottom
    let target = min(max(host.contentOffset.y + slot.minY + exposed - viewport.maxY, -host.adjustedContentInset.top), end)
    host.setContentOffset(CGPoint(x: host.contentOffset.x, y: target), animated: false)
    // Exposure is polled, not pushed (as `scrollSlotIntoView` lets it): the slot's new place is judged before the next step reads playback.
    await world.settle()
    ExposureMonitor.shared.check()
    ComponentTestHost.drainRunLoop(for: 0.22)
    await world.settle()
    try await world.reelsPoll {
        guard let frame = slotFrame(world, key) else {
            return world.reelsFail("slot \"\(key)\" left the screen", expected: "\(exposed) pt exposed", actual: "no frame")
        }
        let shown = max(0, min(frame.maxY, viewport.maxY) - max(frame.minY, viewport.minY))
        return abs(shown - exposed) <= 1
            ? nil
            : world.reelsFail(
                "slot \"\(key)\" exposure differs from the requested position", expected: "\(exposed) pt (\(percent) %)",
                actual: "\(shown) pt")
    }
}

/// Activates the full-screen player's accessibility element with exactly `label`, as a screen reader's double tap does: its default
/// action, with no coordinate tap. The page on screen is searched first (its own pause and play controls), then the rest of the layer
/// (the chrome's controls): the layer-wide walk can reach a copy of the page's control that is not wired to the page.
@MainActor private func activateReelsControl(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let label = args["label"] as? String ?? ""
    var found: [NSObject] = []
    try await world.reelsPoll(timeout: 4) {
        guard let showing = SDKInstance.shared.reelsSurface.player, let layer = presentedStoryViewer(world) else {
            return world.reelsFail("no full-screen reels player is open", expected: "an open reels player", actual: "closed")
        }
        var page: UIView?
        if let pager = fullScreenPager(world), case let .at(index) = pageOf(pager, count: showing.config.reels.count) {
            page = cell(pager, page: index)
        }
        let matches: (NSObject) -> Bool = { $0.accessibilityLabel == label }
        found = (page.map { YamlWorld.findAll(in: $0, where: matches) } ?? []) + YamlWorld.findAll(in: layer.view, where: matches)
        return found.isEmpty
            ? world.reelsFail("the player has no control labelled \"\(label)\"", expected: "an element labelled \"\(label)\"", actual: "none")
            : nil
    }
    // The page and its visible Play button can offer the same action: the first one that takes the activation is the one used.
    guard found.contains(where: { $0.accessibilityActivate() }) else {
        throw world.reelsFail("the control labelled \"\(label)\" did not take the activation", expected: "its default action to run", actual: "not handled")
    }
}

// MARK: - assertReelsPlayer

@MainActor private func assertReelsPlayer(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    if args.isEmpty {
        throw world.reelsFail(
            "assertReelsPlayer: nothing to check",
            expected: "at least one of open, index, count, failed, seekBar, image, muteControl, fit, playing, muted, positionPercent")
    }
    let wantOpen = args["open"] as? Bool
    // D23: the swipe hint is a watch over time, so it runs first (as the contract says); the other keys then check as usual.
    var rest = args
    if let peek = rest.removeValue(forKey: "peek") as? [String: Any] { try await watchPeek(world, peek, pager: fullScreenPager(world)) }
    if rest.isEmpty { return }
    try await world.reelsPoll { checkFullScreen(world, rest, wantOpen: wantOpen) }
    // The session follows the pager a few frames after it rests: when the page is a new one, give it that time (three slices
    // of 100 ms), so what the visit just started or ended is on its way before the next step reads it.
    let driver = YamlReelsDriver.shared
    guard let showing = SDKInstance.shared.reelsSurface.player, let pager = fullScreenPager(world) else {
        driver.seenPage = nil
        return
    }
    if case let .at(page) = pageOf(pager, count: showing.config.reels.count), page != driver.seenPage {
        driver.seenPage = page
        // The SDK registers a page's first frame and its playing after the page settles, in real time (the fake player's
        // play takes a quarter of a second to take effect, a real frame is later still); the visit's watch time counts from
        // there on the test's clock. Wait for both, bounded, before the test's own clock moves: a clock that jumped first
        // would pass over a page the SDK has not yet begun to watch (the same file then reads 0 ms on one run, 1200 on the next).
        if let pageCell = cell(pager, page: page) {
            let key = showing.payload.campaignKey
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline, !hasElement(in: pageCell, id: "ReelFailure") {
                let layers = views(under: pageCell).compactMap { ($0 as? PlayerLayerView)?.layer as? AVPlayerLayer }
                let framed = layers.isEmpty || layers.contains { $0.isReadyForDisplay }
                let playing = playerOf(campaignKey: key, index: page).map { $0.isPlaying } ?? true
                if framed, playing { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        for _ in 0 ..< 3 { await world.reelsAdvance(ms: 100) }
    }
    // What the visit sent goes to the analytics queue off the main thread: let it land.
    await world.settle()
}

/// `peek` (D23, commands-reels.yaml): watches the full-screen pager frame by frame for `withinMs` and judges the swipe hint. The offset is read
/// as drawn (the presentation layer: the hint is a property animator). The window is real milliseconds; before the hint starts the test's
/// clock is moved in steps (the picture's timer follows it), while the hint itself runs in real time. Peaks are in pages.
@MainActor private func watchPeek(_ world: YamlWorld, _ spec: [String: Any], pager: UIScrollView?) async throws {
    guard let pager, pager.bounds.height > 0 else {
        throw world.reelsFail("peek: no pager found in the player", expected: "a reels pager on screen", actual: "none")
    }
    // The simulator of the automation runs with Reduce Motion on, which shows the chevron instead of the slide: the watch pins the setting
    // off for its own window, as a phone with it off is (the chevron is pinned in ReelsPeekHostedTests).
    let normal = ReelsPagerViewController.reduceMotion
    ReelsPagerViewController.reduceMotion = { false }
    defer { ReelsPagerViewController.reduceMotion = normal }
    // The world runs with UIKit animations off (they would end at once): the hint is an animation, so the watch turns them on for its window.
    let driver = YamlReelsDriver.shared
    let animating = driver.animationsBeforeWrap ?? UIView.areAnimationsEnabled
    let layerSpeed = driver.layerSpeedBeforeWrap ?? world.window?.layer.speed ?? 1
    driver.animationsBeforeWrap = nil
    driver.layerSpeedBeforeWrap = nil
    UIView.setAnimationsEnabled(true)
    world.window?.layer.speed = 1
    defer {
        UIView.setAnimationsEnabled(animating)
        world.window?.layer.speed = layerSpeed
    }
    let height = pager.bounds.height
    let startPage = (pager.contentOffset.y / height).rounded()
    let rest = startPage * height
    func drawn() -> CGFloat { pager.layer.presentation()?.bounds.origin.y ?? pager.contentOffset.y }
    let within = Double((spec["withinMs"] as? NSNumber)?.intValue ?? 4000) / 1000
    let deadline = Date().addingTimeInterval(within)
    if spec["none"] as? Bool == true {
        var farthest: CGFloat = 0
        while Date() < deadline {
            farthest = max(farthest, abs(drawn() - rest))
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        if farthest > 0.5 {
            throw world.reelsFail(
                "peek: the pager moved", expected: "no movement in \(Int(within * 1000)) ms", actual: String(format: "%.3f of a page", farthest / height))
        }
        return
    }
    let atLeast = (spec["peakAtLeast"] as? NSNumber)?.doubleValue ?? 0.05
    let atMost = (spec["peakAtMost"] as? NSNumber)?.doubleValue ?? 0.2
    // A sampler on the display link, so every frame drawn is read, whatever the test's clock is doing.
    final class Watch: NSObject {
        var samples: [CGFloat] = []
        var left = false
        var back = false
        var calm = 0
        var leftAt: CFTimeInterval = 0
        var read: () -> CGFloat = { 0 }
        @objc func frame() {
            let offset = read()
            if offset > 0.5, !left {
                left = true
                leftAt = CACurrentMediaTime()
            }
            // The way back is a bouncy spring that crosses rest more than once, and at the first reel it waits at rest through its
            // overshoot: it is over once the page has stayed at rest for 12 frames, no sooner than the spring's longest run after the start.
            if left {
                if offset <= 0.5 {
                    calm += 1
                    let spring = reelsPeekOutDuration + reelsPeekBounceMaxDuration + 0.1
                    if calm >= 12, CACurrentMediaTime() - leftAt >= spring { back = true }
                } else {
                    calm = 0
                    if !back { samples.append(offset) }
                }
            }
        }
    }
    let watch = Watch()
    watch.read = { abs(drawn() - rest) }
    let link = CADisplayLink(target: watch, selector: #selector(Watch.frame))
    link.add(to: .main, forMode: .common)
    while Date() < deadline, !watch.back {
        if watch.left {
            try? await Task.sleep(nanoseconds: 20_000_000)
        } else {
            // Waiting for the first loop: the picture's timer runs on the test's clock, which moves with the frames (the animators of the
            // hint, once it starts, run in real time and are only watched).
            await world.reelsAdvance(ms: 100)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    link.invalidate()
    let (samples, left, back) = (watch.samples, watch.left, watch.back)
    let peak = samples.max() ?? 0
    let between = samples.filter { $0 > 2 && $0 < peak - 2 }.count
    guard left else {
        throw world.reelsFail("peek: the pager never left its page", expected: "a peek in \(Int(within * 1000)) ms", actual: "no movement")
    }
    let pages = Double(peak / height)
    if pages < atLeast || pages > atMost {
        throw world.reelsFail("peek: the peak is out of bounds", expected: "\(atLeast) to \(atMost) of a page", actual: String(format: "%.3f", pages))
    }
    if between < 1 {
        throw world.reelsFail("peek: the offset did not pass through intermediate values", expected: "at least one frame between rest and peak", actual: "\(between)")
    }
    if !back || abs(drawn() - rest) > 0.5 {
        throw world.reelsFail("peek: the page did not come back to rest on its page", expected: "offset back at page \(Int(startPage))", actual: "\(drawn() / height) pages")
    }
}

@MainActor private func checkFullScreen(_ world: YamlWorld, _ args: [String: Any], wantOpen: Bool?) -> YamlTestFailure? {
    let fail = { (message: String, expected: String?, actual: String?) in world.reelsFail(message, expected: expected, actual: actual) }
    let showing = SDKInstance.shared.reelsSurface.player
    let open = showing != nil
    if let wantOpen, open != wantOpen {
        return fail("the reels player is \(open ? "open" : "closed")", "open: \(wantOpen)", "open: \(open)")
    }
    guard let showing else {
        // A closed player's layer leaves a beat after the SDK's state flips: it counts as on screen until it is gone.
        if wantOpen == false, fullScreenPagerAnywhere(world) {
            return fail("the reels player is still on screen", "open: false", "its pager is still in the window")
        }
        return args.keys.contains { $0 != "open" }
            ? fail("the reels player is closed", "an open player for \(args.keys.filter { $0 != "open" }.sorted())", "closed")
            : nil
    }
    let reels = showing.config.reels
    if let count = args["count"] as? Int, count != reels.count {
        return fail("the player holds \(reels.count) reels", "count: \(count)", "count: \(reels.count)")
    }
    let rest = args.keys.filter { $0 != "open" && $0 != "count" }
    if rest.isEmpty { return nil }
    guard let pager = fullScreenPager(world) else {
        return fail("no pager found in the player", "a reels pager on screen", "none")
    }
    let page: Int
    switch pageOf(pager, count: reels.count) {
    case .moving: return fail("the pager is still moving", "a reel at rest", "moving")
    case let .at(value): page = value
    }
    if let index = args["index"] as? Int, index != page {
        return fail("the page is reel \(page)", "index: \(index)", "index: \(page)")
    }
    guard reels.indices.contains(page) else { return fail("no reel \(page)", nil, nil) }
    let reel = reels[page]
    if let want = args["fit"] as? String {
        let fit = "\(reel.fit)".lowercased()
        if fit != want { return fail("reel \(page) is fitted \(fit)", "fit: \(want)", "fit: \(fit)") }
    }
    guard let layerView = presentedStoryViewer(world)?.view else { return fail("no player view", nil, nil) }
    if args.keys.contains(where: { ["failed", "seekBar", "image", "muteControl", "muteControlAt", "closeControl", "playButton", "userPaused", "playButtonAt", "seekBarAt", "seekBarRect"].contains($0) }) {
        guard let pageCell = cell(pager, page: page) else {
            return fail("the pager has no cell for reel \(page)", "the settled page's cell", "none")
        }
        if let failure = pageShows(
            args, reel: reel, cell: pageCell, chromeRoot: layerView, chrome: showing.config.chrome,
            muteLabelRoot: layerView,
            box: layerView.window.map { window in
                let insets = layerView.safeAreaInsets
                return window.bounds.inset(by: insets)
            } ?? .zero,
            seekBar: showing.config.player.seekBar,
            playerHeld: playerOf(campaignKey: showing.payload.campaignKey, index: page) != nil, failure: fail)
        {
            return failure
        }
    }
    let player = playerOf(campaignKey: showing.payload.campaignKey, index: page)
    return playbackChecks(
        args, player: player, page: page, campaignKey: showing.payload.campaignKey, count: reels.count,
        what: "the player's", failure: fail)
}

@MainActor private func fullScreenPagerAnywhere(_ world: YamlWorld) -> Bool {
    guard let window = world.window else { return false }
    return views(under: window).contains { view in
        guard let pager = view as? ReelsPagerCollectionView, pager.window != nil else { return false }
        return pager.convert(pager.bounds, to: window).height >= window.bounds.height * 0.95
    }
}

// MARK: - assertReelsPreview

@MainActor private func assertReelsPreview(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let key = args["key"] as? String ?? ""
    if args.keys.allSatisfy({ $0 == "key" }) {
        throw world.reelsFail(
            "assertReelsPreview: nothing to check",
            expected: "at least one of tiles, index, playing, muted, seekBar, overlay, poster, positionPercent, image, muteControl, heightRatio, slotHeight")
    }
    guard world.mounts.slotMounted(key) else {
        throw world.reelsFail("no slot \"\(key)\" is mounted", expected: "a mountSlot before this step")
    }
    // D23: the slot's swipe hint is watched first, on the slot's own pager; the other keys then check as usual.
    var rest = args
    if let peek = rest.removeValue(forKey: "peek") as? [String: Any] { try await watchPeek(world, peek, pager: slotPager(world, key)) }
    if rest.keys.allSatisfy({ $0 == "key" }) { return }
    try await world.reelsPoll { checkSlot(world, key, rest) }
}

private let slotPlayerKeys: Set<String> = [
    "index", "playing", "muted", "seekBar", "overlay", "poster", "positionPercent", "image", "muteControl", "muteControlAt", "closeControl", "heightRatio", "slotHeight",
]

@MainActor private func checkSlot(_ world: YamlWorld, _ key: String, _ args: [String: Any]) -> YamlTestFailure? {
    let fail = { (message: String, expected: String?, actual: String?) in world.reelsFail(message, expected: expected, actual: actual) }
    guard let window = world.window else { return fail("no window", nil, nil) }
    if let want = args["tiles"] as? Int {
        let tiles = railTileCount(world, key)
        if tiles != want { return fail("the rail draws \(tiles) tiles", "tiles: \(want)", "tiles: \(tiles)") }
    }
    guard args.keys.contains(where: { slotPlayerKeys.contains($0) }) else { return nil }
    let controller = SDKInstance.shared.inlineController
    guard let payload = controller.getCampaign(key) else {
        return fail("slot \"\(key)\" holds no campaign", "a reels inSlot entry in the slot", "empty")
    }
    guard let reels = SDKInstance.shared.reelsSurface.inlineReels(payload) else {
        return fail("slot \"\(key)\" holds no reels entry", "a reels inSlot entry in the slot", "another campaign")
    }
    guard YamlWorld.find(in: window, where: { YamlWorld.identifier(of: $0) == "ReelsInSlotPlayer" }) != nil,
          let pager = slotPager(world, key)
    else {
        return fail("slot \"\(key)\" draws no reels player", "an inSlot player", "none")
    }
    let page: Int
    switch pageOf(pager, count: reels.count) {
    case .moving: return fail("the slot's pager is still moving", "a reel at rest", "moving")
    case let .at(value): page = value
    }
    if let index = args["index"] as? Int, index != page {
        return fail("the slot shows reel \(page)", "index: \(index)", "index: \(page)")
    }
    guard reels.indices.contains(page) else { return fail("no reel \(page)", nil, nil) }
    let reel = reels[page]
    if let want = args["heightRatio"] as? Double ?? (args["heightRatio"] as? Int).map(Double.init) {
        let bounds = pager.convert(pager.bounds, to: window)
        let ratio = Double(bounds.height / max(bounds.width, 1))
        if abs(ratio - want) > 0.01 {
            return fail("the slot is \(String(format: "%.3f", ratio)) as tall as it is wide", "heightRatio: \(want)", "heightRatio: \(String(format: "%.3f", ratio))")
        }
    }
    // D25: the player's laid-out height in points, within 1 (the host's fixed height with `adaptToSlotHeight`, else today's rule).
    if let want = args["slotHeight"] as? Double ?? (args["slotHeight"] as? Int).map(Double.init) {
        // The part the slot shows: a slot shorter than its campaign cuts the pager's bottom off.
        let bounds = pager.convert(pager.bounds, to: window)
        let height = Double(slotFrame(world, key).map { bounds.intersection($0).height } ?? bounds.height)
        if abs(height - want) > 1 {
            return fail("the slot player is \(String(format: "%.1f", height)) pt tall", "slotHeight: \(want)", "slotHeight: \(String(format: "%.1f", height))")
        }
    }
    if args.keys.contains(where: { ["seekBar", "image", "muteControl", "muteControlAt", "closeControl", "overlay", "poster", "playButton", "userPaused", "playButtonAt", "seekBarAt", "seekBarRect"].contains($0) }) {
        guard let pageCell = cell(pager, page: page) else {
            return fail("the slot's pager has no cell for reel \(page)", "the settled page's cell", "none")
        }
        // The slot's own mute control sits in the slot's container, beside the pager.
        let container: UIView = pager.superview?.superview ?? pager
        if let failure = pageShows(
            args, reel: reel, cell: pageCell, chromeRoot: container, chrome: nil, muteLabelRoot: window,
            box: pager.convert(pager.bounds, to: world.window),
            seekBar: { if case let .reels(config)? = SDKInstance.shared.reelsSurface.entryCampaign(payload)?.config { config.player.seekBar } else { nil } }(),
            playerHeld: playerOf(campaignKey: payload.campaignKey, index: page) != nil,
            failure: fail)
        {
            return failure
        }
    }
    // The players know their link, not their slot: the slot's own reel is found by its pool key (the campaign's key).
    let player = playerOf(campaignKey: payload.campaignKey, index: page)
    return playbackChecks(
        args, player: player, page: page, campaignKey: payload.campaignKey, count: reels.count, what: "the slot's",
        failure: fail)
}

/// How many tiles the rail of the card in slot `key` draws.
@MainActor private func railTileCount(_ world: YamlWorld, _ key: String) -> Int {
    guard let window = world.window, let frame = slotFrame(world, key),
          let config = SDKInstance.shared.inlineController.getCanvasConfig(key)
    else { return 0 }
    for child in config.canvas.children {
        guard case let .widget(_, rect, .reelsRail(_, showRail, ratio, spacing, _, _)) = child, showRail, rect.height > 0 else { continue }
        guard let rail = reelsRailScroll(in: window, within: frame) else { return 0 }
        // One tile and its gap per reel: the scroll view's content is the leading gap, then every tile followed by its gap.
        let scale = rail.bounds.height / rect.height
        let tile = rect.height * ratio * scale
        let gap = spacing * scale
        guard tile + gap > 0 else { return 0 }
        return Int(((rail.contentSize.width - gap) / (tile + gap)).rounded())
    }
    return 0
}

/// The window point of the centre of tile `index` of the reels rail on the card in slot `key`, nil when the card has no rail
/// (`tapSlot` then keeps its other ways). The rail is the story rail's own view: the tiles are as tall as the widget and
/// `cardAspectRatio` wide, `cardSpacing` apart and at the start, scaled by the rail's on-screen height over the widget's.
@MainActor func reelsRailTilePoint(key: String, index: Int, slotFrame: CGRect, in window: UIWindow) -> CGPoint? {
    guard let config = SDKInstance.shared.inlineController.getCanvasConfig(key) else { return nil }
    for child in config.canvas.children {
        guard case let .widget(_, rect, .reelsRail(_, showRail, ratio, spacing, radius, _)) = child, showRail, rect.height > 0,
              let rail = reelsRailScroll(in: window, within: slotFrame)
        else { continue }
        let metrics = ReelsRailMetrics(aspectRatio: ratio, spacing: spacing, cornerRadius: radius)
        let frame = rail.convert(rail.bounds, to: window)
        let scale = frame.height / rect.height
        let width = frame.height * metrics.aspectRatio
        let gap = metrics.spacing * scale
        return CGPoint(x: frame.minX + gap + CGFloat(index) * (width + gap) + width / 2, y: frame.midY)
    }
    return nil
}

/// The rail's horizontal scroll view: the first scroll view lying wholly inside the slot.
@MainActor private func reelsRailScroll(in window: UIWindow, within slot: CGRect) -> UIScrollView? {
    views(under: window).compactMap { $0 as? UIScrollView }.first { scroll in
        guard !scroll.isHidden, !(scroll is UICollectionView) else { return false }
        let frame = scroll.convert(scroll.bounds, to: window)
        return !frame.isEmpty && slot.insetBy(dx: -0.5, dy: -0.5).contains(frame)
    }
}

// MARK: - dragSeekBar

@MainActor private func dragSeekBar(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard let window = world.window else { throw world.reelsFail("dragSeekBar: nothing to drag", expected: "launchApp before this command") }
    let to = args["to"] as? Int ?? 0
    guard (0 ... 100).contains(to) else { throw world.reelsFail("dragSeekBar: to is a percent", expected: "0 to 100", actual: "\(to)") }
    let slotKey = args["key"] as? String
    let pager: ReelsPagerCollectionView?
    let count: Int
    if let slotKey {
        pager = slotPager(world, slotKey)
        count = SDKInstance.shared.inlineController.getCampaign(slotKey).flatMap { SDKInstance.shared.reelsSurface.inlineReels($0)?.count } ?? 0
    } else {
        guard let showing = SDKInstance.shared.reelsSurface.player else {
            throw world.reelsFail("dragSeekBar: the reels player is closed", expected: "an open player")
        }
        pager = fullScreenPager(world)
        count = showing.config.reels.count
    }
    guard let pager, case let .at(page) = pageOf(pager, count: count), let pageCell = cell(pager, page: page),
          let bar = elements(in: pageCell, id: "ReelSeekBar").first
    else {
        throw world.reelsFail("dragSeekBar: the page shows no seek bar", expected: "a seek bar on the page on screen", actual: "none")
    }
    let frame = window.convert(bar.accessibilityFrame, from: window.screen.coordinateSpace)
    // The bar's strip is the touch area: its frame is the strip, the finger goes down on its playhead.
    let value = (bar.accessibilityValue ?? "0 percent").split(separator: " ").first.flatMap { Double($0) } ?? 0
    let from = CGPoint(x: frame.minX + frame.width * CGFloat(value) / 100, y: frame.midY)
    let target = CGPoint(x: frame.minX + frame.width * CGFloat(to) / 100, y: frame.midY)
    // Sideways past the touch slop first, towards the target, so even a short drag is one.
    let direction: CGFloat = target.x >= from.x ? 1 : -1
    let first = CGPoint(x: min(max(from.x + direction * 40, frame.minX), frame.maxX), y: from.y)
    let finger = try TouchSynthesizer.Finger(window: window, start: from)
    TouchSynthesizer.drainRunLoop(for: 0.15)
    try finger.move(to: first)
    TouchSynthesizer.drainRunLoop(for: 0.15)
    try finger.move(to: target)
    TouchSynthesizer.drainRunLoop(for: 0.15)
    try finger.release()
    await world.settle()
}

// MARK: - assertVideoRequests, assertImpressions

@MainActor private func assertVideoRequests(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let url = (args["url"] as? String ?? "").replacingOccurrences(of: "{{TESTKIT_ASSET_ORIGIN}}", with: "https://testkit.local")
    let want = args["count"] as Any
    var got = 0
    var counts = (handed: 0, downloads: 0)
    // Downloads start off the main thread a beat after the demand: real time for the threads.
    let deadline = Date().addingTimeInterval(5)
    repeat {
        counts = YamlReelsLoads.count(of: url)
        got = max(counts.handed, counts.downloads)
        let ok = matchesWanted(got, want)
        if ok { return }
        try? await Task.sleep(nanoseconds: 20_000_000)
    } while Date() < deadline
    throw world.reelsFail(
        "\(url) was requested \(got) times", expected: "count: \(want)",
        actual: "\(got) (handed to a player \(counts.handed), downloads started \(counts.downloads))")
}

@MainActor private func assertImpressions(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let campaign = args["campaign"] as? String ?? ""
    let want = args["distinct"] as? Int ?? 0
    // Drain, as assertEvents does: flush, let the upload land, repeat until nothing new arrives.
    func trackCount() -> Int {
        world.network.logSnapshot(from: world.eventBaseline).filter { $0.endpoint == "track" }.count
    }
    var previous = -1
    for _ in 0 ..< 8 {
        SDKInstance.shared.services?.analyticsService?.flush()
        await world.settle()
        let count = trackCount()
        if count == previous { break }
        previous = count
    }
    let events = world.network.logSnapshot(from: world.eventBaseline)
        .filter { $0.endpoint == "track" }
        .flatMap { entry -> [[String: Any]] in
            guard let body = entry.body as? [String: Any], let list = body["events"] as? [[String: Any]] else { return [] }
            return list
        }
        .filter {
            ($0["event_name"] as? String) != "sdk_health" && world.isFromThisInstall($0)
                && ($0["campaign_key"] as? String) == campaign
        }
    if events.isEmpty {
        throw world.reelsFail("assertImpressions: \"\(campaign)\" sent no event", expected: "at least one event of the campaign", actual: "none")
    }
    let without = events.filter { ($0["impression_id"] as? String)?.isEmpty ?? true }
    if !without.isEmpty {
        throw world.reelsFail(
            "assertImpressions: \(without.count) event(s) of \"\(campaign)\" carry no impression_id",
            expected: "every event with an impression_id",
            actual: without.map { $0["event_name"] as? String ?? "?" }.joined(separator: ", "))
    }
    let ids = Set(events.compactMap { $0["impression_id"] as? String })
    if ids.count != want {
        throw world.reelsFail(
            "assertImpressions: \"\(campaign)\" has \(ids.count) impressions", expected: "distinct: \(want)",
            actual: "distinct: \(ids.count) (\(ids.sorted()))")
    }
}

// MARK: - setLinkMetered, assertHostScroll

/// The OS now reports the active network as metered (or not), and the slots, which poll the network every second,
/// read it from the next tick. The reels tests boot on an unmetered link.
@MainActor private func setLinkMetered(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    YamlReelsDriver.shared.link.set(metered: args["metered"] as? Bool ?? false)
    // A mounted slot reads the class on its next one-second poll: let it.
    if world.mounts.items.isEmpty == false || world.mounts.belowFold.isEmpty == false {
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        await world.settle()
    }
}

/// The host's own vertical scroll view: the largest scrollable range that is not a reels pager.
@MainActor private func hostScroll(_ world: YamlWorld) -> UIScrollView? {
    guard let window = world.window else { return nil }
    return views(under: window).compactMap { $0 as? UIScrollView }
        .filter { !($0 is ReelsPagerCollectionView) && !$0.isHidden && $0.window != nil }
        .filter { $0.contentSize.height > $0.bounds.height + 1 }
        .max { $0.contentSize.height - $0.bounds.height < $1.contentSize.height - $1.bounds.height }
}

@MainActor private func assertHostScroll(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    if args.isEmpty {
        throw world.reelsFail("assertHostScroll: nothing to check", expected: "at least one of atStart, atEnd, moved")
    }
    let driver = YamlReelsDriver.shared
    let before = driver.hostOffset
    if args["moved"] != nil, before == nil {
        throw world.reelsFail(
            "assertHostScroll: moved needs an earlier assertHostScroll step", expected: "an assertHostScroll step before this one in the test")
    }
    var offsetNow: CGFloat = 0
    try await world.reelsPoll {
        guard let host = hostScroll(world) else {
            return world.reelsFail("no scrolling host on screen", expected: "a scrollable host", actual: "none")
        }
        let top = -host.adjustedContentInset.top
        let maxOffset = host.contentSize.height - host.bounds.height + host.adjustedContentInset.bottom
        let offset = host.contentOffset.y
        offsetNow = offset
        let describe = "offset \(Int(offset)) of \(Int(maxOffset))"
        if let want = args["atStart"] as? Bool {
            let atStart = offset <= top + 1
            if atStart != want {
                return world.reelsFail("the host is \(atStart ? "" : "not ")at its start", expected: "atStart: \(want)", actual: describe)
            }
        }
        if let want = args["atEnd"] as? Bool {
            let atEnd = offset >= maxOffset - 1
            if atEnd != want {
                return world.reelsFail("the host is \(atEnd ? "" : "not ")at its end", expected: "atEnd: \(want)", actual: describe)
            }
        }
        if let want = args["moved"] as? Bool, let before {
            let moved = abs(offset - before) > 1
            if moved != want {
                return world.reelsFail(
                    "the host \(moved ? "moved" : "did not move")", expected: "moved: \(want)",
                    actual: "offset \(Int(before)) then \(Int(offset))")
            }
        }
        return nil
    }
    driver.hostOffset = offsetNow
}

// MARK: - back

/// iOS has no system back. The reels player's way out is the story layer's Escape key command (the hardware keyboard's Esc, and
/// VoiceOver's escape gesture, which close it the same way): while a reels player is open, `back` presses it. Every other
/// surface keeps the old answer: an iOS nudge never closes from back.
@MainActor func yamlBack(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard SDKInstance.shared.reelsSurface.player != nil else {
        throw YamlTestFailure(
            "unsupported on ios: iOS has no system back gesture: an iOS nudge never closes from back. " +
                "A file that needs it is iOS-specific by platform design.",
            line: world.step.line)
    }
    guard let layer = presentedStoryViewer(world),
          let escape = layer.keyCommands?.first(where: { $0.input == UIKeyCommand.inputEscape })
    else {
        throw world.reelsFail("back: the reels player has no Escape key command", expected: "a presented story layer with Esc", actual: "none")
    }
    guard let action = escape.action else {
        throw world.reelsFail("back: the Escape key command has no action", expected: "an action", actual: "nil")
    }
    guard UIApplication.shared.sendAction(action, to: layer, from: nil, for: nil) else {
        throw world.reelsFail("back: the player did not take the Escape key", expected: "the key command to run", actual: "not handled")
    }
    await world.settle()
}
