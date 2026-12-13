import Foundation
import Testing

@testable import DigiaEngage

// INV-33 — Capture envelopes serialize to the pinned wire; uploads map every leg.
//
// Evidence: Sources/DigiaEngage/capture/capture_model.swift:113-238 (the
//   envelope wire: schemaVersion 1, logicalPx window/appContent with pixel
//   scale, physicalPx screenshot, profile/traversal blocks, per-node
//   id/parentId/childIndex/rect/visibility/type/scroll),
//   capture/capture_session.swift:23-66 (upload: the envelope rides as a
//   `capture` text field with one capture.png file; 2xx without a usable
//   assetId is invalidResponse; non-2xx is server(status); throws are
//   transportFailed; both asset-id shapes accept).
//
// Claim: jsonBytes emits the documented wire shape (units, orientation,
//   visibility strings, null parent for roots, omitted scroll when absent);
//   upload accepts both asset-id shapes and rejects every other outcome with
//   its documented reason.
// Proof: wire-shape pin on a fixed envelope + node-variant sweep + upload
//   matrix on a canned multipart client asserting fields, file, and mapping.
// Verdict: PROVEN (machine check below).

@Suite("INV-33 capture envelope wire and upload mapping", .serialized, .tags(.invariant, .unit, .capture))
@MainActor
struct Inv33CaptureEnvelopeUpload {
    private final class Inv33FakeClient: NetworkClient, @unchecked Sendable {
        enum Result { case success(status: Int, body: Data?), failure(Error) }
        private let result: Result
        private(set) var last: MultipartUploadRequest?
        init(result: Result) { self.result = result }
        func execute(request: NetworkRequest) async throws -> NetworkResponse {
            throw URLError(.unsupportedURL)
        }
        func executeCapped(request: NetworkRequest, maxBytes: Int) async throws -> NetworkResponse {
            throw URLError(.unsupportedURL)
        }
        func executeMultipart(request: MultipartUploadRequest) async throws -> NetworkResponse {
            last = request
            switch result {
            case .success(let status, let body):
                return NetworkResponse(statusCode: status, headers: [:], body: body)
            case .failure(let error): throw error
            }
        }
        func openSseStream(request: NetworkRequest, handler: any SseStreamHandler) -> any CancellableSubscription {
            Inv33DeadSub()
        }
        private final class Inv33DeadSub: CancellableSubscription, @unchecked Sendable {
            func cancel() {}
        }
    }

    private func envelope() -> PageCaptureEnvelopeV1 {
        PageCaptureEnvelopeV1(
            pageKey: "home", binding: "main", devicePlatform: .ios,
            source: CaptureSourceFrame(
                density: 3, windowBoundsPx: CaptureEdgeRect(left: 0, top: 0, right: 390, bottom: 844),
                appContentBoundsPx: CaptureEdgeRect(left: 0, top: 47, right: 390, bottom: 810),
                orientation: .portrait, layoutDirection: .ltr),
            screenshotSizePx: CaptureSize(width: 1170, height: 2532),
            appVersion: "1.2.3", appBuildNumber: "45", sdkVersion: "4.3.2",
            profile: CaptureProfile(includeText: true, includeImagesAndMedia: false,
                                    includeOtherStructuralNodes: true),
            traversal: CaptureTraversalFacts(elapsedMs: 12.5, visitedNodeCount: 9, capturedNodeCount: 2),
            nodes: [
                CaptureStructuralNode(
                    nodeId: "0", parentId: nil, childIndex: 0,
                    rootBoundsPx: CaptureEdgeRect(left: 0, top: 0, right: 390, bottom: 844),
                    fullyVisible: true, nodeType: .container, scrollAxis: .vertical),
                CaptureStructuralNode(
                    nodeId: "0.1", parentId: "0", childIndex: 1,
                    rootBoundsPx: CaptureEdgeRect(left: 10, top: 800, right: 380, bottom: 900),
                    fullyVisible: false, nodeType: .text, scrollAxis: nil),
            ])
    }

    @Test("the envelope wire carries the pinned shape")
    func envelopeWire() throws {
        let data = try #require(CaptureEnvelopeSerializer.jsonBytes(envelope()))
        let wire = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(wire["schemaVersion"] as? Int == 1)
        #expect(wire["platform"] as? String == "ios")
        #expect(wire["unit"] as? String == "logicalPx")
        #expect(wire["pixelScale"] as? Double == 3)
        #expect(wire["orientation"] as? String == "portrait")
        #expect(wire["layoutDirection"] as? String == "ltr")
        #expect(wire["pageKey"] as? String == "home")
        let window = try #require(wire["window"] as? [String: Any])
        #expect([window["x"] as? Int, window["y"] as? Int,
                 window["w"] as? Int, window["h"] as? Int] == [0, 0, 390, 844])
        let shot = try #require(wire["screenshot"] as? [String: Any])
        #expect(shot["unit"] as? String == "physicalPx")
        #expect(shot["widthPx"] as? Int == 1170)
        #expect(shot["heightPx"] as? Int == 2532)
        let profile = try #require(wire["captureProfile"] as? [String: Any])
        #expect(profile["includeText"] as? Bool == true)
        #expect(profile["includeImagesAndMedia"] as? Bool == false)
        #expect(profile["includeOtherStructuralNodes"] as? Bool == true)
        let traversal = try #require(wire["traversal"] as? [String: Any])
        #expect(traversal["visitedNodeCount"] as? Int == 9)
        #expect(traversal["capturedNodeCount"] as? Int == 2)
        let nodes = try #require(wire["nodes"] as? [[String: Any]])
        try #require(nodes.count == 2)
        #expect(nodes[0]["id"] as? String == "0")
        #expect(nodes[0]["parentId"] is NSNull)
        #expect(nodes[0]["childIndex"] as? Int == 0)
        #expect(nodes[0]["viewportVisibility"] as? String == "fullyVisible")
        #expect(nodes[0]["nodeType"] as? String == "container")
        #expect(nodes[0]["scrollAxis"] as? String == "vertical")
        #expect(nodes[1]["parentId"] as? String == "0")
        #expect(nodes[1]["viewportVisibility"] as? String == "partiallyVisible")
        #expect(nodes[1]["nodeType"] as? String == "text")
        #expect(nodes[1]["scrollAxis"] == nil)
    }

    @Test("node type and visibility strings ride the wire verbatim")
    func nodeWireStrings() throws {
        var rng = InvProofRng(seed: 0x3311)
        let types: [CaptureNodeType] = [.interactive, .text, .image, .container, .unknown]
        for i in 0..<100 {
            let type = types[rng.bound(types.count)]
            let full = rng.bool()
            var env = envelope()
            env = PageCaptureEnvelopeV1(
                pageKey: env.pageKey, binding: env.binding, devicePlatform: env.devicePlatform,
                source: env.source, screenshotSizePx: env.screenshotSizePx, appVersion: env.appVersion,
                appBuildNumber: env.appBuildNumber, sdkVersion: env.sdkVersion, profile: env.profile,
                traversal: env.traversal,
                nodes: [CaptureStructuralNode(
                    nodeId: "n\(i)", parentId: nil, childIndex: 0,
                    rootBoundsPx: CaptureEdgeRect(left: 0, top: 0, right: 10, bottom: 10),
                    fullyVisible: full, nodeType: type, scrollAxis: nil)])
            let data = try #require(CaptureEnvelopeSerializer.jsonBytes(env))
            let wire = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let nodes = try #require(wire["nodes"] as? [[String: Any]])
            #expect(nodes.first?["nodeType"] as? String == type.rawValue)
            #expect(nodes.first?["viewportVisibility"] as? String == (full ? "fullyVisible" : "partiallyVisible"))
        }
    }

    @Test("upload accepts both asset-id shapes and maps every other leg")
    func uploadMapping() async throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        // Top-level assetId.
        do {
            let client = Inv33FakeClient(result: .success(
                status: 200, body: try JSONSerialization.data(withJSONObject: ["assetId": "a1"])))
            let uploader = URLSessionCaptureUploader(networkClient: client)
            let result = await uploader.upload(envelope: envelope(), png: png)
            #expect(result == .accepted(assetId: "a1"))
            let sent = try #require(client.last)
            #expect(sent.url.absoluteString == DigiaEndpoints.recordPageCapture)
            #expect(sent.files.count == 1)
            #expect(sent.files.first?.fieldName == "file")
            #expect(sent.files.first?.fileName == "capture.png")
            #expect(sent.files.first?.mimeType == "image/png")
            #expect(sent.files.first?.data == png)
            let captureText = try #require(sent.formFields["capture"])
            let captureData = try #require(captureText.data(using: .utf8))
            let captureJson = try #require(JSONSerialization.jsonObject(with: captureData) as? [String: Any])
            #expect(captureJson["schemaVersion"] as? Int == 1)
        }
        // Nested data.response.assetId.
        do {
            let client = Inv33FakeClient(result: .success(status: 200, body: try JSONSerialization.data(
                withJSONObject: ["data": ["response": ["assetId": "a2"]]])))
            let uploader = URLSessionCaptureUploader(networkClient: client)
            #expect(await uploader.upload(envelope: envelope(), png: png) == .accepted(assetId: "a2"))
        }
        // 2xx without a usable asset id is invalidResponse.
        for body in ["{}", "{\"assetId\":\"\"}", "{\"assetId\":null}", "[1,2]", "not json"] as [String] {
            let client = Inv33FakeClient(result: .success(
                status: 200, body: body.data(using: .utf8)))
            let uploader = URLSessionCaptureUploader(networkClient: client)
            #expect(await uploader.upload(envelope: envelope(), png: png) == .rejected(.invalidResponse),
                    "body=\(body)")
        }
        // Non-2xx is server(status); throws are transportFailed.
        for status in [400, 404, 500] {
            let client = Inv33FakeClient(result: .success(status: status, body: Data()))
            let uploader = URLSessionCaptureUploader(networkClient: client)
            #expect(await uploader.upload(envelope: envelope(), png: png) == .rejected(.server(status: status)))
        }
        let down = Inv33FakeClient(result: .failure(URLError(.notConnectedToInternet)))
        let downloader = URLSessionCaptureUploader(networkClient: down)
        #expect(await downloader.upload(envelope: envelope(), png: png) == .rejected(.transportFailed))
    }
}
