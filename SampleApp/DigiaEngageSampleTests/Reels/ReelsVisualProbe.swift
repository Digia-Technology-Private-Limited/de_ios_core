import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

extension HostedUITests {
/// A MEASUREMENT HARNESS for the reels page (reels plan I6, manual visual check), not a regression test: skipped unless
/// `DIGIA_REELS_VISUAL=<scenario>` is in the test runner's environment
/// (`TEST_RUNNER_DIGIA_REELS_VISUAL=poster xcodebuild test -only-testing:DigiaEngageSampleTests/HostedUITests/ReelsVisualProbe ...`).
/// It shows the real player in the sample app's window on the visible simulator, writes PNGs of the screen to
/// `DIGIA_REELS_OUT` and prints `[REELS-VIS]` lines. `DIGIA_REELS_HOLD=<seconds>` keeps the player up afterwards so a
/// touch driver (Maestro) can use it. Scenarios: `poster` (poster, then the first frame, with the luminance of the screen
/// every 40 ms), `failure` (`DIGIA_REELS_URL`, a link that answers 404), `offline` (a link that never connects: the
/// spinner stays), `chrome` (the SDK's own close and mute, then a chrome that brings its own close, a bottom call to
/// action above the seek bar).
@Suite("Reels visual probe", .serialized, .tags(.component, .media))
@MainActor
struct ReelsVisualProbe {
    private static let env = ProcessInfo.processInfo.environment
    private nonisolated static let scenario = ProcessInfo.processInfo.environment["DIGIA_REELS_VISUAL"]

    private var out: String {
        let folder = Self.env["DIGIA_REELS_OUT"] ?? NSTemporaryDirectory()
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    private func luma(_ image: UIImage) -> Double {
        // The mean of a 16 x 16 reduction: enough to tell a black frame from a poster or a video frame.
        let side = 16
        guard let cg = image.cgImage,
              let context = CGContext(
                  data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return -1 }
        context.interpolationQuality = .medium
        context.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = context.data else { return -1 }
        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var sum = 0.0
        for index in 0 ..< side * side {
            sum += 0.299 * Double(bytes[index * 4]) + 0.587 * Double(bytes[index * 4 + 1]) + 0.114 * Double(bytes[index * 4 + 2])
        }
        return sum / Double(side * side)
    }

    private func poster() throws -> String {
        let workspace = try #require(FixtureLoader.workspaceURL())
        return workspace.appendingPathComponent("testkit/mock-server/assets/strawberry.jpg").absoluteString
    }

    private func hold() async {
        if let seconds = Self.env["DIGIA_REELS_HOLD"].flatMap(Double.init), seconds > 0 {
            print("[REELS-VIS] holding \(seconds)s")
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    }

    @Test("the reels page on screen", .enabled(if: ReelsVisualProbe.scenario != nil))
    func probe() async throws {
        switch Self.scenario {
        case "poster": try await posterThenVideo()
        case "failure": try await failure()
        case "offline": try await offline()
        case "chrome": try await chrome()
        default: Issue.record("unknown scenario \(Self.scenario ?? "")")
        }
    }

    private func posterThenVideo() async throws {
        let rig = try ReelsHostedRig(posterUrl: try poster(), recordsPage: true)
        defer { rig.tearDown() }
        var lumas: [String] = []
        var saved = Set<String>()
        let start = Date()
        var firstFrameAt: Double?
        while Date().timeIntervalSince(start) < 3 {
            let t = Date().timeIntervalSince(start)
            let image = rig.snapshot()
            lumas.append(String(format: "%.2fs=%.0f", t, luma(image)))
            if firstFrameAt == nil, rig.firstFrames.contains(true) { firstFrameAt = t }
            if t > 0.05, !saved.contains("a") { saved.insert("a"); rig.snapshot(to: out + "/poster-0-poster.png") }
            if let f = firstFrameAt, t > f + 0.1, !saved.contains("b") { saved.insert("b"); rig.snapshot(to: out + "/poster-1-video.png") }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        print("[REELS-VIS] firstFrameAt=\(firstFrameAt.map { String(format: "%.2f", $0) } ?? "never") lumas: \(lumas.joined(separator: " "))")
        await hold()
    }

    private func failure() async throws {
        let url = Self.env["DIGIA_REELS_URL"] ?? "http://127.0.0.1:8765/missing.mp4"
        let rig = try ReelsHostedRig(urls: [url, url + "?1", url + "?2"], posterUrl: try poster(), recordsPage: true)
        defer { rig.tearDown() }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        rig.snapshot(to: out + "/failure.png")
        print("[REELS-VIS] failures=\(rig.failures) firstFrames=\(rig.firstFrames) dismissals=\(rig.dismissals)")
        await hold()
    }

    private func offline() async throws {
        let url = Self.env["DIGIA_REELS_URL"] ?? "http://127.0.0.1:1/never.mp4"
        let rig = try ReelsHostedRig(urls: [url, url + "?1", url + "?2"], posterUrl: try poster(), recordsPage: true)
        defer { rig.tearDown() }
        try? await Task.sleep(nanoseconds: 700_000_000)
        rig.snapshot(to: out + "/offline-0.7s.png")
        try? await Task.sleep(nanoseconds: 6_000_000_000)
        rig.snapshot(to: out + "/offline-6s.png")
        print("[REELS-VIS] failures=\(rig.failures) firstFrames=\(rig.firstFrames)")
        await hold()
    }

    private func chrome() async throws {
        let overlay = try Self.canvas(
            "{\"kind\":\"widget\",\"id\":\"w\",\"rect\":{\"x\":0.1,\"y\":0.86,\"width\":0.8,\"height\":0.14},\"widget\":"
                + "{\"type\":\"digia/button\",\"props\":{\"label\":{\"spans\":[{\"text\":\"Shop now\"}]},"
                + "\"onClick\":{\"steps\":[{\"type\":\"Action.dismiss\"}]}}}}", key: "overlay")
        let own = try Self.canvas(
            "{\"kind\":\"widget\",\"id\":\"c\",\"rect\":{\"x\":0.85,\"y\":0.02,\"width\":0.12,\"height\":0.06},\"widget\":"
                + "{\"type\":\"digia/storyClose\",\"props\":{\"visible\":true}}}", key: "chrome")
        let rig = try ReelsHostedRig(chrome: own, overlay: overlay, posterUrl: try poster(), recordsPage: false)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        try? await Task.sleep(nanoseconds: 400_000_000)
        rig.snapshot(to: out + "/chrome-own-close.png")
        print("[REELS-VIS] insets=\(rig.window.safeAreaInsets) size=\(rig.size)")
        await hold()
    }

    private static func canvas(_ child: String, key: String) throws -> CampaignCanvas {
        let canvas = "{\"version\":2,\"canvasWidth\":360,\"canvasHeight\":640,\"children\":[\(child)]}"
        let reel = key == "overlay"
            ? "{\"id\":\"a\",\"videoUrl\":\"https://cdn.test/a.mp4\",\"overlay\":\(canvas)}"
            : "{\"id\":\"a\",\"videoUrl\":\"https://cdn.test/a.mp4\"}"
        let chrome = key == "chrome" ? ",\"chrome\":\(canvas)" : ""
        let json = "{\"id\":\"c1\",\"campaignKey\":\"k1\",\"campaignType\":\"reels\",\"templateConfig\":{\"templateType\":\"reels\","
            + "\"entry\":{\"kind\":\"direct\"},\"reels\":[\(reel)]\(chrome)}}"
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        guard case let .reels(config) = try #require(try CampaignModel.fromJson(object)).config else {
            throw CancellationError()
        }
        return try #require(key == "overlay" ? config.reels.first?.overlay : config.chrome)
    }
}
}
