import Foundation
import Testing

@testable import DigiaEngage

// INV-23 — The skin http gate admits only exact GET/POST to allowlisted paths.
//
// Evidence: Sources/DigiaEngage/api/internal/gamification/GameHttpBridge.swift:23-41
//   (validatedPath: one 1…64 ASCII-alphanumeric segment starting with a letter,
//   never grantChance; httpMethod: only exact GET/POST; endpoint shape),
//   :43-50 (jsonData), :116-152 (send: 2xx/4xx succeed with status+body, 5xx is
//   server, anything else network, timeouts are timeout; the method rides
//   verbatim and lowercase never reaches the network), :99-107 (reject legs
//   carry no status; failure legs carry the outcome status).
//
// Claim: validatedPath admits exactly the documented set; anything else —
//   including grantChance — is nil; only "GET"/"POST" run; the send mapping
//   answers success for 2xx/4xx (body passthrough, nil when absent or not an
//   object), server for 5xx, network for 3xx and transport failures, timeout for
//   timeouts including wrapped ones; rejects report no status, failures report
//   the outcome status.
// Proof: 10,000-case allowlist fuzz against the documented predicate +
//   boundary/literal table + send-mapping matrix on a canned client +
//   wrapped-timeout and no-network-on-reject pins.
// Verdict: PROVEN (machine check below).

@Suite("INV-23 skin http gate admits only exact GET/POST to allowlisted paths", .serialized, .tags(.invariant, .unit, .game))
@MainActor
struct Inv23SkinHttpGate {
    private final class Inv23FakeClient: NetworkClient, @unchecked Sendable {
        enum Result { case success(status: Int, body: Any?), failure(Error) }
        private let result: Result
        private(set) var hits = 0
        private(set) var lastURL: URL?
        private(set) var lastMethod: HTTPMethod?
        init(result: Result) { self.result = result }
        func execute(request: NetworkRequest) async throws -> NetworkResponse {
            hits += 1
            lastURL = request.url
            lastMethod = request.method
            switch result {
            case .success(let status, let body):
                let data: Data? = {
                    guard let body else { return nil }
                    if let text = body as? String { return text.data(using: .utf8) }
                    return try? JSONSerialization.data(withJSONObject: body)
                }()
                return NetworkResponse(statusCode: status, headers: [:], body: data)
            case .failure(let error): throw error
            }
        }
        func executeCapped(request: NetworkRequest, maxBytes: Int) async throws -> NetworkResponse {
            try await execute(request: request)
        }
        func executeMultipart(request: MultipartUploadRequest) async throws -> NetworkResponse {
            throw URLError(.unsupportedURL)
        }
        func openSseStream(request: NetworkRequest, handler: any SseStreamHandler) -> any CancellableSubscription {
            Inv23DeadSub()
        }
        private final class Inv23DeadSub: CancellableSubscription, @unchecked Sendable {
            func cancel() {}
        }
    }

    private func modelValid(_ raw: String?) -> String? {
        guard let path = raw, path != "grantChance" else { return nil }
        guard (1...64).contains(path.utf8.count) else { return nil }
        guard let first = path.unicodeScalars.first,
              (first >= "A" && first <= "Z") || (first >= "a" && first <= "z")
        else { return nil }
        guard path.unicodeScalars.allSatisfy({ s in
            (s >= "A" && s <= "Z") || (s >= "a" && s <= "z") || (s >= "0" && s <= "9")
        }) else { return nil }
        return path
    }

    @Test("method gate: only exact GET and POST exist")
    func methodGate() {
        #expect(GameHttpBridge.httpMethod("GET") == .get)
        #expect(GameHttpBridge.httpMethod("POST") == .post)
        for raw in ["get", "post", "Get", "PUT", "DELETE", "PATCH", "", "GET ", " GET", nil] {
            #expect(GameHttpBridge.httpMethod(raw) == nil, "method=\(String(describing: raw))")
        }
    }

    @Test("allowlist literals and boundaries")
    func allowlistLiterals() {
        #expect(GameHttpBridge.validatedPath("play") == "play")
        #expect(GameHttpBridge.validatedPath("getRewards") == "getRewards")
        #expect(GameHttpBridge.validatedPath("A") == "A")
        #expect(GameHttpBridge.validatedPath("a0") == "a0")
        #expect(GameHttpBridge.validatedPath(String(repeating: "a", count: 64)) != nil)
        #expect(GameHttpBridge.validatedPath("grantChance") == nil)
        for raw in ["", "1abc", "a/b", "../play", "a.b", "a b", "play ", " abc",
                    "a-b", "_a", "é", "play?x=1", String(repeating: "a", count: 65), nil]
        {
            #expect(GameHttpBridge.validatedPath(raw) == nil, "path=\(String(describing: raw))")
        }
    }

    @Test("endpoint shape carries the validated path under the gamification API")
    func endpointShape() {
        let url = GameHttpBridge.endpoint(baseUrl: "https://app.digia.tech", path: "play")
        #expect(url?.absoluteString == "https://app.digia.tech/api/v1/engage/sdk/gamification/play")
    }

    @Test("10k paths match the documented allowlist predicate")
    func fuzzAllowlist() {
        var rng = InvProofRng(seed: 0x2311)
        let alphabet = ["a", "Z", "0", "_", "-", ".", "/", " ", "?", "=", "é", "\t",
                        "play", "grantChance", "getRewards", "STATE", "a1"]
        var violations: [String] = []
        for i in 0..<10_000 {
            let n = rng.bound(70)
            let raw: String? = rng.bound(20) == 0 ? nil : (0..<n).map { _ in rng.pick(alphabet) }.joined()
            let got = GameHttpBridge.validatedPath(raw)
            let want = modelValid(raw)
            if got != want {
                if violations.count < 5 {
                    violations.append("i=\(i) path=\(String(describing: raw)) want=\(String(describing: want)) got=\(String(describing: got))")
                }
            }
        }
        #expect(violations.isEmpty, "INV-23 COUNTEREXAMPLE: \(violations)")
    }

    @Test("2xx and 4xx succeed with the body; empty or non-object bodies read nil")
    func successPassthrough() async {
        for status in [200, 201, 204, 400, 403, 404, 429] {
            let client = Inv23FakeClient(result: .success(status: status, body: ["reason": "r\(status)"]))
            let result = await GameHttpBridge.send(
                client: client, baseUrl: "https://app.digia.tech", headers: [:],
                method: status < 300 ? "POST" : "GET", path: "rewards", body: nil)
            guard case .success(let success) = result else {
                Issue.record("status \(status) should succeed")
                continue
            }
            #expect(success.status == status)
            #expect((success.body?["reason"] as? String) == "r\(status)")
        }
        let empty = Inv23FakeClient(result: .success(status: 200, body: nil))
        let emptyResult = await GameHttpBridge.send(
            client: empty, baseUrl: "https://app.digia.tech", headers: [:],
            method: "GET", path: "rewards", body: nil)
        guard case .success(let emptySuccess) = emptyResult else {
            Issue.record("empty body should succeed")
            return
        }
        #expect(emptySuccess.body == nil)
        let array = Inv23FakeClient(result: .success(status: 200, body: "[1,2]"))
        let arrayResult = await GameHttpBridge.send(
            client: array, baseUrl: "https://app.digia.tech", headers: [:],
            method: "GET", path: "rewards", body: nil)
        guard case .success(let arraySuccess) = arrayResult else {
            Issue.record("array body should succeed with nil body")
            return
        }
        #expect(arraySuccess.body == nil)
    }

    @Test("5xx is server, 3xx and transport failures are network, timeouts are timeout")
    func failureMapping() async {
        for status in [500, 503] {
            let client = Inv23FakeClient(result: .success(status: status, body: [:]))
            let result = await GameHttpBridge.send(
                client: client, baseUrl: "https://app.digia.tech", headers: [:],
                method: "GET", path: "rewards", body: nil)
            guard case .failure(let failure) = result else {
                Issue.record("status \(status) should fail")
                continue
            }
            #expect(failure.code == .server)
            #expect(failure.status == status)
            let failed = GameHttpBridge.failedCall(method: "GET", path: "rewards", failure: failure)
            #expect(failed.status == status)
        }
        let redirect = Inv23FakeClient(result: .success(status: 302, body: [:]))
        let redirectResult = await GameHttpBridge.send(
            client: redirect, baseUrl: "https://app.digia.tech", headers: [:],
            method: "GET", path: "rewards", body: nil)
        guard case .failure(let redirectFailure) = redirectResult else {
            Issue.record("302 should fail")
            return
        }
        #expect(redirectFailure.code == .network)
        #expect(redirectFailure.status == 302)

        let down = Inv23FakeClient(result: .failure(URLError(.notConnectedToInternet)))
        let downResult = await GameHttpBridge.send(
            client: down, baseUrl: "https://app.digia.tech", headers: [:],
            method: "POST", path: "play", body: nil)
        guard case .failure(let downFailure) = downResult else {
            Issue.record("transport failure should fail")
            return
        }
        #expect(downFailure.code == .network)
        #expect(downFailure.status == nil)

        let timingOut = Inv23FakeClient(result: .failure(URLError(.timedOut)))
        let timeoutResult = await GameHttpBridge.send(
            client: timingOut, baseUrl: "https://app.digia.tech", headers: [:],
            method: "POST", path: "play", body: nil)
        guard case .failure(let timeoutFailure) = timeoutResult else {
            Issue.record("timeout should fail timeout")
            return
        }
        #expect(timeoutFailure.code == .timeout)
        #expect(timeoutFailure.status == nil)

        let wrapped = Inv23FakeClient(result: .failure(NSError(
            domain: "test", code: 1, userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)])))
        let wrappedResult = await GameHttpBridge.send(
            client: wrapped, baseUrl: "https://app.digia.tech", headers: [:],
            method: "POST", path: "play", body: nil)
        guard case .failure(let wrappedFailure) = wrappedResult else {
            Issue.record("wrapped timeout should fail timeout")
            return
        }
        #expect(wrappedFailure.code == .timeout)
    }

    @Test("a lowercase method answers bad_request without touching the network")
    func lowercaseNeverRuns() async {
        let client = Inv23FakeClient(result: .success(status: 200, body: ["isSuccess": true]))
        let result = await GameHttpBridge.send(
            client: client, baseUrl: "https://app.digia.tech", headers: [:],
            method: "post", path: "play", body: nil)
        guard case .failure(let failure) = result else {
            Issue.record("lowercase method should fail")
            return
        }
        #expect(failure.code == .badRequest)
        #expect(client.hits == 0)
        #expect(client.lastURL == nil)
    }

    @Test("reject legs carry no status; jsonData round-trips objects only")
    func rejectLegs() {
        let rejected = GameHttpBridge.rejectedCall(method: "POST", path: "play", code: .badRequest)
        #expect(rejected == GameHttpBridge.FailedCall(method: "POST", path: "play", code: .badRequest, status: nil))
        let body = ["chanceId": "c", "n": 3] as [String: Any]
        let data = GameHttpBridge.jsonData(body)
        #expect(data != nil)
        #expect((try? JSONSerialization.jsonObject(with: data!) as? [String: Any])?["chanceId"] as? String == "c")
        // NaN is not JSON: the body fails to encode.
        #expect(GameHttpBridge.jsonData(["x": Double.nan]) == nil)
    }
}
