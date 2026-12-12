import Foundation
import Testing

@testable import DigiaEngage

// Shared harness for the INV-01 … INV-16 machine proofs.
//
// Every proof replays byte-identical pseudorandom sequences (xorshift64* with a
// fixed seed per invariant), so a failure reproduces exactly. Each invariant
// file states its claim, the evidence lines it pins, the proof method
// (property fuzz ≥ 10k cases, exhaustive boundary sweep, or model check) and
// the verdict.

extension Tag {
    /// Selects exactly the invariant proofs: `xcodebuild test -only-testing-tags invariant`.
    @Tag static var invariant: Self
}

/// Deterministic xorshift64* stream. No system randomness anywhere in the proofs.
struct InvProofRng {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }

    mutating func next() -> UInt64 {
        var x = state
        x ^= x >> 12
        x ^= x << 25
        x ^= x >> 27
        state = x
        return x &* 0x2545F4914F6CDD1D
    }

    mutating func bound(_ upper: Int) -> Int {
        precondition(upper > 0, "bound requires a positive upper limit")
        return Int(next() % UInt64(upper))
    }

    /// Uniform int in [lo, hi).
    mutating func range(_ lo: Int, _ hi: Int) -> Int {
        lo + bound(hi - lo)
    }

    mutating func int64(in lo: Int64, _ hi: Int64) -> Int64 {
        lo + Int64(next() % UInt64(hi - lo))
    }

    mutating func bool() -> Bool {
        next() & 1 == 1
    }

    mutating func pick<T>(_ xs: [T]) -> T {
        xs[bound(xs.count)]
    }
}

/// Isolated UserDefaults suite; never touches the host app's or other suites'.
func invProofDefaults() -> UserDefaults {
    UserDefaults(suiteName: "digia.invproof.\(UUID().uuidString)")!
}

/// A 200 campaign-bundle reply carrying `campaigns` (default: the empty bundle).
func invProofBundle200(campaigns: [[String: Any]] = []) -> NetworkResponse {
    let data = try! JSONSerialization.data(withJSONObject: ["campaigns": campaigns])
    return NetworkResponse(statusCode: 200, headers: [:], body: data, isSuccessful: true)
}

func invProofTrigger(key: String, id: String) -> CEPTriggerPayload {
    CEPTriggerPayload(cepCampaignId: id, campaignKey: key, cepMetadata: [:])
}

/// Held-bundle network double that also counts bundle requests, so the proofs
/// can assert single-flight and generation guards.
final class InvProofHeldClient: NetworkClient, @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<NetworkResponse, Error>?
    private var result: Result<NetworkResponse, Error>?
    private var bundleRequests = 0

    func bundleRequestCount() -> Int {
        lock.withLock { bundleRequests }
    }

    /// Forgets a stored answer, so the next bundle request is held again.
    func reset() {
        lock.withLock { result = nil }
    }

    func release(_ result: Result<NetworkResponse, Error>) {
        lock.lock()
        let waiter = self.waiter
        self.waiter = nil
        if waiter == nil { self.result = result }
        lock.unlock()
        waiter?.resume(with: result)
    }

    func execute(request: NetworkRequest) async throws -> NetworkResponse {
        if request.url.absoluteString.hasSuffix("/getCampaignBundle") {
            lock.withLock { bundleRequests += 1 }
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let result {
                    lock.unlock()
                    continuation.resume(with: result)
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        }
        return NetworkResponse(statusCode: 200, headers: [:], body: Data("{}".utf8), isSuccessful: true)
    }

    func executeCapped(request: NetworkRequest, maxBytes: Int) async throws -> NetworkResponse {
        let response = try await execute(request: request)
        guard let body = response.body, body.count > maxBytes else { return response }
        return NetworkResponse(
            statusCode: response.statusCode,
            headers: response.headers,
            body: Data(body.prefix(maxBytes + 1)),
            isSuccessful: response.isSuccessful)
    }

    func executeMultipart(request: MultipartUploadRequest) async throws -> NetworkResponse {
        NetworkResponse(statusCode: 200, headers: [:], body: nil, isSuccessful: true)
    }

    func openSseStream(request: NetworkRequest, handler: any SseStreamHandler) -> any CancellableSubscription {
        MockNetworkClient().openSseStream(request: request, handler: handler)
    }
}

/// An isolated SDK wired to `network`, with a host mounted so routing never
/// drops `host_not_mounted`. Caller owns cleanup via `resetForTesting()`.
@MainActor
func invProofSDK(network: any NetworkClient) -> SDKInstance {
    let sdk = SDKInstance(
        defaults: invProofDefaults(),
        legacyDefaults: invProofDefaults(),
        makeNetworkClient: { _ in network })
    sdk.onHostMounted(SDKInstance.testHostId)
    return sdk
}

/// An SDK driven to `.ready` on the empty bundle.
@MainActor
func invProofReadySDK(
    network: InvProofHeldClient,
    campaigns: [[String: Any]] = []
) async throws -> SDKInstance {
    network.release(.success(invProofBundle200(campaigns: campaigns)))
    let sdk = invProofSDK(network: network)
    try await sdk.initialize(DigiaConfig(apiKey: "inv-proof-key"))
    for _ in 0..<300 where sdk.sdkState != .ready {
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    return sdk
}

/// An SDK whose campaign fetch fails (the mock answers 404 to everything).
@MainActor
func invProofFailedSDK() async throws -> (SDKInstance, MockNetworkClient) {
    let network = MockNetworkClient()
    let sdk = invProofSDK(network: network)
    try await sdk.initialize(DigiaConfig(apiKey: "inv-proof-key"))
    return (sdk, network)
}

/// Boxed clock + session for manager doubles: closures capture the box, the
/// proof mutates its properties. Passing the same `var`s as `inout` while a
/// manager's escaping closures also capture them trips Swift's exclusivity
/// checker, so the shared state lives behind a reference.
final class InvProofClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Int64
    private var _session: String
    init(now: Int64, session: String) { _now = now; _session = session }
    var now: Int64 {
        get { lock.withLock { _now } }
        set { lock.withLock { _now = newValue } }
    }
    var session: String {
        get { lock.withLock { _session } }
        set { lock.withLock { _session = newValue } }
    }
}

/// Hermetic in-memory `LocalStorage`: identical protocol semantics to
/// `UserDefaultsLocalStorage` (typed reads, remove-on-nil, `domain.key`
/// scoping) with no daemon, no files, no cross-test interference. Used by
/// every ≥10k-case loop; a handful of tests still pin the real UserDefaults
/// path (fresh mint, raw JSON rows, corruption sweep).
final class InvProofMemoryStore: LocalStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    /// Test-only wrong-type injection (mirrors a corrupt plist value).
    func setRaw(_ value: Any?, forKey key: String) {
        lock.withLock {
            if let value { values[key] = value } else { values.removeValue(forKey: key) }
        }
    }

    func string(forKey key: String) -> String? {
        lock.withLock { values[key] as? String }
    }

    func set(_ value: String?, forKey key: String) {
        lock.withLock {
            if let value { values[key] = value } else { values.removeValue(forKey: key) }
        }
    }

    func bool(forKey key: String) -> Bool {
        lock.withLock { values[key] as? Bool ?? false }
    }

    func set(_ value: Bool, forKey key: String) {
        lock.withLock { values[key] = value }
    }

    func integer(forKey key: String) -> Int {
        lock.withLock { values[key] as? Int ?? 0 }
    }

    func set(_ value: Int, forKey key: String) {
        lock.withLock { values[key] = value }
    }

    func double(forKey key: String) -> Double {
        lock.withLock { values[key] as? Double ?? 0 }
    }

    func set(_ value: Double, forKey key: String) {
        lock.withLock { values[key] = value }
    }

    func data(forKey key: String) -> Data? {
        lock.withLock { values[key] as? Data }
    }

    func set(_ value: Data?, forKey key: String) {
        lock.withLock {
            if let value { values[key] = value } else { values.removeValue(forKey: key) }
        }
    }

    func removeObject(forKey key: String) {
        lock.withLock { values.removeValue(forKey: key) }
    }

    func scoped(_ domain: String) -> LocalStorage {
        ScopedLocalStorage(parent: self, domain: domain)
    }
}

/// Polls until `condition()` holds or `iterations` sleeps elapse.
@MainActor
func invProofPoll(_ iterations: Int = 200, _ condition: @autoclosure () -> Bool) async throws {    for _ in 0..<iterations where !condition() {
        try await Task.sleep(nanoseconds: 10_000_000)
    }
}
