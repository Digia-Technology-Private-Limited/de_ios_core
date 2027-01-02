import SwiftUI
import Testing
import UIKit
@testable import DigiaEngage

extension DigiaEngageTests {
    @MainActor
    @Suite("DigiaSlot component", .serialized)
    struct DigiaSlotTests {
        private var sdk: SDKInstance { SDKInstance.shared }

        private func deliver(_ campaignKey: String, _ cepCampaignId: String) -> PresentationRecorder {
            PresentationRecorder(
                sdk.deliver(
                    CEPTriggerPayload(cepCampaignId: cepCampaignId, campaignKey: campaignKey, cepMetadata: [:])
                )
            )
        }

        private func start(_ campaigns: [[String: Any]]) throws {
            sdk.resetForTesting()
            sdk.setCampaignsForTesting(try campaigns.map { try #require(try CampaignModel.fromJson($0)) })
        }

        private func makeWindow() -> UIWindow {
            let window = ComponentTestHost.makeWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.isHidden = false
            return window
        }

        private func settle() async {
            for _ in 0..<5 {
                await Task.yield()
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }

        // Production lines: `shieldRenderPoint` in the slot's body and the
        // dismissal behind `ShieldInjectedRenderFailure`.
        @Test("an inline campaign that cannot render is dismissed and the slot collapses")
        func inlineRenderFailureCollapsesSlot() async throws {
            try start([inlineJson("fault_inline", slotKey: "fault_slot")])
            defer {
                DigiaFault.arm("")
                sdk.resetForTesting()
            }
            let window = makeWindow()
            let host = UIHostingController(rootView: DigiaSlot("fault_slot"))
            window.rootViewController = host
            defer { window.rootViewController = nil }

            func height() -> CGFloat { host.sizeThatFits(in: CGSize(width: 390, height: 844)).height }

            // What an empty slot measures here (the hosting controller's safe area).
            await settle()
            let empty = height()

            let healthy = deliver("fault_inline", "cep-ok")
            await settle()
            #expect(height() > empty)
            sdk.clearInlineContent(["fault_slot"])
            await settle()
            #expect(healthy.isSettled)

            DigiaFault.arm("inline.render@fault_inline")
            let failing = deliver("fault_inline", "cep-bad")
            await settle()
            #expect(failing.isSettled)
            #expect(sdk.inlineController.slotOccupants.isEmpty)
            #expect(height() == empty)
        }

        @Test("a mounted slot impresses the same CEP campaign ID again after a clear")
        func slotRerendersSameCepCampaignIdAfterClear() async throws {
            try start([inlineJson("slot-test", slotKey: "slot_test")])

            let window = makeWindow()
            let slot = DigiaSlot("slot_test")
            let host = UIHostingController(rootView: slot)
            window.rootViewController = host
            window.addSubview(host.view)
            host.view.frame = window.bounds

            // Deliver first presentation
            let first = deliver("slot-test", "same-cep-id")
            await settle()

            #expect(first.displayed)
            #expect(first.presentation.state == .displaying)

            // Clear the slot
            sdk.clearInlineContent(["slot_test"])
            await settle()

            #expect(first.isSettled)
            #expect(first.dismissReason == .cancelled, "a host clear is cancelled, as on Flutter and Android")

            // Deliver second presentation with SAME cepCampaignId
            let second = deliver("slot-test", "same-cep-id")
            await settle()

            #expect(second.displayed)
            #expect(second.presentation.state == .displaying)

            // Clear again
            sdk.clearInlineContent(["slot_test"])
            await settle()

            #expect(second.isSettled)
            #expect(second.dismissReason == .cancelled)
            #expect(second.dropReason == nil)

            window.rootViewController = nil
            host.view.removeFromSuperview()
        }

        // Fails if: DigiaSlot.body emits a view for an empty slot again (the spaced stack would
        // put a second 16pt gap around it).
        @Test("empty slots in a spaced stack leave one gap between neighbours")
        func emptySlotsAddNoSpacing() throws {
            try start([])
            func height<V: View>(_ view: V) -> CGFloat {
                UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 390, height: 2000)).height
            }
            func width<V: View>(_ view: V) -> CGFloat {
                UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 390)).width
            }
            let box = Color.red.frame(width: 10, height: 10)
            #expect(height(VStack(spacing: 16) {
                DigiaSlot("a"); box; DigiaSlot("b"); DigiaSlot("c"); box; DigiaSlot("d")
            }) == 36)
            #expect(width(HStack(spacing: 16) {
                DigiaSlot("a"); box; DigiaSlot("b"); DigiaSlot("c"); box; DigiaSlot("d")
            }) == 36)
        }
    }
}
