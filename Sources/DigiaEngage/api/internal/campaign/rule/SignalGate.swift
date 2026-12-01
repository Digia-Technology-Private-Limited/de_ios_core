import Foundation

/// Holds every rule signal until the campaigns are ready (DMC R58), then
/// replays them in arrival order. Each replay carries how long the signal was
/// held, so a wait started by it counts from when it happened.
///
/// Loading that takes too long drops what it held: a signal older than
/// ``maxHoldMs`` at ``open()`` is not replayed (it goes to `onExpired`
/// instead), so a welcome nudge never shows long after the open that earned it. At most ``maxHeld`` signals are kept,
/// the newest, so a load that never succeeds holds a bounded list.
@MainActor
final class SignalGate {
    static let maxHoldMs = 10_000
    static let maxHeld = 200

    private let send: (RuleSignal, Int) -> Void
    private let nowMs: () -> Int
    private let onExpired: (RuleSignal) -> Void
    private var held: [(RuleSignal, Int)] = []
    private(set) var isOpen = false

    init(
        send: @escaping (RuleSignal, Int) -> Void, nowMs: @escaping () -> Int,
        onExpired: @escaping (RuleSignal) -> Void = { _ in }
    ) {
        self.send = send
        self.nowMs = nowMs
        self.onExpired = onExpired
    }

    func send(_ signal: RuleSignal) {
        if isOpen {
            send(signal, 0)
        } else {
            // trap-safe: `maxHeld` is 200, so `held` is non-empty here.
            if held.count == Self.maxHeld { held.removeFirst() }
            held.append((signal, nowMs()))
        }
    }

    /// Ready: replays what was held, oldest first, then passes signals through.
    func open() {
        isOpen = true
        let now = nowMs()
        let replay = held
        held.removeAll()
        for (signal, at) in replay {
            if now - at <= Self.maxHoldMs {
                send(signal, now - at)
            } else {
                onExpired(signal)
            }
        }
    }

    /// Loading failed or the session was reset: drops what was held and holds
    /// again.
    func close() {
        isOpen = false
        held.removeAll()
    }

    /// The app went to the background before ready: drops what was held.
    func dropHeld() {
        held.removeAll()
    }

    /// The session was reset before ready: drops what was held except what
    /// `keep` accepts. The open that started the session is kept so a welcome
    /// campaign still sees it.
    func dropHeldExcept(_ keep: (RuleSignal) -> Bool) {
        held.removeAll { !keep($0.0) }
    }
}
