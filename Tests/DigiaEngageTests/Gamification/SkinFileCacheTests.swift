import Foundation
import Testing

@testable import DigiaEngage

/// Guards the single-file skin cache: the production lines are
/// `directoryName`/`safeSkinId`, the hit/miss checks, the download
/// validation, and the LRU eviction. The network runs through
/// `MockNetworkClient`, never the wire.
@Suite("Game skin file cache", .serialized, .tags(.unit, .game))
struct SkinFileCacheTests {
    private func makeCache(
        client: MockNetworkClient? = nil, caches: URL? = nil
    ) -> (SkinFileCache, MockNetworkClient, URL) {
        let directory = caches ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("test-skins-\(UUID().uuidString)", isDirectory: true)
        let client = client ?? MockNetworkClient()
        return (
            SkinFileCache(cachesDirectory: directory, networkClient: client), client, directory)
    }

    @Test("cache directory joins sanitized skin id and version")
    func cacheKey() {
        // Guards directoryName: versions stay apart, unsafe ids stay in-root.
        #expect(SkinFileCache.directoryName(skinId: "wheel", version: 3) == "wheel/3")
        #expect(SkinFileCache.directoryName(skinId: "wheel", version: 4) == "wheel/4")
        #expect(SkinFileCache.directoryName(skinId: "../evil", version: 1) == ".._evil/1")
        #expect(SkinFileCache.safeSkinId("") == "_")
    }

    @Test("the injected CSP matches Android's SKIN_CSP_HEADER")
    func cspMatchesAndroid() {
        // Guards the cspHeader line: iOS injects character-identically what
        // Android serves, so https images, fonts and video load the same.
        #expect(SkinFileCache.cspHeader ==
            "default-src 'none'; " +
            "script-src 'self' 'unsafe-inline'; " +
            "style-src 'self' 'unsafe-inline'; " +
            "font-src 'self' https: data:; " +
            "media-src 'self' https: data:; " +
            "connect-src 'self'; " +
            "img-src 'self' https: data:")
    }

    @Test("configured caps gate the stored file")
    func configuredCaps() throws {
        // Guards the fileMaxBytes init: a session with a configured
        // skinFileMaxBytes refuses a file past it, like Android's cache.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-skins-\(UUID().uuidString)", isDirectory: true)
        let cache = SkinFileCache(
            cachesDirectory: directory, networkClient: MockNetworkClient(), fileMaxBytes: 10)

        #expect(throws: SkinFileCacheError.self) {
            try cache.store(skinId: "wheel", version: 3, data: Data(repeating: 0, count: 11))
        }
        let stored = try cache.store(skinId: "wheel", version: 3, data: Data(repeating: 0, count: 9))
        #expect(stored.lastPathComponent == SkinFileCache.fileName)
    }

    @Test("misses read nil, stores hit")
    func storeAndHit() throws {
        let (cache, _, _) = makeCache()

        #expect(cache.cachedFile(skinId: "wheel", version: 3) == nil)
        let data = Data("<html></html>".utf8)
        let file = try cache.store(skinId: "wheel", version: 3, data: data)

        // Guards the existence check in cachedFile; versions stay isolated.
        // The stored bytes carry the CSP meta tag, so equality is against
        // the injected form, not the raw input.
        #expect(cache.cachedFile(skinId: "wheel", version: 3) == file)
        #expect(try Data(contentsOf: file) == SkinFileCache.withCspMetaTag(data))
        #expect(cache.cachedFile(skinId: "wheel", version: 4) == nil)
        #expect(cache.cachedFile(skinId: "chest", version: 3) == nil)
    }

    @Test("download stores the single file and does not re-download")
    func downloadCaches() async throws {
        let (cache, client, _) = makeCache()
        let url = "https://cdn.example.com/s/wheel/3/index.html"
        client.enqueueResponse(url: url, statusCode: 200, body: "<html>v3 DigiaBridge</html>")

        let first = try await cache.download(bundleUrl: url, skinId: "wheel", version: 3)
        let second = try await cache.download(bundleUrl: url, skinId: "wheel", version: 3)

        #expect(first == second)
        #expect(client.recordedRequests.first?.sdkHeaders == false)
        // The stored copy carries the CSP meta tag.
        #expect(
            try String(data: Data(contentsOf: first), encoding: .utf8)
                == String(data: SkinFileCache.withCspMetaTag(Data("<html>v3 DigiaBridge</html>".utf8)), encoding: .utf8))
        // Guards the cached-first check in download.
        #expect(client.requestCount == 1)
    }

    @Test("bad URLs, statuses and bodies throw")
    func downloadFailures() async {
        let (cache, client, _) = makeCache()

        // Guards the scheme check: only http(s) downloads.
        await #expect(throws: SkinFileCacheError.self) {
            try await cache.download(bundleUrl: "not a url %%", skinId: "wheel", version: 1)
        }

        let url = "https://cdn.example.com/s/wheel/3/index.html"
        client.enqueueResponse(url: url, statusCode: 500, body: "")
        // Guards the status check.
        await #expect(throws: SkinFileCacheError.self) {
            try await cache.download(bundleUrl: url, skinId: "wheel", version: 2)
        }
        #expect(cache.cachedFile(skinId: "wheel", version: 2) == nil)

        // Guards the bridge-marker check: a captive portal answering 200 with
        // its own page must not be cached as the skin.
        client.enqueueResponse(url: url, statusCode: 200, body: "<html>Sign in to Wi-Fi</html>")
        await #expect(throws: SkinFileCacheError.self) {
            try await cache.download(bundleUrl: url, skinId: "wheel", version: 4)
        }
        #expect(cache.cachedFile(skinId: "wheel", version: 4) == nil)
    }

    @Test("download rejects an over-cap body as invalidFile")
    func downloadRejectsOversize() async {
        let (cache, client, _) = makeCache()
        let url = "https://cdn.example.com/s/wheel/3/index.html"
        var big = Data("DigiaBridge".utf8)
        big.append(Data(repeating: 0x61, count: SkinFileCache.singleFileMaxBytes))
        client.enqueueResponse(url: url, statusCode: 200, data: big)

        // Guards the cap check: a body past singleFileMaxBytes is
        // invalidFile, like Android's mid-stream abort — and nothing caches.
        await #expect(throws: SkinFileCacheError.self) {
            try await cache.download(bundleUrl: url, skinId: "wheel", version: 3)
        }
        #expect(cache.cachedFile(skinId: "wheel", version: 3) == nil)
    }

    @Test("a capped read stops at maxBytes + 1 instead of buffering the body whole")
    func cappedReadAbortsPastTheCap() async throws {
        let cap = SkinFileCache.singleFileMaxBytes
        let chunk = Data(repeating: 0x61, count: 64 * 1024)
        // Past the cap, delivered in chunks like a real bundle.
        let chunks = Array(repeating: chunk, count: cap / chunk.count + 2)
        SkinChunksURLProtocol.serve(chunks)
        let client = URLSessionNetworkClient(
            session: SkinChunksURLProtocol.session(),
            sessionIdProvider: { "session" },
            headerProvider: { ["X-Digia-User-Id": "user", "X-Digia-User-Hash": "proof"] })

        let response = try await client.executeCapped(
            request: NetworkRequest(url: URL(string: "https://cdn.example.com/s/wheel/3/index.html")!, sdkHeaders: false),
            maxBytes: cap)

        // Fails if: executeCapped buffers the whole body before enforcing the
        // cap — an oversized skin would peak at its full size instead of the
        // cap, unlike Android's mid-stream abort.
        #expect(response.statusCode == 200)
        #expect(response.body?.count == cap + 1)

        SkinChunksURLProtocol.serve([Data("hello".utf8)])
        let small = try await client.executeCapped(
            request: NetworkRequest(url: URL(string: "https://cdn.example.com/s/wheel/3/index.html")!, sdkHeaders: false),
            maxBytes: cap)
        #expect(small.body == Data("hello".utf8))
    }

    @Test("prefetch skips cached entries and drops failures")
    func prefetchDropsFailures() async {
        let (cache, client, _) = makeCache()
        client.enqueueResponse(
            url: "https://cdn.example.com/s/wheel/3/index.html",
            statusCode: 200, body: "<html>DigiaBridge</html>")

        await cache.prefetch([
            (bundleUrl: "https://cdn.example.com/s/wheel/3/index.html", skinId: "wheel", version: 3),
            (bundleUrl: "broken", skinId: "broken", version: 1),
        ])

        #expect(cache.cachedFile(skinId: "wheel", version: 3) != nil)
        #expect(cache.cachedFile(skinId: "broken", version: 1) == nil)
    }

    @Test("prefetch downloads one bundle at a time")
    func downloadsOneBundleAtATime() async {
        let (cache, client, _) = makeCache()
        // The serial loop below awaits each download before starting the
        // next, so the factory never overlaps with itself.
        var inFlight = 0
        var maxInFlight = 0
        client.setResponseFactory { _ in
            inFlight += 1
            maxInFlight = max(maxInFlight, inFlight)
            Thread.sleep(forTimeInterval: 0.02)
            inFlight -= 1
            return NetworkResponse(
                statusCode: 200, headers: [:],
                body: Data("<html>DigiaBridge</html>".utf8), isSuccessful: true)
        }

        // Guards the serial loop in prefetch: overlapping downloads would
        // overlap in the factory, like Android's mutex.
        await cache.prefetch([
            (bundleUrl: "https://cdn.example.com/s/a/1/index.html", skinId: "a", version: 1),
            (bundleUrl: "https://cdn.example.com/s/b/1/index.html", skinId: "b", version: 1),
        ])

        #expect(cache.cachedFile(skinId: "a", version: 1) != nil)
        #expect(cache.cachedFile(skinId: "b", version: 1) != nil)
        #expect(maxInFlight == 1)
    }

    @Test("a download that finds the same skin downloading joins it instead of fetching again")
    func concurrentDownloadsOfOneSkinFetchOnce() async throws {
        let (cache, client, _) = makeCache()
        let url = "https://cdn.example.com/s/wheel/3/index.html"
        // The first fetch stays open until a second one reaches the client, or 0.5 s pass.
        client.setResponseFactory { _ in
            let deadline = Date().addingTimeInterval(0.5)
            while client.requestCount < 2, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            return NetworkResponse(
                statusCode: 200, headers: [:],
                body: Data("<html>DigiaBridge</html>".utf8), isSuccessful: true)
        }

        // A prefetch and the open that follows it ask for the same skin together.
        async let prefetched = cache.download(bundleUrl: url, skinId: "wheel", version: 3)
        async let opened = cache.download(bundleUrl: url, skinId: "wheel", version: 3)
        let (first, second) = try await (prefetched, opened)

        // Guards the join in download: without it the second caller fetches the skin again.
        #expect(first == second)
        #expect(client.requestCount == 1)
    }

    @Test("a failed download is retried at the next prefetch")
    func failedDownloadRetriedAtNextPrefetch() async {
        let (cache, client, _) = makeCache()
        let url = "https://cdn.example.com/s/wheel/3/index.html"
        client.enqueueResponse(url: url, statusCode: 500, body: "")

        await cache.prefetch([(bundleUrl: url, skinId: "wheel", version: 3)])
        // Guards the drop in prefetch: a failed bundle is never cached.
        #expect(cache.cachedFile(skinId: "wheel", version: 3) == nil)

        // The next trigger retries: the same bundle now lands in the cache.
        client.enqueueResponse(url: url, statusCode: 200, body: "<html>DigiaBridge</html>")
        await cache.prefetch([(bundleUrl: url, skinId: "wheel", version: 3)])
        #expect(cache.cachedFile(skinId: "wheel", version: 3) != nil)
    }

    @Test("eviction drops the least-recently-used entry until under the cap")
    func lruEviction() throws {
        let (cache, _, _) = makeCache()
        // One entry stays under the 3 MB single-file cap; six of them exceed
        // the 16 MB total by one entry.
        let threeMB = 3 * 1024 * 1024
        let bytes = Data(repeating: 0x61, count: threeMB)

        for version in 1...5 {
            _ = try cache.store(skinId: "wheel", version: version, data: bytes)
        }
        let v1 = try #require(cache.fileURL(skinId: "wheel", version: 1))
        // Backdates v1 past every other write, so the order below reads off
        // recency alone and never off filesystem timestamp granularity.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -100)], ofItemAtPath: v1.path)
        // A hit refreshes recency: v1 now outlives v2.
        #expect(cache.cachedFile(skinId: "wheel", version: 1) != nil)
        _ = try cache.store(skinId: "wheel", version: 6, data: bytes)

        // Guards the oldest-first eviction: the untouched v2 is the one
        // that goes.
        #expect(cache.cachedFile(skinId: "wheel", version: 1) != nil)
        #expect(cache.cachedFile(skinId: "wheel", version: 2) == nil)
        for version in 3...6 {
            #expect(cache.cachedFile(skinId: "wheel", version: version) != nil)
        }
    }
}

/// Serves a 200 whose body arrives in the given chunks. Its own static state, not
/// `NetworkLiveTestURLProtocol`'s: the URLSession client suite runs in parallel with this one, and
/// a shared stub hands each suite the other's requests and replies.
private final class SkinChunksURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var chunks: [Data] = []

    static func serve(_ chunks: [Data]) { lock.withLock { self.chunks = chunks } }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SkinChunksURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        #expect(request.value(forHTTPHeaderField: "X-Digia-User-Hash") == nil)
        #expect(request.value(forHTTPHeaderField: "X-Digia-User-Id") == nil)
        #expect(request.value(forHTTPHeaderField: "X-Digia-Session-Id") == nil)
        let chunks = Self.lock.withLock { Self.chunks }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
