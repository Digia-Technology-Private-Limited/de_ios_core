import Combine

/// What a cross-platform bridge (React Native) needs to know about the slot it hosts, beyond the view itself. Not public API:
/// import it with `@_spi(DigiaBridge) import DigiaEngage`.
@_spi(DigiaBridge)
@MainActor
public enum DigiaSlotBridge {
    /// D25: whether the campaign `placementKey` shows is a reels `inSlot` entry with `adaptToSlotHeight` on. Then the slot takes
    /// the height its host offers, so a bridge that sizes the hosting view from the content (React Native) constrains it to
    /// the container's height instead of measuring the campaign's. False when the slot shows nothing or any other campaign.
    public static func adaptsToSlotHeight(_ placementKey: String) -> Bool {
        SDKInstance.shared.inlineController.slotAdaptsToHeight(placementKey)
    }

    /// ``adaptsToSlotHeight(_:)`` as it changes: the current value first, then each change (a campaign arriving or leaving).
    /// It emits on the main thread, before the slot's own redraw.
    public static func adaptsToSlotHeightChanges(_ placementKey: String) -> AnyPublisher<Bool, Never> {
        SDKInstance.shared.inlineController.slotAdaptsToHeightChanges(placementKey)
    }
}
