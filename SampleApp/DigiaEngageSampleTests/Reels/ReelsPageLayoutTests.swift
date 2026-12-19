import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// The reels page's layout and its page-level rules under real touches (reels plan I6, review P3i-r1): a poster of another
/// aspect never moves the overlay, a touch after a long press is a tap, a page that is left goes back to 0, the chrome's
/// mute stays beside a marketer's close, a failure shows the poster and the label and goes nowhere.
@Suite("Reels page layout", .serialized, .tags(.component, .media))
@MainActor
struct ReelsPageLayoutTests {
    /// A link that never connects: the page shows its poster and the spinner, and no first frame ever draws.
    static let never = "http://127.0.0.1:1/never.mp4"

    /// A solid-colour image file of the given size in a fresh folder (removed by the caller).
    static func poster(width: Int, height: Int, in folder: URL) throws -> String {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor(red: 0.9, green: 0.1, blue: 0.6, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let url = folder.appendingPathComponent("poster-\(width)x\(height).png")
        try #require(image.pngData()).write(to: url)
        return url.absoluteString
    }

    /// The colour of the screen at `point` (points).
    static func pixel(_ image: UIImage, at point: CGPoint) -> (r: Int, g: Int, b: Int) {
        guard let cg = image.cgImage,
              let context = CGContext(
                  data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return (-1, -1, -1) }
        let scale = CGFloat(cg.width) / image.size.width
        context.draw(cg, in: CGRect(x: -point.x * scale, y: -(CGFloat(cg.height) - point.y * scale - 1), width: CGFloat(cg.width), height: CGFloat(cg.height)))
        guard let data = context.data else { return (-1, -1, -1) }
        let bytes = data.bindMemory(to: UInt8.self, capacity: 4)
        return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }

    // Fails if a poster of another aspect than the screen widens the page (the cover image reports the size of its crop):
    // the overlay is then laid out on a wider page and a tap beside its call to action runs it (P3i-r1-02, reviewer R-6).
    @Test("a 9:16 poster before the first frame leaves the call to action where it is without one", arguments: [true, false])
    func posterDoesNotMoveTheOverlay(withPoster: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reels-poster-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let poster = withPoster ? try Self.poster(width: 540, height: 960, in: folder) : nil
        let rig = try ReelsHostedRig(
            overlay: try ReelsHostedRig.overlayWithDismissButton(), urls: [Self.never, Self.never + "?1"], posterUrl: poster)
        defer { rig.tearDown() }
        await rig.pause(1.2)
        if withPoster {
            let sample = Self.pixel(rig.snapshot(), at: CGPoint(x: 20, y: rig.size.height / 2))
            try #require(sample.r > 150 && sample.g < 80, "the poster is showing (no first frame, no video)")
        }
        let bottom = rig.size.height - rig.insets.bottom - reelsSeekBarTouchHeight
        let y = bottom - 0.12 * 640 * (rig.size.width / 360) + 30
        let right = rig.size.width * 0.9

        try TouchSynthesizer.tap(at: CGPoint(x: right + 6, y: y), in: rig.window)
        #expect(rig.dismissals.isEmpty, "a tap 6 pt right of the call to action's edge does not run it")
        try TouchSynthesizer.tap(at: CGPoint(x: right - 20, y: y), in: rig.window)
        #expect(rig.dismissals == [.ctaAction], "a tap on it does")
    }

    /// Whether the screen shows the poster's colour at `point` (the failure label dims it, so a ratio, not a value).
    private func showsPoster(_ rig: ReelsHostedRig, at point: CGPoint) -> Bool {
        let pixel = Self.pixel(rig.snapshot(), at: point)
        return pixel.r > 100 && pixel.r > pixel.g * 2
    }

    // Fails if the poster goes as soon as the video mounts (an empty frame would show until its first frame draws: the page
    // would blink, P10), or stays after the first frame drew (the video would be hidden under it).
    @Test("the poster is held until the video draws its first frame, and gone after it")
    func posterHeldUntilTheFirstFrame() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reels-poster-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let poster = try Self.poster(width: 540, height: 960, in: folder)
        let middle = CGPoint(x: 20, y: 400)

        let held = try ReelsHostedRig(urls: [Self.never], posterUrl: poster)
        await held.pause(1.5)
        #expect(showsPoster(held, at: middle), "a video that has drawn nothing yet shows the poster")
        held.tearDown()

        let rig = try ReelsHostedRig(posterUrl: poster)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        await rig.pause(0.3)
        #expect(!showsPoster(rig, at: middle), "once it drew, the video shows")
    }

    // Fails if a page that is left keeps playing off screen, or is not sent back to 0 (D24-1: every return restarts, so the held player
    // waits at the start with its frame, and the swipe back shows nothing of the place it was left at).
    @Test("a reel that is left waits paused at its start")
    func leavingAPageKeepsItsPlace() async throws {
        let rig = try ReelsHostedRig()
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let first = try #require(rig.player(0))
        try #require(await rig.wait { first.positionMs > 600 }, "reel 0 plays on")

        try TouchSynthesizer.drag(
            from: CGPoint(x: rig.size.width / 2, y: rig.size.height * 0.7), by: CGVector(dx: 0, dy: -rig.size.height * 0.5),
            in: rig.window, duration: 0.3)
        try #require(await rig.wait { rig.pagerOffset.map { abs($0 - rig.size.height) < 1 } ?? false }, "rests on reel 1")
        try #require(await rig.wait { !first.isPlaying }, "reel 0 is paused")
        try #require(await rig.wait(3) { first.positionMs < 150 }, "reel 0 goes back to its start (D24-1): \(first.positionMs)")
        await rig.pause(0.8)
        #expect(first.positionMs < 150, "and does not move on while away: \(first.positionMs)")
    }

    private static func chromeWithOwnClose() throws -> CampaignCanvas {
        let canvas = "{\"version\":2,\"canvasWidth\":360,\"canvasHeight\":640,\"children\":[{\"kind\":\"widget\",\"id\":\"c\","
            + "\"rect\":{\"x\":0.85,\"y\":0.02,\"width\":0.12,\"height\":0.06},\"widget\":"
            + "{\"type\":\"digia/storyClose\",\"props\":{\"visible\":true}}}]}"
        let json = "{\"id\":\"c1\",\"campaignKey\":\"k1\",\"campaignType\":\"reels\",\"templateConfig\":{\"templateType\":\"reels\","
            + "\"entry\":{\"kind\":\"direct\"},\"reels\":[{\"id\":\"a\",\"videoUrl\":\"https://cdn.test/a.mp4\"}],\"chrome\":\(canvas)}}"
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        guard case let .reels(config) = try #require(try CampaignModel.fromJson(object)).config else {
            throw CancellationError()
        }
        return try #require(config.chrome)
    }

    // Fails if the SDK's own mute follows the layout direction: beside a marketer's close at the top right it would land
    // under it in a right-to-left language (P3r1-12, P3r2-04), or the marketer's close stops being where its canvas puts it.
    @Test("a chrome with its own close keeps the SDK's mute at the top left, in left-to-right and right-to-left", arguments: [false, true])
    func muteStaysBesideTheMarketersClose(rightToLeft: Bool) async throws {
        let rig = try ReelsHostedRig(
            config: ReelsPlayerConfig(startMuted: false), chrome: try Self.chromeWithOwnClose(), rightToLeft: rightToLeft)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        let player = try #require(rig.player())
        let top = rig.insets.top + 8 + 18

        try TouchSynthesizer.tap(at: CGPoint(x: 8 + 18, y: top), in: rig.window)
        #expect(await rig.wait { player.avPlayer.isMuted }, "the SDK's mute is at the top left")
        try TouchSynthesizer.tap(at: CGPoint(x: rig.size.width * 0.91, y: rig.insets.top + 0.05 * 640 * rig.size.width / 360), in: rig.window)
        #expect(rig.dismissals == [.userClose], "and the marketer's close is where its canvas puts it")
    }

    // Fails if a reel that failed no longer shows its poster and the label, or goes on by itself (a failed reel waits for the
    // person, PRD §6).
    @Test("a reel that fails shows its poster and the label, and does not skip")
    func failureShowsPosterAndLabel() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reels-poster-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let poster = try Self.poster(width: 540, height: 960, in: folder)
        let rig = try ReelsHostedRig(posterUrl: poster, recordsPage: true)
        defer { rig.tearDown() }
        try #require(await rig.waitPlaying())
        // The engine's own fault seam: the playing video breaks as its player would report it.
        MediaVideoTestFaults.fail.send(.decode)
        try #require(await rig.wait { !rig.failures.isEmpty }, "the video fails")
        await rig.pause(1.5)
        #expect(showsPoster(rig, at: CGPoint(x: 20, y: 400)), "the poster shows")
        // The label is a dark capsule in the middle of the dimmed poster (a plain solid poster: only the label darkens it).
        let image = rig.snapshot()
        func mean(_ rect: CGRect) -> Double {
            var sum = 0, count = 0
            for x in stride(from: rect.minX, to: rect.maxX, by: 6) {
                for y in stride(from: rect.minY, to: rect.maxY, by: 4) {
                    sum += Self.pixel(image, at: CGPoint(x: x, y: y)).r
                    count += 1
                }
            }
            return Double(sum) / Double(max(count, 1))
        }
        let centre = rig.size.width / 2
        let withLabel = mean(CGRect(x: centre - 50, y: rig.size.height / 2 - 8, width: 100, height: 16))
        let beside = mean(CGRect(x: 10, y: rig.size.height / 2 - 8, width: 100, height: 16))
        #expect(withLabel < beside * 0.7, "with the label over it (\(withLabel) against \(beside))")
        #expect(rig.pagerOffset == 0, "and the player stays on the reel that failed")
        #expect(rig.dismissals.isEmpty)
    }
}
}
