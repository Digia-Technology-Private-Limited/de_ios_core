import SwiftUI
import Testing
import UIKit
@testable import DigiaEngage

/// A campaign in a slot has the size the slot's width gives it, whatever the slot's height.
extension DigiaEngageTests {
    @MainActor
    @Suite("Slot height", .serialized)
    struct SlotHeightTests {
        private final class Frames { var slot = CGRect.null; var card = CGRect.null }

        private struct Reader: View {
            let report: (CGRect) -> Void
            var body: some View {
                GeometryReader { proxy in
                    let _ = report(proxy.frame(in: .global))
                    Color.clear
                }
            }
        }

        /// A 360 x 640 card, as the slot draws it, 148 wide.
        private func slot(_ frames: Frames) -> some View {
            Color.red
                .aspectRatio(360.0 / 640, contentMode: .fit)
                .background(Reader { frames.card = $0 })
                .slotHeightFrame()
                .background(Reader { frames.slot = $0 })
        }

        private func layout(_ content: some View) async {
            let window = ComponentTestHost.makeWindow(frame: CGRect(x: 0, y: 0, width: 148, height: 800))
            window.isHidden = false
            let host = UIHostingController(rootView: content.frame(maxHeight: .infinity, alignment: .top).ignoresSafeArea())
            window.rootViewController = host
            window.layoutIfNeeded()
            try? await Task.sleep(nanoseconds: 100_000_000)
            window.rootViewController = nil
        }

        @Test("a shorter host cuts the bottom", arguments: [200.0, 50.0])
        func cut(height: Double) async {
            let frames = Frames()
            await layout(slot(frames).frame(height: height))
            #expect(abs(frames.card.height - 263.1) < 1)
            #expect(abs(frames.card.width - 148) < 1)
            #expect(abs(frames.slot.height - height) < 1)
            #expect(abs(frames.card.minY - frames.slot.minY) < 1)
        }

        @Test("a taller host does not stretch it")
        func tall() async {
            let frames = Frames()
            await layout(slot(frames).frame(height: 600, alignment: .top))
            #expect(abs(frames.card.height - 263.1) < 1)
            #expect(abs(frames.card.minY) < 1)
        }

        // Each of the five children is offered 160, less than the card needs, though the stack has room for all of it.
        @Test("a stack's share of its room is no limit")
        func stackShare() async {
            let frames = Frames()
            await layout(VStack(spacing: 0) {
                Color.blue
                slot(frames)
                Color.green
                Color.yellow
                Color.gray
            })
            #expect(abs(frames.slot.height - 263.1) < 1)
        }

        @Test("a UIKit slot holds the card at its top", arguments: [600.0, 200.0])
        func uikit(height: Double) async {
            let frames = Frames()
            await layout(SlotTopFrame { slot(frames) }.frame(height: height))
            #expect(abs(frames.card.minY) < 1)
            #expect(abs(frames.card.height - 263.1) < 1)
        }
    }
}
