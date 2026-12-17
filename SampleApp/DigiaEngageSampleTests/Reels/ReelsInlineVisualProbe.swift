import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage

extension HostedUITests {
/// A MEASUREMENT HARNESS for the reels inline entries (reels plan I8, manual visual check), not a regression test: skipped
/// unless `DIGIA_REELS_INLINE=<scenario>` is in the test runner's environment
/// (`TEST_RUNNER_DIGIA_REELS_INLINE=inslot xcodebuild test -only-testing:DigiaEngageSampleTests/HostedUITests/ReelsInlineVisualProbe ...`).
/// It shows the real `DigiaSlot` with the entry in the sample app's window on the visible simulator, taps it with a real
/// touch, writes PNGs of the screen to `DIGIA_REELS_OUT` and prints `[REELS-INLINE]` lines: the mean luminance of the whole
/// screen every 30 ms from the tap, to tell a black frame from the video. `DIGIA_REELS_HOLD=<seconds>` keeps the player up
/// afterwards. Scenarios: `inslot` (the in-slot player and a tap on it), `rail` (the card with the rail and a tap on the playing tile),
/// `railtile1` (a tap on the idle second tile); a `poster` suffix gives the reels posters.
@Suite("Reels inline visual probe", .serialized, .tags(.component, .media))
@MainActor
struct ReelsInlineVisualProbe {
    private static let env = ProcessInfo.processInfo.environment
    private nonisolated static let scenario = ProcessInfo.processInfo.environment["DIGIA_REELS_INLINE"]

    private var out: String {
        let folder = Self.env["DIGIA_REELS_OUT"] ?? NSTemporaryDirectory()
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    private func luma(_ image: UIImage) -> Double {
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

    private func hold() async {
        if let seconds = Self.env["DIGIA_REELS_HOLD"].flatMap(Double.init), seconds > 0 {
            print("[REELS-INLINE] holding \(seconds)s")
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    }

    @Test("the reels inline entry on screen", .enabled(if: ReelsInlineVisualProbe.scenario != nil))
    func probe() async throws {
        let scenario = try #require(Self.scenario)
        let style = scenario.hasPrefix("rail") ? "canvas" : "inSlot"
        let rig = try await ReelsInlineHostedRig(style: style, poster: scenario.hasSuffix("poster"))
        defer { rig.tearDown() }
        _ = try rig.deliver()
        let name = scenario
        try await rig.wait("reel 0 plays", timeout: 15) { (rig.player(0)?.positionMs ?? 0) > 1_500 }
        rig.snapshot(to: out + "/\(name)-0-idle.png")

        let tap: CGPoint
        if style == "canvas" {
            let first = try #require(rig.player(0).flatMap(rig.layerFrame(of:)))
            // `railtile1`: the idle second tile; otherwise the playing first one.
            let pitch = first.width + 12 * first.height / 200
            tap = CGPoint(x: first.midX + (scenario.contains("tile1") ? pitch : 0), y: first.midY)
        } else {
            let element = try #require(
                SdkHarness.find(in: rig.window) { SdkHarness.identifier(of: $0) == "ReelsInSlotPlayer" })
            let frame = rig.window.convert(element.accessibilityFrame, from: rig.window.screen.coordinateSpace)
            tap = CGPoint(x: frame.midX, y: frame.midY)
        }
        let before = rig.player(0)?.positionMs ?? 0
        try TouchSynthesizer.tap(at: tap, in: rig.window)
        let start = Date()
        var lumas: [String] = []
        var saved = Set<Int>()
        while Date().timeIntervalSince(start) < 2.0 {
            let t = Date().timeIntervalSince(start)
            let image = rig.snapshot()
            lumas.append(String(format: "%.2f=%.0f", t, luma(image)))
            for (slot, at) in [(1, 0.0), (2, 0.15), (3, 0.5), (4, 1.5)] where t >= at && !saved.contains(slot) {
                saved.insert(slot)
                try? image.pngData()?.write(to: URL(fileURLWithPath: out + "/\(name)-\(slot)-after-tap.png"))
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        let player = rig.player(0)
        print("[REELS-INLINE] \(name) before=\(before)ms after=\(player?.positionMs ?? -1)ms playing=\(player?.isPlaying ?? false) pending=\(rig.surface.handoverPending) player=\(rig.surface.player != nil)")
        print("[REELS-INLINE] \(name) lumas: \(lumas.joined(separator: " "))")
        await hold()
    }
}
}
