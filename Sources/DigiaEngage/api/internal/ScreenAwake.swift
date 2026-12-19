import SwiftUI
import UIKit

/// Keeps the screen awake while a full-screen surface (the full-screen reels player, the story viewer) is shown (D24 6).
///
/// `UIApplication.isIdleTimerDisabled` is the host's flag too, so it is never owned: the first surface to ask saves the
/// value the host had and sets `true`; the last one to let go puts back what was saved. Reference counted, so two
/// overlapping surfaces (a story over a floater, a reels player over a story) hold it once and the first to close does not
/// let the screen sleep under the other.
///
/// **If the host changed the flag while we held it** (it set it to `false` on purpose, say), our restore leaves it alone: we
/// restore only while the flag is still the `true` we set. A host that set `true` while we held it is indistinguishable from
/// our own value, so that one is restored to what it was before us (a host that wants `true` after us sets it again). Limits:
/// a host that flips the flag back and forth inside our window has no guarantee; `isIdleTimerDisabled` is a main thread flag.
@MainActor
final class ScreenAwake {
    static let shared = ScreenAwake()

    private let read: @MainActor () -> Bool
    private let write: @MainActor (Bool) -> Void
    private var holds = 0
    private var saved = false

    init(
        read: @escaping @MainActor () -> Bool = { UIApplication.shared.isIdleTimerDisabled },
        write: @escaping @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }
    ) {
        self.read = read
        self.write = write
    }

    /// One surface needs the screen awake until the token is released (or dropped).
    func acquire() -> Hold {
        if holds == 0 {
            saved = read()
            write(true)
        }
        holds += 1
        return Hold(owner: self)
    }

    fileprivate func releaseOne() {
        guard holds > 0 else { return }
        holds -= 1
        // The host's own change while we held it stands: only the `true` we set is put back.
        if holds == 0, read() { write(saved) }
    }

    /// Whether any surface holds the screen awake (tests).
    var isHeld: Bool { holds > 0 }

    /// One surface's claim. Releasing is idempotent; a token dropped without a release (a view torn down with no
    /// `onDisappear`) lets go itself.
    @MainActor
    final class Hold {
        private var owner: ScreenAwake?

        fileprivate init(owner: ScreenAwake) { self.owner = owner }

        func release() {
            owner?.releaseOne()
            owner = nil
        }

        deinit {
            // The last reference may go off the main actor: hop, capturing only the counter.
            guard let owner else { return }
            Task { @MainActor in owner.releaseOne() }
        }
    }
}

private struct KeepsScreenAwake: ViewModifier {
    let enabled: Bool
    let awake: ScreenAwake
    @State private var hold: ScreenAwake.Hold?

    func body(content: Content) -> some View {
        content
            .onAppear { update() }
            .onDisappear { drop() }
            .onChange(of: enabled) { _ in update() }
    }

    private func update() {
        if enabled {
            if hold == nil { hold = awake.acquire() }
        } else {
            drop()
        }
    }

    private func drop() {
        hold?.release()
        hold = nil
    }
}

extension View {
    /// The screen stays awake while this view is shown and `enabled` (D24 6): a full-screen surface only.
    func keepsScreenAwake(_ enabled: Bool = true, awake: ScreenAwake = .shared) -> some View {
        modifier(KeepsScreenAwake(enabled: enabled, awake: awake))
    }
}
