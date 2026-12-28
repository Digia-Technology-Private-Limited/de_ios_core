import AVFoundation
import AVKit
import Foundation
import UIKit
import DigiaVideoEngine
@testable import DigiaEngage

/// Story-video commands: holds, rotation control and the player log. Mirrors
/// the Flutter/Android story drivers.
///
/// The strip's thumbnail videos and the viewer play on real AVPlayers here
/// (only their pixels are frozen for goldens), so the log below samples what
/// the SDK asked them to do the way `InlinePlayerWatch` does for the
/// hand-written tests: every player ever seen, where its playhead was when
/// it started playing, and whether it has left the screen.
let yamlStoryVideoHandlers: [String: YamlHandler] = [
    "hold": holdStory,
    "playThumbnails": playThumbnails,
    "endVideo": endVideo,
    "assertStoryViewer": assertStoryViewer,
    "failVideo": failVideo,
    "stallVideos": stallVideos,
    "assertVideo": assertVideo,
    "assertMedia": assertMedia,
    "assertStoryCache": assertStoryCache,
    "tapCanvasVideoControl": tapCanvasVideoControl,
    "assertCanvasVideo": assertCanvasVideo,
    "rebufferVideos": { world, args in
        _ = try world.sdk
        YamlFakePlayer.setRebuffering(args["on"] as? Bool ?? false)
        await world.settle()
    },
    // The fakes hold the decoders (`YamlFakePlayer.decoderCapacity`): an item made beyond the limit fails with
    // AVFoundation's decoder-busy error, which the engine and the floater handle as on a phone.
    "setVideoDecoders": { world, args in
        _ = try world.sdk
        guard let capacity = args["capacity"] as? Int, capacity >= 0 else {
            throw YamlTestFailure("setVideoDecoders needs a capacity of 0 or more", line: world.step.line)
        }
        YamlFakePlayer.setDecoderCapacity(capacity)
    },
    // The OS takes a playing video's decoder: its item fails with AVFoundation's decoder error.
    "evictVideo": { world, args in
        _ = try world.sdk
        var playing = YamlFakePlayer.launched.filter { $0.rate > 0 }
        let campaign = args["campaign"] as? String
        if let campaign {
            // The player of the campaign's video: a fake whose item was made for a video file the campaign names.
            guard let body = world.campaigns.first(where: { $0["campaignKey"] as? String == campaign }) else {
                throw YamlTestFailure(
                    "evictVideo: no campaign \"\(campaign)\"", expected: "a campaign mockApi served",
                    line: world.step.line)
            }
            let files = Set(yamlVideoURLs(in: body).map(yamlVideoFileName))
            playing = playing.filter { $0.sourceURL.map { files.contains(yamlVideoFileName($0)) } ?? false }
        }
        guard let player = playing.max(by: { $0.startedAt < $1.startedAt }) else {
            throw YamlTestFailure(
                "evictVideo: no playing video\(campaign.map { " for \"\($0)\"" } ?? "")",
                expected: "a playing video",
                actual: "playing: \(YamlFakePlayer.launched.filter { $0.rate > 0 }.map { $0.sourceURL ?? "?" })",
                line: world.step.line)
        }
        player.loseDecoder()
        await world.settle()
    },
    "mockPoster": { _, _ in
        throw YamlTestFailure(
            "mockPoster is not supported on iOS",
            expected: "a stack that cuts posters through a mockable channel",
            actual: "file-loaded videos, with no poster seam to mock")
    },
    "assertPoster": { _, _ in
        throw YamlTestFailure(
            "assertPoster is not supported on iOS",
            expected: "a stack that cuts posters through a mockable channel",
            actual: "file-loaded videos, with no poster seam to observe")
    },
]

/// Every video URL a campaign body names (strings ending in a video extension), as Android's `videoUrlsOf`.
private func yamlVideoURLs(in json: Any?) -> [String] {
    switch json {
    case let object as [String: Any]: return object.values.flatMap(yamlVideoURLs)
    case let array as [Any]: return array.flatMap(yamlVideoURLs)
    case let string as String:
        return string.range(of: #"\.(mp4|m3u8|webm|mov)(\?.*)?$"#, options: .regularExpression) != nil ? [string] : []
    default: return []
    }
}

/// A video URL's file name, without its query.
private func yamlVideoFileName(_ url: String) -> String {
    String(url.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        .split(separator: "/").last.map(String.init) ?? url
}

/// Every story-video turn the running test has seen, sampled from the live
/// view hierarchy. Held strongly: an `ObjectIdentifier` of a released player
/// could be reused by the next one.
final class YamlStoryVideos {
    final class Entry {
        init(_ player: AVPlayer, epoch: Int, viewer: Bool) {
            self.player = player
            self.epoch = epoch
            self.viewer = viewer
        }
        let player: AVPlayer
        /// Which turn of the player this is (`YamlFakePlayer.turnEpoch`): the
        /// engine's pool hands one player to several videos in a row, and each
        /// new turn is the next video's entry.
        let epoch: Int
        var startMs: Int?
        var everPlayed = false
        var gone = false
        var viewer = false
    }
    var seen: [Entry] = []
}

/// Every canvas-video turn the running test has seen, sampled from the
/// live view hierarchy like the story log. A canvas card renders through the
/// engine's `MediaVideo`; a card with controls puts its player in an
/// `AVPlayerViewController`, which the walk below finds. Play, pause and
/// restart are read off the player's own state.
final class YamlCanvasVideos {
    final class Entry {
        init(_ player: AVPlayer, epoch: Int) {
            self.player = player
            self.epoch = epoch
        }
        let player: AVPlayer
        let epoch: Int
        var startMs: Int?
        var everPlayed = false
        var playing = false
        var gone = false
    }
    var seen: [Entry] = []
}

/// Merges the canvas video turns on screen into the World's canvas log.
/// Canvas video renders in an AVPlayerViewController, not in a layer-hosting
/// view, so the story walk never sees it.
@MainActor func scanCanvasPlayers(_ world: YamlWorld) {
    guard let window = world.window else { return }
    var found: [(player: AVPlayer, epoch: Int)] = []
    func walk(_ vc: UIViewController?) {
        guard let vc else { return }
        if let playerVC = vc as? AVPlayerViewController, let player = playerVC.player {
            found.append((player, (player as? YamlFakePlayer)?.turnEpoch ?? 0))
        }
        for child in vc.children { walk(child) }
        walk(vc.presentedViewController)
    }
    walk(window.rootViewController)
    // A card that left the screen and came back on the same player and turn
    // (the view remounted) is a new entry: the gone one stays released.
    for live in found
    where !world.canvasVideos.seen.contains(where: {
        $0.player === live.player && $0.epoch == live.epoch && !$0.gone
    }) {
        world.canvasVideos.seen.append(YamlCanvasVideos.Entry(live.player, epoch: live.epoch))
    }
    for entry in world.canvasVideos.seen where !entry.gone {
        let live = found.first { $0.player === entry.player }
        if let live, live.epoch == entry.epoch {
            if entry.player.rate > 0 {
                entry.everPlayed = true
                entry.playing = true
                if entry.startMs == nil {
                    let seconds = entry.player.currentTime().seconds
                    entry.startMs = seconds.isFinite
                        ? Int((seconds * 1000).rounded()) : 0
                }
            } else {
                entry.playing = false
            }
        } else {
            // Left the screen, or the player went on to a newer turn.
            entry.gone = true
        }
    }
}

/// Merges the players on screen into the World's story log. An entry is one
/// turn of one player: the engine's pool hands one player to several videos
/// in a row, and each new turn — a play that follows a seek
/// (`YamlFakePlayer.turnEpoch`) — is the next video's entry. An entry whose
/// player is no longer on screen, or whose player has moved to a newer turn,
/// has left.
@MainActor func scanStoryPlayers(_ world: YamlWorld) {
    guard let window = world.window else { return }
    var found: [(player: AVPlayer, epoch: Int, viewer: Bool)] = []
    func walk(_ view: UIView) {
        // The engine's bare video layer host (`MediaVideo`'s PlayerLayerView):
        // story pages, rail tiles and other surfaces without controls. A
        // canvas card with controls is an AVPlayerViewController and belongs
        // to the canvas log instead.
        if view is PlayerLayerView,
           let player = (view.layer as? AVPlayerLayer)?.player
        {
            let epoch = (player as? YamlFakePlayer)?.turnEpoch ?? 0
            let frame = view.convert(view.bounds, to: window)
            let viewer = frame.width >= window.bounds.width * 0.9
            if let index = found.firstIndex(where: { $0.player === player }) {
                // One player under two layers (a tile and the viewer page it
                // was handed to): the widest reads as the viewer.
                if viewer { found[index].viewer = true }
            } else {
                found.append((player, epoch, viewer))
            }
        }
        for subview in view.subviews { walk(subview) }
    }
    walk(window)
    for live in found
    where !world.storyVideos.seen.contains(where: {
        $0.player === live.player && $0.epoch == live.epoch
    }) {
        world.storyVideos.seen.append(
            YamlStoryVideos.Entry(live.player, epoch: live.epoch, viewer: live.viewer))
    }
    for entry in world.storyVideos.seen {
        let live = found.first { $0.player === entry.player }
        if let live, live.epoch == entry.epoch {
            if entry.player.rate > 0 {
                entry.everPlayed = true
                if entry.startMs == nil {
                    let seconds = entry.player.currentTime().seconds
                    if seconds.isFinite {
                        entry.startMs = Int((seconds * 1000).rounded())
                    }
                }
            }
        } else {
            entry.gone = true
        }
    }
}

/// A finger pressing down at a point on the screen and resting there for the
/// duration, then lifting. A hold is not a tap: letting go never turns the page.
@MainActor private func holdStory(_ world: YamlWorld, _ args: [String: Any]) async throws {
    guard let window = world.window,
          let point = args["point"] as? String,
          let duration = args["for"] as? YamlDuration
    else {
        throw YamlTestFailure(
            "hold needs point and for",
            expected: #"hold: { point: "x%,y%", for: 5s }"#,
            actual: "\(args)",
            line: world.step.line)
    }
    let pt = try pointOnScreen(point, in: window)
    let ms = Int64(duration.milliseconds)
    if SDKInstance.shared.reelsSurface.player != nil {
        // The reels long press (0.3 s) only fires ~0.75 s after touch-down inside the pager's scroll view (measured: a 0.6 s
        // press reads as a tap, which toggles the pause), so the finger rests a second of real time, however short the
        // virtual hold the test asks for.
        world.time.advance(byMs: ms)
        await world.clock.advance(byNanoseconds: UInt64(max(0, ms)) * 1_000_000)
        try TouchSynthesizer.press(at: pt, in: window, for: 1.0)
        return
    }
    let finger = try TouchSynthesizer.Finger(window: window, start: pt)
    try finger.move(to: pt)
    world.time.advance(byMs: ms)
    await world.clock.advance(byNanoseconds: UInt64(max(0, ms)) * 1_000_000)
    // SwiftUI's long press (0.3 s) runs on real time: a hold that lets go at once reads as a tap.
    try await Task.sleep(nanoseconds: 350_000_000)
    try finger.release()
}

/// Story strip thumbnail videos play for real from here on, instead of
/// staying frozen on their placeholder, so a rotation test can end and fail
/// them. Viewer videos always play. Reset by every launch.
@MainActor private func playThumbnails(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    scanStoryPlayers(world)
    StoryRailState.thumbnailPlaybackDisabledForTesting = false
    // A rail already on screen re-reads the flag and starts its rotation now.
    await world.settle()
}

/// Every currently-playing story video ends now, as if it ran to its
/// duration: the strip hands over to the next video, a viewer page moves the
/// story on. A step error when no story video is playing.
@MainActor private func endVideo(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    scanStoryPlayers(world)
    scanCanvasPlayers(world)
    // The ready gate below waits for a playing video with a known duration, so
    // a seek lands near its end. Canvas players never load in tests (their
    // durations stay unknown), so a canvas-only end skips the wait: the end
    // notification below drives their loop wiring directly.
    let canvasLive = world.canvasVideos.seen.filter { !$0.gone }
    if world.storyVideos.seen.filter({ !$0.gone && $0.player.rate > 0 }).isEmpty && !canvasLive.isEmpty {
        for entry in canvasLive {
            endCanvasVideo(entry)
        }
        await world.settle()
        return
    }
    // After a foreground return the player rebuffers with no duration yet and
    // seeking it is a no-op (inlineRunOut guards on a numeric duration), so
    // wait for a known duration first.
    let readyDeadline = Date().addingTimeInterval(5)
    var ready = false
    while !ready, Date() <= readyDeadline {
        scanStoryPlayers(world)
        ready = world.storyVideos.seen.contains {
            !$0.gone && $0.player.rate > 0 && ($0.player.currentItem?.duration.isNumeric ?? false)
        }
        if !ready { try? await Task.sleep(nanoseconds: 15_000_000) }
    }
    scanStoryPlayers(world)
    let playing = world.storyVideos.seen.filter { !$0.gone && $0.player.rate > 0 }
    if playing.isEmpty {
        throw YamlTestFailure(
            "no story video playing",
            expected: "a playing story video to end",
            actual: "none",
            line: world.step.line)
    }
    for entry in playing { await inlineRunOut(entry.player) }
    // The seek puts the playhead 150 ms before the end; the inline viewer
    // reports the end only once playback actually gets there, in real time.
    // A looping canvas card restarts instead of ending, as platform looping
    // does; the rest stay ended.
    for entry in world.canvasVideos.seen where !entry.gone && entry.playing {
        endCanvasVideo(entry)
    }
    ComponentTestHost.drainRunLoop(for: 0.45)
    await world.settle()
}

/// Every currently-playing story video breaks now, as the engine reports a
/// failure of `kind` (decode, network, decoderBusy), through the SDK's
/// test-only `MediaVideoTestFaults` seam; a network failure also leaves the
/// player waiting for data. A step error when none is playing.
@MainActor private func failVideo(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let kind: MediaVideoTestFaults.Kind
    switch args["kind"] as? String ?? "decode" {
    case "decode": kind = .decode
    case "network": kind = .network
    case "decoderBusy": kind = .decoderBusy
    case let other:
        throw YamlTestFailure(
            "unknown failVideo kind",
            expected: "decode | network | decoderBusy",
            actual: other,
            line: world.step.line)
    }
    scanStoryPlayers(world)
    if world.storyVideos.seen.filter({ !$0.gone && $0.player.rate > 0 }).isEmpty {
        throw YamlTestFailure(
            "no story video playing",
            expected: "a playing story video to fail",
            actual: "none",
            line: world.step.line)
    }
    let playing = world.storyVideos.seen.filter { !$0.gone && $0.player.rate > 0 }
    MediaVideoTestFaults.fail.send(kind)
    // A dropped network also starves the player, as a real one waits for data:
    // the engine holds a video past its first frame through the drop (rule 11)
    // and the story reads the wait, not a failure.
    if kind == .network {
        for entry in playing { (entry.player as? YamlFakePlayer)?.stallForNetwork() }
    }
    ComponentTestHost.drainRunLoop(for: 0.1)
    await world.settle()
}

/// Ends one canvas video the way its end-of-item would: a looped card
/// restarts through its observer (as the harness probe's playToEnd does) and
/// stays playing; the rest end here.
@MainActor private func endCanvasVideo(_ entry: YamlCanvasVideos.Entry) {
    entry.playing = false
    if let item = entry.player.currentItem {
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
    }
}

/// Whether the full-screen story viewer is open, as distinct from the strip
/// that stays on its slot behind it. The viewer is the view controller
/// presented over the app (an inline viewer is also tracked in the SDK, a
/// canvas viewer only by its presentation). Polls, as presenting and
/// dismissing both animate.
@MainActor private func assertStoryViewer(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard let want = args["open"] as? Bool else {
        throw YamlTestFailure(
            "assertStoryViewer needs open",
            expected: "assertStoryViewer: { open: true }",
            actual: "\(args)",
            line: world.step.line)
    }
    let deadline = Date().addingTimeInterval(8)
    var open = presentedStoryViewer(world) != nil
    while open != want, Date() <= deadline {
        try? await Task.sleep(nanoseconds: 15_000_000)
        open = presentedStoryViewer(world) != nil
    }
    if open != want {
        throw YamlTestFailure(
            "the story viewer is \(open ? "open" : "closed")",
            expected: "open: \(want)",
            actual: "open: \(open)",
            line: world.step.line)
    }
}

/// The view controller presented over the app, when the story viewer is up.
@MainActor func presentedStoryViewer(_ world: YamlWorld) -> UIViewController? {
    guard let window = world.window else { return nil }
    var top = window.rootViewController
    while let presented = top?.presentedViewController { top = presented }
    return top === window.rootViewController ? nil : top
}

/// Where the story viewer lays a control out: the call-to-action sits full
/// width less 24 pt each side, 20 pt above the bottom safe area; the chrome
/// buttons sit in a row of 48 pt targets 8 pt apart, inset by the indicator's
/// horizontal padding, 12 pt under the indicator (position 0 is the close
/// button when it shows, the mute button sits left of it).
@MainActor func storyViewerTapPoint(_ window: UIWindow, label: String?, hasText: Bool) -> CGPoint? {
    guard SDKInstance.shared.controller.activeStoryOverlay != nil else { return nil }
    if hasText {
        return CGPoint(
            x: window.bounds.midX,
            y: window.bounds.height - window.safeAreaInsets.bottom - 20 - 21)
    }
    let position: Int
    switch label {
    case "Close story": position = 0
    case "Mute story", "Unmute story": position = 1
    default: return nil
    }
    guard let overlay = SDKInstance.shared.controller.activeStoryOverlay else { return nil }
    let indicator = overlay.config.indicator
    let x = window.bounds.width - CGFloat(indicator.horizontalPadding) - 24 - CGFloat(position) * (48 + 8)
    let y = window.safeAreaInsets.top + CGFloat(indicator.topPadding + CGFloat(indicator.height)) + 12 + 24
    return CGPoint(x: x, y: y)
}

/// What the test's video stand-ins saw since launch: the ordered list of
/// playhead offsets every player started from, how many started playing and
/// left, how many play now, and whether the story viewer's current video
/// plays muted. Polls until the expectation holds, so a video that starts a
/// beat after the step still counts.
@MainActor private func assertVideo(_ world: YamlWorld, _ allArgs: [String: Any]) async throws {
    _ = try world.sdk
    var args = allArgs
    // Splash tests only: how many players the splash created in splash mode (the engine's own, unpooled).
    if let want = args.removeValue(forKey: "splash") {
        try requireSplashTest(world, "assertVideo splash")
        let deadline = Date().addingTimeInterval(3)
        var count = scanSplashVideos(world)
        while !matchesVideoValue(want, count), Date() <= deadline {
            try? await Task.sleep(nanoseconds: 15_000_000)
            count = scanSplashVideos(world)
        }
        if !matchesVideoValue(want, count) {
            throw YamlTestFailure(
                "splash video players created: \(count)", expected: "\(want)", actual: "\(count)",
                line: world.step.line)
        }
        if args.isEmpty { return }
    }
    if args.isEmpty {
        throw YamlTestFailure(
            "assertVideo: nothing to check",
            expected: "one of starts, played, released, playing, muted",
            line: world.step.line)
    }
    func snapshot() -> (starts: [Int], played: Int, released: Int, playing: Int, muted: Bool?) {
        scanStoryPlayers(world)
        scanCanvasPlayers(world)
        let seen = world.storyVideos.seen
        let canvas = world.canvasVideos.seen
        let starts = seen.compactMap(\.startMs) + canvas.compactMap(\.startMs)
        let played = seen.filter(\.everPlayed).count + canvas.filter(\.everPlayed).count
        let released = seen.filter(\.gone).count + canvas.filter(\.gone).count
        let playing = seen.filter { !$0.gone && $0.player.rate > 0 }.count
            + canvas.filter { !$0.gone && $0.playing }.count
        let viewer = seen.filter { $0.viewer && !$0.gone }.last.map { $0.player }
            ?? canvas.filter { !$0.gone }.last.map { $0.player }
            ?? seen.filter { !$0.gone }.last.map { $0.player }
        return (starts, played, released, playing, viewer?.isMuted)
    }
    func count(_ snap: (starts: [Int], played: Int, released: Int, playing: Int, muted: Bool?), _ name: String) -> Int {
        switch name {
        case "played": return snap.played
        case "released": return snap.released
        default: return snap.playing
        }
    }
    func holds(_ snap: (starts: [Int], played: Int, released: Int, playing: Int, muted: Bool?)) -> Bool {
        if let want = args["starts"] {
            guard let list = want as? [Any], list.count == snap.starts.count,
                  zip(list, snap.starts).allSatisfy({ matchesVideoValue($0, $1) })
            else { return false }
        }
        for name in ["played", "released", "playing"] {
            if let want = args[name], !matchesVideoValue(want, count(snap, name)) {
                return false
            }
        }
        if let want = args["muted"] as? Bool, snap.muted != want { return false }
        return true
    }
    // Poll: a video the step before started may take a beat to play.
    let deadline = Date().addingTimeInterval(3)
    var snap = snapshot()
    while !holds(snap), Date() <= deadline {
        try? await Task.sleep(nanoseconds: 15_000_000)
        snap = snapshot()
    }
    if holds(snap) { return }
    if let want = args["starts"], !holds(snap) {
            throw YamlTestFailure(
                "story videos started from \(snap.starts)",
                expected: "\(want)",
                actual: "\(snap.starts)",
                line: world.step.line)
        }
        for name in ["played", "released", "playing"] {
            if let want = args[name], !matchesVideoValue(want, count(snap, name)) {
                throw YamlTestFailure(
                    "story videos \(name): \(count(snap, name))",
                    expected: "\(want)",
                    actual: "\(count(snap, name))",
                    line: world.step.line)
            }
        }
        if let want = args["muted"] as? Bool, snap.muted != want {
            throw YamlTestFailure(
                "the story viewer video plays \(snap.muted.map { $0 ? "muted" : "with sound" } ?? "nowhere")",
                expected: "muted: \(want)",
                actual: "muted: \(snap.muted.map(String.init(describing:)) ?? "none")",
                line: world.step.line)
        }
}

/// Whether a produced video value satisfies the YAML expectation: a value
/// matcher map or an exact number.
private func matchesVideoValue(_ want: Any, _ got: Int) -> Bool {
    if let matcher = YamlMatch.valueMatcher(want) {
        return YamlMatch.matchValue(matcher, NSNumber(value: got), present: true)
    }
    if let number = want as? NSNumber { return number.intValue == got }
    return false
}

private func pointOnScreen(_ point: String, in window: UIWindow) throws -> CGPoint {
    guard let match = try NSRegularExpression(pattern: #"^\s*(\d+(?:\.\d+)?)%\s*,\s*(\d+(?:\.\d+)?)%\s*$"#)
        .firstMatch(in: point, range: NSRange(point.startIndex..., in: point)),
        let xRange = Range(match.range(at: 1), in: point),
        let yRange = Range(match.range(at: 2), in: point),
        let x = Double(point[xRange]), let y = Double(point[yRange])
    else {
        throw YamlTestFailure(
            "bad point",
            expected: "\"x%,y%\", e.g. \"50%,90%\"",
            actual: point)
    }
    let size = window.bounds.size
    return CGPoint(x: size.width * x / 100, y: size.height * y / 100)
}

/// While stalled, the fake origin answers no video request (they wait, as
/// against a stalled origin); false answers every waiting one in order. Lets
/// a test move past a page whose video is still on the way.
@MainActor private func stallVideos(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard let stall = args["stall"] as? Bool else {
        throw YamlTestFailure(
            "stallVideos needs stall",
            expected: "stallVideos: { stall: true }",
            actual: "\(args)",
            line: world.step.line)
    }
    YamlTestkitVideoURLProtocol.hold(stall)
    if !stall { await world.settle() }
}

/// What the SDK asked the fake origin for since launch, in arrival order:
/// every video download `YamlTestkitVideoURLProtocol` saw start. Read at the
/// server boundary, never from the SDK's cache. Polls, as downloads start off
/// the main thread a beat after the demand.
@MainActor private func assertMedia(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    if args.isEmpty {
        throw YamlTestFailure(
            "assertMedia: nothing to check",
            expected: "one of requests, count",
            line: world.step.line)
    }
    func matches(_ want: Any, _ got: Any) -> Bool {
        if let matcher = YamlMatch.valueMatcher(want) {
            return YamlMatch.matchValue(matcher, got, present: true)
        }
        if let number = want as? NSNumber, let count = got as? Int { return number.intValue == count }
        return (want as? String) == (got as? String)
    }
    func failure(_ got: [String]) -> YamlTestFailure? {
        if let want = args["count"], !matches(want, got.count) {
            return YamlTestFailure(
                "video downloads: \(got)", expected: "count: \(want)", actual: "\(got.count)",
                line: world.step.line)
        }
        if let want = args["requests"] {
            let list = want as? [Any] ?? []
            if list.count != got.count || !zip(list, got).allSatisfy({ matches($0, $1) }) {
                return YamlTestFailure(
                    "video downloads: \(got)", expected: "\(list)", actual: "\(got)",
                    line: world.step.line)
            }
        }
        return nil
    }
    let deadline = Date().addingTimeInterval(5)
    var error = failure(YamlTestkitVideoURLProtocol.requests)
    while error != nil, Date() <= deadline {
        try? await Task.sleep(nanoseconds: 15_000_000)
        error = failure(YamlTestkitVideoURLProtocol.requests)
    }
    if let error { throw error }
}

/// Every listed video has its head kept in the SDK's range cache (its
/// content info is stored), so a test can wait out the rail's warm before
/// moving on. Polls in real time, as the warm runs off the main thread.
@MainActor private func assertStoryCache(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    guard let want = (args["cached"] as? [Any])?.compactMap({ $0 as? String }) else {
        throw YamlTestFailure(
            "assertStoryCache needs cached",
            expected: "assertStoryCache: { cached: [url] }",
            actual: "\(args)",
            line: world.step.line)
    }
    let store = MediaServices.current.videoStore
    var missing = want
    let deadline = Date().addingTimeInterval(5)
    repeat {
        var still: [String] = []
        for raw in want {
            guard let url = URL(string: raw), await store.contentInfo(for: url) != nil else {
                still.append(raw)
                continue
            }
        }
        missing = still
        if missing.isEmpty { return }
        try? await Task.sleep(nanoseconds: 15_000_000)
    } while Date() <= deadline
    throw YamlTestFailure(
        "story videos not kept: \(missing)",
        expected: "cached: \(want)",
        actual: "missing: \(missing)",
        line: world.step.line)
}

/// Finds the `AVPlayerViewController` rendered for a canvas `digia/videoPlayer`
/// with `showControls: true` and triggers play, pause, or native AVKit fullscreen.
@MainActor private func tapCanvasVideoControl(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let slot = args["slot"] as? String ?? ""
    let action = args["action"] as? String ?? ""
    guard world.mounts.slotMounted(slot) else {
        throw YamlTestFailure(
            "no slot \"\(slot)\" is mounted",
            expected: "mountSlot before tapCanvasVideoControl",
            line: world.step.line)
    }
    guard let window = world.window else {
        throw YamlTestFailure("tapCanvasVideoControl: no window", line: world.step.line)
    }
    func findPlayerVCs(_ vc: UIViewController?) -> [AVPlayerViewController] {
        guard let vc else { return [] }
        var out: [AVPlayerViewController] = []
        if let p = vc as? AVPlayerViewController { out.append(p) }
        for child in vc.children { out.append(contentsOf: findPlayerVCs(child)) }
        if let presented = vc.presentedViewController { out.append(contentsOf: findPlayerVCs(presented)) }
        return out
    }
    // A video whose player was taken shows its still with a play glyph and no player controls: play taps the glyph.
    if action == "play", canvasPlayer(world, slot: slot, in: window) == nil,
       let glyph = lostStillGlyph(world, slot: slot, in: window)
    {
        let frame = glyph.accessibilityFrame
        try TouchSynthesizer.tap(at: window.convert(CGPoint(x: frame.midX, y: frame.midY), from: nil), in: window)
        await world.settle()
        return
    }
    guard let playerVC = findPlayerVCs(window.rootViewController).last, let player = playerVC.player else {
        throw YamlTestFailure(
            "no canvas AVPlayerViewController found in slot \"\(slot)\"",
            expected: "a visible digia/videoPlayer with showControls: true",
            line: world.step.line)
    }
    switch action {
    case "mute", "unmute":
        // AVKit's own mute button sets the player's isMuted, as this does; the player in this slot, not the last one.
        guard let slotPlayer = canvasPlayer(world, slot: slot, in: window) else {
            throw YamlTestFailure(
                "no canvas video player found in slot \"\(slot)\"",
                expected: "a visible digia/videoPlayer with showControls: true",
                line: world.step.line)
        }
        // As on the other stacks, the control offers only the state the video is not in.
        let offers = slotPlayer.isMuted ? "Unmute" : "Mute"
        let wanted = action == "mute" ? "Mute" : "Unmute"
        if offers != wanted {
            throw YamlTestFailure(
                "the mute control in slot \"\(slot)\" offers \"\(offers)\"",
                expected: "a control that offers \"\(wanted)\"", actual: offers, line: world.step.line)
        }
        slotPlayer.isMuted = action == "mute"
        await world.settle()
    case "pause":
        player.pause()
        await world.settle()
    case "play":
        player.play()
        await world.settle()
    case "fullscreen":
        // Locate and tap the real AVKit fullscreen button, revealing the playback
        // controls first only when they are hidden. Never by a tap on the video's
        // centre: AVKit toggles playback on a centre tap
        // (`_togglePlaybackForCenterTapGesture`), which would pause the video
        // before full screen is entered.
        func findFullscreenButton(in view: UIView) -> UIControl? {
            if let control = view as? UIControl, !control.isHidden, control.alpha > 0.01 {
                let label = (control.accessibilityLabel ?? "").lowercased()
                let id = (control.accessibilityIdentifier ?? "").lowercased()
                if label.contains("full screen") || label.contains("fullscreen") || id.contains("fullscreen") {
                    return control
                }
            }
            for sub in view.subviews {
                if let found = findFullscreenButton(in: sub) { return found }
            }
            return nil
        }
        if findFullscreenButton(in: playerVC.view) == nil {
            let frame = playerVC.view.convert(playerVC.view.bounds, to: window)
            if !frame.isEmpty {
                try? TouchSynthesizer.tap(
                    at: CGPoint(x: frame.midX, y: frame.minY + frame.height * 0.15), in: window)
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        if let btn = findFullscreenButton(in: playerVC.view) {
            let btnFrame = btn.convert(btn.bounds, to: window)
            if !btnFrame.isEmpty {
                try TouchSynthesizer.tap(at: CGPoint(x: btnFrame.midX, y: btnFrame.midY), in: window)
            } else {
                btn.sendActions(for: .touchUpInside)
            }
            // Wait for AVFullScreenViewController presentation & MediaHostCoverProbe 0.2s poll.
            try? await Task.sleep(nanoseconds: 450_000_000)
            await world.settle()
        } else {
            // Collect labels for diagnostics so we never fake fullscreen!
            var labels: [String] = []
            func collect(_ v: UIView) {
                if let c = v as? UIControl {
                    labels.append("\(type(of: c))(label=\(c.accessibilityLabel ?? "nil"),id=\(c.accessibilityIdentifier ?? "nil"))")
                }
                v.subviews.forEach(collect)
            }
            collect(playerVC.view)
            throw YamlTestFailure(
                "AVKit fullscreen button not found in AVPlayerViewController",
                expected: "a fullscreen UIControl inside AVPlayerViewController",
                actual: "controls=\(labels)",
                line: world.step.line)
        }
    default:
        throw YamlTestFailure(
            "tapCanvasVideoControl: unknown action \"\(action)\"",
            expected: "play, pause, fullscreen, mute or unmute",
            actual: action,
            line: world.step.line)
    }
}

/// The player of the `AVPlayerViewController` drawn inside the mounted [slot] (its centre inside the slot's frame), or nil.
@MainActor private func canvasPlayer(_ world: YamlWorld, slot: String, in window: UIWindow) -> AVPlayer? {
    guard let slotView = YamlWorld.find(in: window, where: { YamlWorld.identifier(of: $0) == "slot:\(slot)" }),
          !slotView.accessibilityFrame.isEmpty
    else { return nil }
    let slotFrame = window.convert(slotView.accessibilityFrame, from: window.screen.coordinateSpace)
    func walk(_ vc: UIViewController?) -> [AVPlayerViewController] {
        guard let vc else { return [] }
        var out: [AVPlayerViewController] = []
        if let p = vc as? AVPlayerViewController { out.append(p) }
        for child in vc.children { out += walk(child) }
        return out + walk(vc.presentedViewController)
    }
    return walk(window.rootViewController).last { playerVC in
        guard playerVC.player != nil, playerVC.view.window === window else { return false }
        let frame = playerVC.view.convert(playerVC.view.bounds, to: window)
        return slotFrame.contains(CGPoint(x: frame.midX, y: frame.midY))
    }?.player
}

/// Whether the mounted [slot] shows the "Play video" glyph a canvas video draws once its player was taken.
@MainActor private func slotShowsLostStill(_ world: YamlWorld, slot: String, in window: UIWindow) -> Bool {
    lostStillGlyph(world, slot: slot, in: window) != nil
}

/// The "Play video" glyph of [slot]'s lost still, if it shows one.
@MainActor private func lostStillGlyph(_ world: YamlWorld, slot: String, in window: UIWindow) -> NSObject? {
    guard let slotView = YamlWorld.find(in: window, where: { YamlWorld.identifier(of: $0) == "slot:\(slot)" }),
          !slotView.accessibilityFrame.isEmpty
    else { return nil }
    let slotFrame = slotView.accessibilityFrame
    return YamlWorld.findAll(in: window, where: { $0.accessibilityLabel == "Play video" }).first { glyph in
        slotFrame.contains(CGPoint(x: glyph.accessibilityFrame.midX, y: glyph.accessibilityFrame.midY))
    }
}

/// The embedded `digia/videoPlayer` in [slot]: whether it plays now and whether it plays muted. Polls, as a play the
/// step before asked for reports a beat later.
@MainActor private func assertCanvasVideo(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    let slot = args["slot"] as? String ?? ""
    let wantPlaying = args["playing"] as? Bool
    let wantMuted = args["muted"] as? Bool
    if wantPlaying == nil && wantMuted == nil {
        throw YamlTestFailure(
            "assertCanvasVideo: nothing to check", expected: "playing or muted", line: world.step.line)
    }
    guard world.mounts.slotMounted(slot), let window = world.window else {
        throw YamlTestFailure(
            "no slot \"\(slot)\" is mounted", expected: "a mountSlot before this step", line: world.step.line)
    }
    // No player counts as not playing only while the slot shows the lost-still play glyph; an empty slot is no video.
    func state() -> (playing: Bool, muted: Bool)? {
        if let player = canvasPlayer(world, slot: slot, in: window) { return (player.rate > 0, player.isMuted) }
        return slotShowsLostStill(world, slot: slot, in: window) ? (false, false) : nil
    }
    func holds(_ got: (playing: Bool, muted: Bool)?) -> Bool {
        guard let got else { return false }
        if canvasPlayer(world, slot: slot, in: window) == nil { return wantPlaying == false && wantMuted == nil }
        return (wantPlaying.map { $0 == got.playing } ?? true) && (wantMuted.map { $0 == got.muted } ?? true)
    }
    let deadline = Date().addingTimeInterval(3)
    var got = state()
    while !holds(got), Date() <= deadline {
        try? await Task.sleep(nanoseconds: 15_000_000)
        got = state()
    }
    if holds(got) { return }
    throw YamlTestFailure(
        "canvas video in slot \"\(slot)\"",
        expected: [wantPlaying.map { "playing: \($0)" }, wantMuted.map { "muted: \($0)" }]
            .compactMap { $0 }.joined(separator: ", "),
        actual: got.map { "playing: \($0.playing), muted: \($0.muted)" } ?? "no canvas video in slot",
        line: world.step.line)
}

/// The splash-mode video players seen this launch: each `SplashVideoSurface` makes one `SplashPlayerView`. A view is
/// kept once seen, so a splash that has left still counts the players it made.
@MainActor private func scanSplashVideos(_ world: YamlWorld) -> Int {
    func walk(_ view: UIView) {
        if let player = view as? SplashPlayerView,
           !world.splash.seenVideos.contains(where: { $0 === player })
        {
            world.splash.seenVideos.append(player)
        }
        view.subviews.forEach(walk)
    }
    for window in world.splashWindows { walk(window) }
    return world.splash.seenVideos.count
}
