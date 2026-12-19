import Testing
import UIKit

@testable import DigiaEngage

/// The display links of the swipe hint and the advance slide end with their owner (D24-r1-01): a link whose owner was freed without
/// invalidating it (a pager closed mid-hint) fired every frame for the rest of the process.
@MainActor
@Suite("Reels display links", .serialized, .tags(.unit))
struct ReelsDisplayLinkTests {
    // Fails if the link's target stops invalidating the link once the owner is gone (`OwnedDisplayLink.tick`), or holds the owner
    // strongly (the peeker would never be freed): the link's timestamp keeps advancing after the peeker is released.
    @Test("a swipe hint whose peeker is freed mid-hint stops its display link")
    func peekLinkEndsWithItsPeeker() async throws {
        let collection = UICollectionView(frame: CGRect(x: 0, y: 0, width: 200, height: 400), collectionViewLayout: UICollectionViewFlowLayout())
        var peeker: ReelsPeekPlayer? = ReelsPeekPlayer(collection: collection, overlay: UIView())
        peeker?.show(.slide, rest: 0, pageHeight: 400)
        let link = try #require(peeker?.link)
        try await Task.sleep(nanoseconds: 100_000_000)
        let running = link.timestamp
        #expect(running > 0, "the hint's link was running")
        weak var gone = peeker
        peeker = nil
        #expect(gone == nil, "the link does not keep the peeker alive")
        try await Task.sleep(nanoseconds: 200_000_000)
        let afterFree = link.timestamp
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(link.timestamp == afterFree, "no frame after the owner is gone: \(afterFree) -> \(link.timestamp)")
    }

    // The advance slide's link (`ReelsPagerViewController.advanceFrames`) is the same helper over another owner. Fails if the helper
    // holds its owner strongly or does not end the link once the owner is gone: a pager closed mid-slide would fire every frame for good.
    @Test("an owned display link ends itself when its owner is freed, and never keeps it alive")
    func ownedLinkEndsWithItsOwner() async throws {
        final class Owner { var frames = 0 }
        var owner: Owner? = Owner()
        let link = OwnedDisplayLink.start(owner: try #require(owner)) { $0.frames += 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect((owner?.frames ?? 0) > 0, "it fires while the owner lives")
        weak var gone = owner
        owner = nil
        #expect(gone == nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        let afterFree = link.timestamp
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(link.timestamp == afterFree, "no frame after the owner is gone")
    }
}
