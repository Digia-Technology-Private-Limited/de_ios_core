import SwiftUI

extension View {
    /// Gives a campaign in a slot its own height, whatever height the slot has: the slot's width decides the campaign's size, and
    /// a slot with less height cuts off its bottom. The campaign is never stretched or squashed.
    @ViewBuilder
    func slotHeightFrame() -> some View {
        // `Layout` needs iOS 16; no campaign reaches a slot below iOS 17.
        if #available(iOS 16, *) {
            SlotHeightLayout { self }
                .clipped()
                .contentShape(Rectangle())
        } else {
            self
        }
    }
}

/// Reports the content's own height, or the height on offer when that is all the host ever has.
///
/// A stack offers its children a share of its room, which is not a limit. It asks for their largest size first, so a host that
/// has asked without a limit gets the whole height.
@available(iOS 16, *)
private struct SlotHeightLayout: Layout {
    struct Cache {
        var hostHasNoLimit = false
    }

    func makeCache(subviews _: Subviews) -> Cache { Cache() }

    // Keeps what the host has asked: it does not ask again when only the content changes.
    func updateCache(_: inout Cache, subviews _: Subviews) {}

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let own = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
        guard let offered = proposal.limitedHeight else {
            cache.hostHasNoLimit = true
            return own
        }
        return CGSize(width: own.width, height: cache.hostHasNoLimit ? own.height : min(own.height, max(offered, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout Cache) {
        subviews.first?.place(
            at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

/// The slot of a UIKit view, which knows its exact height: it fills that height and holds the content at the top.
struct SlotTopFrame<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        if #available(iOS 16, *) {
            SlotTopLayout { content }
        } else {
            content
        }
    }
}

@available(iOS 16, *)
private struct SlotTopLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        guard let offered = proposal.limitedHeight else { return subviews.first?.sizeThatFits(proposal) ?? .zero }
        let width = proposal.width ?? subviews.first?.sizeThatFits(proposal).width ?? 0
        return CGSize(width: width, height: offered)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(
            at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

@available(iOS 16, *)
private extension ProposedViewSize {
    /// The offered height, nil for a question without a limit. A UIKit measurement asks with the largest finite number.
    var limitedHeight: CGFloat? {
        guard let height, height.isFinite, height < 1_000_000 else { return nil }
        return height
    }
}
