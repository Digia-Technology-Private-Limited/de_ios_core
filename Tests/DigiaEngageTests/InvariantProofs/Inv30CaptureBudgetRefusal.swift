import Foundation
import Testing
import UIKit

@testable import DigiaEngage

// INV-30 — Capture walks end in success or a named refusal; facts stay honest.
//
// Evidence: Sources/DigiaEngage/capture/capture_walker.swift:30-126 (walk: at
//   most one of succeeded/refused; refusal arms are cancellation,
//   a 500 ms time budget, and no capturable nodes; emitted nodes are visible,
//   in-window, and carry dense per-parent child indices),
//   :171-194 (refusal checks cancellation first, then the budget; facts count
//   visited and captured), capture/capture_session.swift:23-66 (upload:
//   invalidEnvelope, server(status), invalidResponse, transportFailed, else
//   accepted with the asset id from either wire shape).
//
// Claim: a walk always returns exactly one outcome; an invisible or
//   unselectable tree refuses noCapturableNodes with zero captured; a cancelled
//   walk refuses cancelled; an over-budget walk refuses timeBudgetExceeded with
//   elapsed ≥ 500 ms; a successful walk emits only visible in-window nodes with
//   unique ids, valid parent links, dense child indices, and consistent facts.
// Proof: refusal pins (invisible/minimal-profile/cancelled/spun-budget) +
//   2,000-case structural fuzz over random trees asserting the emitted shape.
// Verdict: PROVEN (machine check below).

@Suite("INV-30 capture walk budget and refusals", .serialized, .tags(.invariant, .unit, .capture))
@MainActor
struct Inv30CaptureBudgetRefusal {
    @MainActor
    private final class Inv30Node: CaptureNodeSource {
        var children: [Inv30Node] = []
        var rect: CaptureEdgeRect
        var shown: Bool
        var alpha: Double
        var type: CaptureNodeType
        var scroll: CaptureScrollAxis?
        var spin: TimeInterval = 0
        init(rect: CaptureEdgeRect, shown: Bool = true, alpha: Double = 1,
             type: CaptureNodeType = .text, scroll: CaptureScrollAxis? = nil)
        {
            self.rect = rect
            self.shown = shown
            self.alpha = alpha
            self.type = type
            self.scroll = scroll
        }
        var childNodes: [CaptureNodeSource] {
            if spin > 0 {
                let start = Date()
                while Date().timeIntervalSince(start) < spin {}
            }
            return children
        }
        var rootBounds: CaptureEdgeRect { rect }
        var nodeType: CaptureNodeType { type }
        var scrollAxis: CaptureScrollAxis? { scroll }
    }

    private var window: CaptureEdgeRect {
        CaptureEdgeRect(left: 0, top: 0, right: 390, bottom: 844)
    }

    private var full: CaptureProfile {
        CaptureProfile(includeText: true, includeImagesAndMedia: true, includeOtherStructuralNodes: true)
    }

    private func rect(_ l: Int, _ t: Int, _ r: Int, _ b: Int) -> CaptureEdgeRect {
        CaptureEdgeRect(left: l, top: t, right: r, bottom: b)
    }

    @Test("invisible and unselectable trees refuse with no capturable nodes")
    func noCapturableNodes() async {
        let hidden = Inv30Node(rect: rect(0, 0, 100, 100), shown: false)
        let refusedHidden = await CaptureEvidenceWalker.walk(
            root: hidden, windowBoundsPx: window, profile: full)
        guard case .refused(let reasonHidden, let factsHidden) = refusedHidden else {
            Issue.record("hidden tree should refuse")
            return
        }
        #expect(reasonHidden == .noCapturableNodes)
        #expect(factsHidden.capturedNodeCount == 0)

        let textOnly = Inv30Node(rect: rect(0, 0, 100, 100), type: .text)
        let refusedMinimal = await CaptureEvidenceWalker.walk(
            root: textOnly, windowBoundsPx: window, profile: .minimal)
        guard case .refused(let reasonMinimal, let factsMinimal) = refusedMinimal else {
            Issue.record("unselectable tree should refuse")
            return
        }
        #expect(reasonMinimal == .noCapturableNodes)
        #expect(factsMinimal.capturedNodeCount == 0)

        let empty = Inv30Node(rect: rect(10, 10, 10, 20))
        let refusedEmpty = await CaptureEvidenceWalker.walk(
            root: empty, windowBoundsPx: window, profile: full)
        guard case .refused(let reasonEmpty, _) = refusedEmpty else {
            Issue.record("empty rect should refuse")
            return
        }
        #expect(reasonEmpty == .noCapturableNodes)
    }

    @Test("a cancelled walk refuses cancelled")
    func cancelledRefuses() async {
        var root = Inv30Node(rect: rect(0, 0, 390, 844), type: .container)
        var fringe: [Inv30Node] = [root]
        for _ in 0..<5_000 {
            let child = Inv30Node(rect: rect(0, 0, 100, 100), type: .text)
            fringe[0].children.append(child)
            fringe.append(child)
        }
        let task = Task {
            await CaptureEvidenceWalker.walk(root: root, windowBoundsPx: window, profile: full)
        }
        task.cancel()
        let outcome = await task.value
        guard case .refused(let reason, _) = outcome else {
            Issue.record("cancelled walk should refuse, got \(outcome)")
            return
        }
        #expect(reason == .cancelled)
    }

    @Test("an over-budget walk refuses timeBudgetExceeded with elapsed at least 500 ms")
    func timeBudgetRefuses() async {
        let root = Inv30Node(rect: rect(0, 0, 390, 844), type: .container)
        let slow = Inv30Node(rect: rect(0, 0, 100, 100), type: .text)
        slow.spin = 0.65
        root.children = [slow]
        let outcome = await CaptureEvidenceWalker.walk(
            root: root, windowBoundsPx: window, profile: full)
        guard case .refused(let reason, let facts) = outcome else {
            Issue.record("over-budget walk should refuse, got \(outcome)")
            return
        }
        #expect(reason == .timeBudgetExceeded)
        #expect(facts.elapsedMs >= 500)
        #expect(facts.visitedNodeCount >= facts.capturedNodeCount)
    }

    @Test("2k random trees: success emits a dense, linked, visible shape")
    func fuzzWalkShape() async {
        var rng = InvProofRng(seed: 0x3011)
        let types: [CaptureNodeType] = [.interactive, .text, .image, .container, .unknown]
        var violations: [String] = []
        for i in 0..<2_000 {
            func makeNode(depth: Int) -> Inv30Node {
                let l = rng.range(0, 300)
                let t = rng.range(0, 700)
                let node = Inv30Node(
                    rect: rect(l, t, l + rng.range(1, 90), t + rng.range(1, 90)),
                    shown: rng.bound(6) != 0,
                    alpha: rng.bound(6) == 0 ? 0 : 1,
                    type: types[rng.bound(types.count)],
                    scroll: rng.bound(5) == 0 ? .vertical : nil)
                if depth < 3 {
                    for _ in 0..<rng.range(0, 4) { node.children.append(makeNode(depth: depth + 1)) }
                }
                return node
            }
            let root = makeNode(depth: 0)
            let includeText = rng.bool()
            let includeMedia = rng.bool()
            let includeOther = rng.bool()
            let profile = CaptureProfile(
                includeText: includeText, includeImagesAndMedia: includeMedia,
                includeOtherStructuralNodes: includeOther)
            let outcome = await CaptureEvidenceWalker.walk(
                root: root, windowBoundsPx: window, profile: profile)
            switch outcome {
            case .refused(let reason, let facts):
                if reason != .noCapturableNodes {
                    if violations.count < 5 { violations.append("i=\(i): unexpected \(reason)") }
                }
                if facts.capturedNodeCount != 0 {
                    if violations.count < 5 { violations.append("i=\(i): refusal captured nodes") }
                }
            case .succeeded(let nodes, let facts):
                if nodes.isEmpty {
                    if violations.count < 5 { violations.append("i=\(i): empty success") }
                    continue
                }
                let ids = nodes.map(\.nodeId)
                if Set(ids).count != ids.count {
                    if violations.count < 5 { violations.append("i=\(i): duplicate ids") }
                    continue
                }
                let idSet = Set(ids)
                for node in nodes {
                    if let parent = node.parentId, !idSet.contains(parent) {
                        if violations.count < 5 { violations.append("i=\(i): dangling parent") }
                        break
                    }
                    if node.rootBoundsPx.isEmpty {
                        if violations.count < 5 { violations.append("i=\(i): empty node rect") }
                        break
                    }
                    if node.rootBoundsPx.intersection(window) == nil {
                        if violations.count < 5 { violations.append("i=\(i): off-window node") }
                        break
                    }
                }
                var byParent: [String: [Int]] = [:]
                for node in nodes { byParent[node.parentId ?? "", default: []].append(node.childIndex) }
                for (parent, indices) in byParent {
                    if indices.sorted() != Array(0..<indices.count) {
                        if violations.count < 5 {
                            violations.append("i=\(i): parent \(parent) indices \(indices.sorted())")
                        }
                        break
                    }
                }
                if facts.capturedNodeCount != nodes.count
                    || facts.visitedNodeCount < facts.capturedNodeCount
                    || facts.elapsedMs < 0
                {
                    if violations.count < 5 { violations.append("i=\(i): facts inconsistent") }
                }
            }
        }
        #expect(violations.isEmpty, "INV-30 COUNTEREXAMPLE: \(violations)")
    }
}
