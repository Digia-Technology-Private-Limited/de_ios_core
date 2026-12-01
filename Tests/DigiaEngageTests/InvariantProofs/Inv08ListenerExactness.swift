import Foundation
import Testing

@testable import DigiaEngage

// INV-08 — User-changed listeners fire if and only if the identity really transitions.
//
// Evidence: IdentityManager.swift:76-82 (repeat of the current value fires
//   nothing — even with a new hash, which is only stored; a new user fires),
//   :96-106 (`clearUserId` fires only from non-nil), :108-112 (listener
//   contract: "after the stored user ID actually changes … Never for a repeat
//   of the current value").
//
// Claim: over any operation sequence, the notification count equals the
//   number of real transitions, and (userId, userHash, persisted keys) match
//   an independent model after every step.
// Proof: 10,000-op randomized model check (ops: set A/B, repeat, same+hash,
//   blank, clear), asserting full state equality per step.
// Verdict: PROVEN (machine check below).

@Suite("INV-08 listeners fire iff the identity transitions", .serialized, .tags(.invariant, .unit, .session))
struct Inv08ListenerExactness {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var count = 0
        func increment() { lock.withLock { count += 1 } }
    }

    private struct Model: Equatable {
        var userId: String?
        var userHash: String?
        var notifications: Int
    }

    @Test("10k randomized ops match the transition model step by step")
    func modelCheck() {
        let storage = UserDefaultsLocalStorage(defaults: invProofDefaults()).scoped("identity")
        let manager = IdentityManager(storage: storage)
        let counter = Counter()
        manager.addUserChangedListener { counter.increment() }

        var rng = InvProofRng(seed: 0x0808)
        var model = Model(userId: nil, userHash: nil, notifications: 0)
        var violations: [String] = []
        for i in 0..<10_000 {
            // The op is fully precomputed, so the model below is independent
            // of the implementation under test.
            let op = rng.bound(7)
            let targetId: String?
            let targetHash: String?
            switch op {
            case 0: targetId = "alice"; targetHash = rng.bool() ? "ha\(rng.bound(2))" : nil
            case 1: targetId = "bob"; targetHash = nil
            case 2: targetId = "alice"; targetHash = nil
            case 3: targetId = "alice"; targetHash = "ha\(rng.bound(3))"
            case 4: targetId = "   "; targetHash = rng.bool() ? "h" : nil
            case 6: targetId = "bob"; targetHash = "hb"
            default: targetId = nil; targetHash = nil // op 5: clear
            }
            if op == 5 {
                manager.clearUserId()
            } else {
                manager.setUserId(targetId!, userHash: targetHash)
            }

            // Independent model of the documented rules: notify iff the
            // stored id moves (nil<->value or value<->different value);
            // a hash on the same user only updates the hash.
            if op == 5 {
                if model.userId != nil {
                    model.userId = nil
                    model.userHash = nil
                    model.notifications += 1
                }
            } else {
                let trimmed = targetId!.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if model.userId != trimmed {
                        model.userId = trimmed
                        model.userHash = targetHash
                        model.notifications += 1
                    } else if let targetHash, targetHash != model.userHash {
                        model.userHash = targetHash
                    }
                }
            }

            let actual = Model(userId: manager.userId, userHash: manager.userHash, notifications: counter.count)
            let storedId = storage.string(forKey: "user_id")
            let storedHash = storage.string(forKey: "user_hash")
            if actual != model || storedId != model.userId || storedHash != model.userHash {
                if violations.count < 5 {
                    violations.append(
                        "i=\(i) op=\(op): actual=\(actual) model=\(model) " +
                        "stored=(\(storedId.debugDescription), \(storedHash.debugDescription))")
                }
            }
        }
        #expect(violations.isEmpty, "INV-08 COUNTEREXAMPLE: \(violations)")
    }
}
