import SwiftUI

/// When the splash's content is revealed. Pure: it holds ids and times, the caller owns the clock.
///
/// Every media widget registers, then reports ready. A widget that failed to load reports ready too,
/// so a broken asset never blocks the reveal. The content shows once all are ready, or at the cap.
struct SplashReadyGate: Equatable, Sendable {
    /// The most the gate waits, counted from the first draw.
    static let capMs = 1000

    enum Reason: String, Equatable, Sendable {
        case ready
        case cap
    }

    private var pending = Set<String>()
    private var done = Set<String>()
    private var drawn = false

    /// The first draw happened. Widgets that register from now on are ignored.
    mutating func markDrawn() { drawn = true }

    mutating func register(_ id: String) {
        if !drawn, !done.contains(id) { pending.insert(id) }
    }

    mutating func markReady(_ id: String) {
        done.insert(id)
        pending.remove(id)
    }

    /// Why to reveal now, or nil to keep waiting. Nothing reveals before the first draw. All ready wins over the cap.
    func revealReason(drawnAt: Int?, now: Int) -> Reason? {
        guard let drawnAt else { return nil }
        if pending.isEmpty { return .ready }
        return now - drawnAt >= Self.capMs ? .cap : nil
    }
}

/// The splash's side of the gate, handed to its canvas through the environment. Only the splash
/// sets it, so nudge and inline canvases see nil and behave as before.
@MainActor
final class SplashGateReporter: ObservableObject {
    @Published private(set) var revealed = false
    var onRegister: (String) -> Void = { _ in }
    var onReady: (String) -> Void = { _ in }

    func reveal() { revealed = true }
}

private struct SplashGateKey: EnvironmentKey {
    static let defaultValue: SplashGateReporter? = nil
}

extension EnvironmentValues {
    var digiaSplashGate: SplashGateReporter? {
        get { self[SplashGateKey.self] }
        set { self[SplashGateKey.self] = newValue }
    }
}

/// A media widget's membership in the gate. With no gate in the environment it does nothing.
struct SplashGateMember<Content: View>: View {
    /// Hands the content a function to call when its media is ready or failed.
    let content: (@escaping () -> Void) -> Content
    @Environment(\.digiaSplashGate) private var gate
    @State private var id = UUID().uuidString

    var body: some View {
        let id = id
        let gate = gate
        content { gate?.onReady(id) }
            .onAppear { gate?.onRegister(id) }
            // Gone before it reported: it counts as ready.
            .onDisappear { gate?.onReady(id) }
    }
}
