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
}
}
