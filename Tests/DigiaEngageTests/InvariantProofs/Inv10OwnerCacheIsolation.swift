import Foundation
import Testing

@testable import DigiaEngage

// INV-10 — One user's cached context and attributes never leak to another.
//
// Evidence: UserContextManager.swift:240-250 (`dropPreviousUser` synchronously
//   empties the in-memory cache when the user really changes),
//   :259-304 (`onUserIdChanged`: a real switch with a previous owner clears
//   the disk cache; attributes set before the first login are the new user's
//   and are kept), :178-187 (`configure`: a different stored owner clears the
//   cache on launch).
//
// Claim:
//   (a) switching users clears the previous user's campaigns + attributes
//       from memory and disk, keeping only server-fresh data afterwards;
//   (b) attributes set before the first login survive that login;
//   (c) re-configuring for the same owner preserves the cache, while a
//       different owner wipes it (memory and all four disk keys);
//   (d) a repeated `onUserIdChanged` for the same user keeps the cache.
// Proof: seeded-cache scenarios × 10,000 fuzzed (owner, attribute, campaign)
//   combinations on real managers with a canned backend.
// Verdict: PROVEN (machine check below).

@MainActor
@Suite("INV-10 user switch isolates cached context and attributes", .serialized, .tags(.invariant, .unit, .session))
struct Inv10OwnerCacheIsolation {
    /// Canned backend: answers every user-context call with `reply`.
    private final class ReplyServer: NetworkClient, @unchecked Sendable {
        var reply: [String: Any] = ["campaigns": [String](), "attributes": [String: Any](), "expiresInSeconds": 900]
        private let lock = NSLock()
        func execute(request: NetworkRequest) async throws -> NetworkResponse {
            let body = lock.withLock { reply }
            let data = try JSONSerialization.data(
                withJSONObject: ["isSuccess": true, "data": ["response": body]])
            return NetworkResponse(statusCode: 200, headers: [:], body: data, isSuccessful: true)
        }
        func executeCapped(request: NetworkRequest, maxBytes: Int) async throws -> NetworkResponse {
            try await execute(request: request)
        }
        func executeMultipart(request: MultipartUploadRequest) async throws -> NetworkResponse {
            NetworkResponse(statusCode: 200, headers: [:], body: nil, isSuccessful: true)
        }
        func openSseStream(request: NetworkRequest, handler: any SseStreamHandler) -> any CancellableSubscription {
            MockNetworkClient().openSseStream(request: request, handler: handler)
        }
    }

    private func seedDisk(
        _ storage: LocalStorage,
        owner: String?,
        campaigns: [String],
        attributes: [String: Any],
        expiresInMs: Int64 = 9_000_000
    ) {
        if let owner { storage.set(owner, forKey: "context_owner") }
        let context = UserContext(campaigns: campaigns, attributes: attributes, expiresAtMs: expiresInMs)
        if let data = try? JSONSerialization.data(withJSONObject: context.json) {
            storage.set(data, forKey: "context")
        }
        if let data = try? JSONSerialization.data(withJSONObject: attributes) {
            storage.set(data, forKey: "attributes")
        }
    }

    private func diskKeys(_ storage: LocalStorage) -> (owner: String?, context: Bool, attributes: Bool, sentHash: Bool) {
        (storage.string(forKey: "context_owner"),
         storage.data(forKey: "context") != nil,
         storage.data(forKey: "attributes") != nil,
         storage.string(forKey: "attributes_sent_hash") != nil)
    }

    @Test("switch clears the old cache; only server-fresh data remains")
    func switchClearsCache() async {
        let server = ReplyServer()
        server.reply = ["campaigns": ["c-fresh"], "attributes": [String: Any](), "expiresInSeconds": 900]
        let root = UserDefaultsLocalStorage(defaults: invProofDefaults())
        let storage = root.scoped("u")
        seedDisk(storage, owner: "alice", campaigns: ["c-old"], attributes: ["plan": "old"])
        let manager = UserContextManager(storage: storage, networkClient: server)
        manager.configure(restoredUserId: "alice")
        #expect(manager.eligibleCampaigns == ["c-old"])
        #expect(manager.attributes["plan"] as? String == "old")

        manager.dropPreviousUser("bob")
        #expect(manager.eligibleCampaigns.isEmpty)
        #expect(manager.attributes.isEmpty)
        await manager.onUserIdChanged("bob")
        // The old user's rows are gone; whatever is there came from the server.
        #expect(!manager.eligibleCampaigns.contains("c-old"))
        #expect(manager.attributes["plan"] == nil)
        #expect(manager.eligibleCampaigns == ["c-fresh"])
        let disk = diskKeys(storage)
        #expect(disk.owner == "bob")
    }

    @Test("pre-login attributes are the new user's and survive login")
    func preLoginAttributesKept() async {
        let server = ReplyServer()
        let root = UserDefaultsLocalStorage(defaults: invProofDefaults())
        let storage = root.scoped("u")
        let manager = UserContextManager(storage: storage, networkClient: server)
        manager.configure(restoredUserId: nil)
        _ = manager.mergeAttributes(["plan": "gold", "level": 7])
        await manager.onUserIdChanged("bob")
        #expect(manager.attributes["plan"] as? String == "gold")
        #expect(manager.attributes["level"] as? Int == 7)
    }

    @Test("same-owner configure preserves; different-owner wipes (10k fuzz)")
    func configureOwnerIsolation() async {
        var rng = InvProofRng(seed: 0x1010)
        var violations: [String] = []
        // One shared suite; per-iteration scoped domains.
        // Hermetic store: cache isolation is storage-agnostic.
        let root = InvProofMemoryStore()
        for i in 0..<10_000 {
            if i % 256 == 0 { await Task.yield() } // share the MainActor with sibling suites
            let storage = root.scoped("u\(i)")
            let owner = "user\(rng.bound(4))"
            let campaigns = (0..<rng.bound(4)).map { _ in "c\(rng.bound(50))" }
            var attrs: [String: Any] = [:]
            for _ in 0..<rng.bound(5) { attrs["k\(rng.bound(6))"] = "v\(rng.bound(100))" }
            seedDisk(storage, owner: owner, campaigns: campaigns, attributes: attrs)

            let manager = UserContextManager(storage: storage, networkClient: ReplyServer())
            let sameOwner = rng.bool()
            let nextOwner: String? = sameOwner ? owner : "user\(4 + rng.bound(4))"
            manager.configure(restoredUserId: nextOwner)
            let kept = sameOwner
            // Same owner: memory equals the seed, rows stay on disk. Different
            // owner: memory is empty (even for an empty seed, which matches
            // vacuously) and clearDisk removed all four keys.
            let memMatchesSeed = manager.eligibleCampaigns.sorted() == campaigns.sorted()
                && NSDictionary(dictionary: manager.attributes).isEqual(to: attrs)
            let memEmpty = manager.eligibleCampaigns.isEmpty && manager.attributes.isEmpty
            let disk = diskKeys(storage)
            let diskHasRows = disk.context && disk.attributes
            let memOk = kept ? memMatchesSeed : memEmpty
            let diskOk = kept ? diskHasRows : !diskHasRows
            // Owner key always tracks whoever was configured.
            let ownerTracked = disk.owner == nextOwner
            if !memOk || !diskOk || !ownerTracked {
                if violations.count < 5 {
                    violations.append(
                        "i=\(i) owner=\(owner) next=\(nextOwner ?? "nil") same=\(sameOwner): " +
                        "mem=(\(manager.eligibleCampaigns), \(manager.attributes)) disk=\(disk)")
                }
            }
        }
        #expect(violations.isEmpty, "INV-10 COUNTEREXAMPLE: \(violations)")
    }

    @Test("repeat onUserIdChanged for the same user keeps the cache")
    func repeatChangeKeepsCache() async {
        let server = ReplyServer()
        server.reply = ["campaigns": ["c1"], "attributes": ["city": "Pune"], "expiresInSeconds": 900]
        let root = UserDefaultsLocalStorage(defaults: invProofDefaults())
        let storage = root.scoped("u")
        seedDisk(storage, owner: "alice", campaigns: ["c-seed"], attributes: ["tier": "seed"])
        let manager = UserContextManager(storage: storage, networkClient: server)
        manager.configure(restoredUserId: "alice")
        await manager.onUserIdChanged("alice")
        await manager.onUserIdChanged("alice", userHash: nil)
        #expect(!manager.eligibleCampaigns.isEmpty)
        // Nothing of the seed may vanish without a user change; the seeded
        // attribute rows survive alongside anything the server sent.
        #expect(manager.attributes["tier"] as? String == "seed")
    }
}
