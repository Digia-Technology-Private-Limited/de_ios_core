import AVFoundation
import SwiftUI
import Testing
import UIKit

@testable import DigiaEngage
@testable import DigiaVideoEngine

extension HostedUITests {
/// The reel's `fit` (D17) as it reaches the screen: the picture of an image reel, the poster a video shows before its first frame
/// (so nothing jumps when the frame draws), and the video layer's gravity. A picture of three vertical bands, red, green, blue,
/// wider than the screen is tall: `cover` shows only the middle (green) band, `fill` squeezes all three across the screen,
/// `contain` shows all three across the middle of the screen with the dark ground above and below.
@Suite("Reels fit", .serialized, .tags(.component, .media))
@MainActor
struct ReelsFitTests {
    private enum Band { case red, green, blue, ground }

    /// The three-band picture the fit tests draw, for the visual probe too.
    static func bandsForProbe(in folder: URL) throws -> String { try bands(in: folder) }

    private static func bands(in folder: URL) throws -> String {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 300), format: format).image { context in
            for (index, color) in [UIColor.red, .green, .blue].enumerated() {
                color.setFill()
                context.fill(CGRect(x: index * 200, y: 0, width: 200, height: 300))
            }
        }
        let url = folder.appendingPathComponent("bands.png")
        try #require(image.pngData()).write(to: url)
        return url.absoluteString
    }

    private func band(_ rig: ReelsHostedRig, _ x: CGFloat, _ y: CGFloat) -> Band {
        let pixel = ReelsPageLayoutTests.pixel(rig.snapshot(), at: CGPoint(x: rig.size.width * x, y: rig.size.height * y))
        if pixel.r > 180, pixel.g < 80, pixel.b < 80 { return .red }
        if pixel.g > 180, pixel.r < 80, pixel.b < 80 { return .green }
        if pixel.b > 180, pixel.r < 80, pixel.g < 80 { return .blue }
        return .ground
    }

    /// The bands at the left, the right and the top of the screen: what each fit shows.
    private static let expected: [StoryMediaFit: [Band]] = [
        .cover: [.green, .green, .green],
        .fill: [.red, .blue, .green],
        .contain: [.red, .blue, .ground],
    ]

    // Fails if the picture of an image reel stops taking the reel's fit, or the poster of a video (the same view with the same
    // line) does: each fit has its own three readings, and cover differs from fill only where the picture is wider than the page.
    @Test("an image and a video's poster are drawn with the reel's fit", arguments: [StoryMediaFit.cover, .contain, .fill], [true, false])
    func pictureAndPosterFit(fit: StoryMediaFit, image: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reels-fit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = try Self.bands(in: folder)
        // A video that never connects keeps its poster up.
        let reel = image
            ? Reel(id: "a", videoUrl: nil, posterUrl: nil, overlay: nil, imageUrl: link, imageDurationMs: 60_000, fit: fit)
            : Reel(id: "a", videoUrl: ReelsPageLayoutTests.never, posterUrl: link, overlay: nil, fit: fit)
        let rig = try ReelsHostedRig(count: 0, reels: [reel])
        defer { rig.tearDown() }
        let wanted = try #require(Self.expected[fit])
        let reading = { [self] in [band(rig, 0.1, 0.5), band(rig, 0.9, 0.5), band(rig, 0.5, 0.1)] }
        let settled = await rig.wait { reading() == wanted }
        #expect(settled, Comment(rawValue: "\(fit) \(image ? "image" : "poster"): \(reading())"))
    }

    // Fails if the video layer ignores the reel's fit: the video would be cropped when the author said to fit it inside.
    @Test("the video layer takes the reel's fit", arguments: [StoryMediaFit.cover, .contain, .fill])
    func videoLayerGravity(fit: StoryMediaFit) async throws {
        let workspace = try #require(FixtureLoader.workspaceURL())
        let movie = workspace.appendingPathComponent("testkit/mock-server/assets/movie.mp4").absoluteString
        let rig = try ReelsHostedRig(count: 0, reels: [Reel(id: "a", videoUrl: movie, posterUrl: nil, overlay: nil, fit: fit)])
        defer { rig.tearDown() }
        try #require(await rig.wait { rig.layer(of: 0) != nil })
        let expected: AVLayerVideoGravity = switch fit {
        case .cover: .resizeAspectFill
        case .contain: .resizeAspect
        case .fill: .resize
        }
        #expect(rig.layer(of: 0)?.videoGravity == expected)
    }
}
}
