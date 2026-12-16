import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

/// I5 memory check and S2 whole-swipe counts (reels plan I5, Phase 0 condition 3). A MEASUREMENT HARNESS, not a regression
/// test: it is skipped unless `DIGIA_REELS_MEMORY=1` is in the test runner's environment
/// (`TEST_RUNNER_DIGIA_REELS_MEMORY=1 xcodebuild test -only-testing:DigiaEngageTests/ReelsMemoryProbe ...`), prints
/// `[REELS-MEM]` lines and asserts only the S2 counts. It plays the real pager, plan and pool with a local video and one
/// full-size poster and overlay image per reel, swipes through every reel and back, and logs `phys_footprint` and
/// `os_proc_available_memory()` before, during and after, for 5 reels and for 20, on the real ``ReelsVideoPage`` and on the
/// minimal ``DefaultReelsPage``. Every settle must make ONE layer-identity check (the page that comes in had a layer before
/// the swipe, and the same one after it): a settle with no check would pass without proving anything (P3i-r1-01).
extension RenderedUITests {
@MainActor
@Suite("Reels memory probe", .serialized, .tags(.component, .slow))
struct ReelsMemoryProbe {
    private nonisolated static let enabled = ProcessInfo.processInfo.environment["DIGIA_REELS_MEMORY"] == "1"

    private struct Sample {
        let label: String
        let footprintMB: Double
        let availableMB: Double
    }

    private func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    private func availableMB() -> Double { Double(os_proc_available_memory()) / 1_048_576 }

    private func sample(_ label: String) -> Sample {
        let s = Sample(label: label, footprintMB: footprintMB(), availableMB: availableMB())
        print(String(format: "[REELS-MEM] %@ footprint=%.1f MB available=%.1f MB", label, s.footprintMB, s.availableMB))
        return s
    }

    /// A full-size noise image (not compressible away), written as PNG: its decoded bitmap is what a poster costs.
    private func writeImage(_ name: String, width: Int, height: Int, seed: Int, to folder: URL) throws -> String {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor(hue: CGFloat(seed % 20) / 20, saturation: 0.6, brightness: 0.8, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            var generator = SystemRandomNumberGenerator()
            for _ in 0 ..< 400 {
                UIColor(white: CGFloat.random(in: 0 ... 1, using: &generator), alpha: 1).setFill()
                context.fill(CGRect(
                    x: Int.random(in: 0 ..< width, using: &generator), y: Int.random(in: 0 ..< height, using: &generator),
                    width: 160, height: 160))
            }
        }
        let url = folder.appendingPathComponent("\(name).png")
        try image.pngData()?.write(to: url)
        return url.absoluteString
    }

    private struct Pass {
        var samples: [Sample] = []
        var dragTimeHeldChanges = 0
        var settles = 0
        var layerIdentityChanges = 0
        var layerChecks = 0
        /// Settles whose page had no layer at rest before the swipe: its view was not up before the drag.
        var noLayerBeforeSwipe = 0
        var pageViewsMade: [Int: Int] = [:]
        var rapidPeakHeld = 0
        /// Pool changes while moving during the dwelling swipes (the rapid ones are reported apart: the plan's work for the
        /// previous settle lands during the next quick swipe, by design).
        var slowDragHeldChanges = 0
    }

    /// The video layer attached to `player`, wherever it is in the window (nil: no page shows it).
    private func layer(of player: DigiaVideoPlayer?, in window: UIWindow) -> AVPlayerLayer? {
        guard let player else { return nil }
        func find(_ layer: CALayer) -> AVPlayerLayer? {
            if let found = layer as? AVPlayerLayer, found.player === player.avPlayer { return found }
            return layer.sublayers?.lazy.compactMap(find).first
        }
        return find(window.layer)
    }

    private func run(reelCount: Int, realPage: Bool) async throws -> Pass {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reels-mem-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("clip.mp4")
        try testkitAsset("movie.mp4").write(to: video)
        let reels = try (0 ..< reelCount).map { index in
            Reel(
                id: "r\(index)", videoUrl: video.absoluteString,
                posterUrl: try writeImage("poster-\(index)", width: 1290, height: 2796, seed: index, to: folder),
                overlay: nil)
        }
        // The overlay image is read from its file each time the overlay is built, so the harness holds no copy.
        let overlayPaths = try (0 ..< reelCount).map { index in
            try writeImage("overlay-\(index)", width: 1200, height: 1200, seed: index + 7, to: folder)
                .replacingOccurrences(of: "file://", with: "")
        }

        var pass = Pass()
        try? await Task.sleep(nanoseconds: 1_500_000_000) // let the files' write buffers go
        let label = "\(reelCount) reels, \(realPage ? "real page" : "stand-in page")"
        pass.samples.append(sample("\(label) · before"))
        let model = ReelsPlayerModel(reels: reels, startIndex: 0, config: ReelsPlayerConfig(startMuted: true, endBehavior: .loop))
        let tally = Tally()
        let controller = ReelsPagerViewController(
            model: model, namespace: "mem\(reelCount)", environment: StoryLayerEnvironment(EnvironmentValues()),
            content: { [tally] input, callbacks in
                let overlayImage = { (index: Int) in
                    AnyView(Image(uiImage: UIImage(contentsOfFile: overlayPaths[index]) ?? UIImage()).resizable().scaledToFit().opacity(0.4))
                }
                return AnyView(
                    ZStack {
                        if realPage {
                            ReelsVideoPage(
                                input: input, callbacks: callbacks, env: ReelsPageEnv(showSeekBar: true, onAction: { _, _ in }))
                            if !input.releasesHeavy { overlayImage(input.index) }
                        } else {
                            DefaultReelsPage(
                                input: input, callbacks: callbacks,
                                overlay: { reel in overlayImage(Int(reel.id.dropFirst()) ?? 0) })
                        }
                        PageProbe(page: input.index) { tally.made[input.index, default: 0] += 1 }
                    })
            })
        let window = ComponentTestHost.makeWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        model.start(services: MediaServices.current, namespace: "mem\(reelCount)", slow: PathSlowNetworkSource.shared)
        defer { model.stop(); ComponentTestHost.unmount(window) }
        let pool = MediaServices.current.videoPool

        // While the pager moves, the pool must not change (no open during a drag).
        var lastHeld = pool.heldKeys
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                let collection = controller.collectionView!
                let moving = collection.isDragging || collection.isDecelerating || model.session.moveRequest != nil
                    || abs(collection.contentOffset.y - (collection.contentOffset.y / collection.bounds.height).rounded() * collection.bounds.height) > 0.5
                if pool.heldKeys != lastHeld, moving {
                    pass.dragTimeHeldChanges += 1
                    print("[REELS-MEM] held changed while moving: drag=\(collection.isDragging) decel=\(collection.isDecelerating) req=\(String(describing: model.session.moveRequest)) off=\(collection.contentOffset.y) h=\(collection.bounds.height) \(lastHeld.count)->\(pool.heldKeys.count)")
                }
                lastHeld = pool.heldKeys
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
        }
        defer { watcher.cancel() }

        _ = await waitUntilMedia(timeout: 8) { model.state.firstFrames.contains(0) }
        try? await Task.sleep(nanoseconds: 700_000_000) // the plan's neighbour work follows the first frame
        pass.samples.append(sample("\(label) · settled on reel 0"))

        /// Moves the pager the way a drag does (offset steps about every 8 ms, then a rest), because an animated
        /// scroll needs a display link the test host does not run.
        func settleOn(_ page: Int, dwell: Bool = true) async {
            let collection = controller.collectionView!
            let player = { pool.heldPlayer(for: reelsPoolKey(namespace: "mem\(reelCount)", index: page)) }
            let before = layer(of: player(), in: window).map(ObjectIdentifier.init)
            let from = collection.contentOffset.y
            let to = CGFloat(page) * collection.bounds.height
            for step in 1 ... 30 {
                collection.setContentOffset(CGPoint(x: 0, y: from + (to - from) * CGFloat(step) / 30), animated: false)
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
            controller.scrollViewDidEndDecelerating(collection)
            guard dwell else { return }
            _ = await waitUntilMedia(timeout: 3) { model.session.index == page && model.state.firstFrames.contains(page) }
            // The plan's neighbour work follows the first frame; the S2 protocol dwells 800 ms before the next swipe.
            try? await Task.sleep(nanoseconds: 700_000_000)
            pass.settles += 1
            // The page that comes in had its layer up before the swipe and has the same one after it (no rebuild, no re-attach).
            pass.layerChecks += 1
            guard let before else {
                pass.noLayerBeforeSwipe += 1
                return
            }
            if layer(of: player(), in: window).map(ObjectIdentifier.init) != before { pass.layerIdentityChanges += 1 }
        }

        for page in 1 ..< reelCount {
            await settleOn(page)
            if page == reelCount / 2 { pass.samples.append(sample("\(label) · during, at reel \(page)")) }
        }
        pass.samples.append(sample("\(label) · at the last reel"))
        for page in stride(from: reelCount - 2, through: 0, by: -1) { await settleOn(page) }
        pass.samples.append(sample("\(label) · back on reel 0"))
        // Rapid swipes (one every ~0.27 s, no wait for a first frame): the pool must stay inside its limit.
        pass.slowDragHeldChanges = pass.dragTimeHeldChanges
        var peak = 0
        for round in 0 ..< 12 {
            await settleOn(round % 2 == 0 ? min(1, reelCount - 1) : 0, dwell: false)
            peak = max(peak, pool.heldKeys.count)
        }
        _ = await waitUntilMedia(timeout: 3) { model.state.firstFrames.contains(model.session.index) }
        pass.rapidPeakHeld = max(peak, pool.heldKeys.count)
        pass.samples.append(sample("\(label) · after 12 rapid swipes"))
        pass.pageViewsMade = tally.made
        print("[REELS-MEM] \(label) · settles=\(pass.settles) heldKeysChangedWhileMoving(slow swipes)=\(pass.slowDragHeldChanges) (rapid swipes, total)=\(pass.dragTimeHeldChanges) "
            + "layerChecks=\(pass.layerChecks) noLayerBeforeSwipe=\(pass.noLayerBeforeSwipe) rapidPeakHeld=\(pass.rapidPeakHeld) layerIdentityChanges=\(pass.layerIdentityChanges) "
            + "pageViewsMade=\(pass.pageViewsMade.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ","))")
        return pass
    }

    @MainActor
    private final class Tally {
        var made: [Int: Int] = [:]
    }

    private final class Probe: ObservableObject {
        init(_ made: () -> Void) { made() }
    }

    private struct PageProbe: View {
        @StateObject private var probe: Probe
        init(page: Int, made: @escaping () -> Void) { _probe = StateObject(wrappedValue: Probe(made)) }
        var body: some View { Color.clear.allowsHitTesting(false) }
    }

    @Test("5 reels against 20: the footprint stays flat, and a swipe opens and rebuilds nothing", .enabled(if: ReelsMemoryProbe.enabled))
    func footprintIsFlatWithReelCount() async throws {
        MediaServices.reset()
        var passes: [Pass] = []
        for realPage in [true, false] {
            for count in [5, 20] { passes.append(try await run(reelCount: count, realPage: realPage)) }
        }
        for pass in passes {
            #expect(pass.slowDragHeldChanges == 0, "no player is opened or dropped while the pager moves")
            #expect(pass.rapidPeakHeld <= 3, "rapid swipes never hold more than page and its two neighbours")
            #expect(pass.layerChecks == pass.settles, "every settle made its one layer-identity check")
            #expect(pass.noLayerBeforeSwipe == 0, "the page that comes in had its layer before the drag")
            #expect(pass.layerIdentityChanges == 0, "a neighbour's layer is the same object after the swipe")
            #expect(pass.pageViewsMade.values.allSatisfy { $0 == 1 }, "every page view is made once")
        }
    }
}
}
