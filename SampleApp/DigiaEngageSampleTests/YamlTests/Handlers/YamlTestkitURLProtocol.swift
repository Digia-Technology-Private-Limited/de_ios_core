import Foundation
@testable import DigiaEngage

/// Serves image URLs so anchorless crops and other `URLSession` image loads
/// never hit the real network in tests, like the Android (`TestkitImages`
/// stand-in) and Flutter (`installYamlMediaStandIn`) drivers do:
/// - `testkit.local/assets/*` is served from the Test Kit's mock-server
///   directory on disk, so an anchorless crop can point at a controlled
///   per-format file (crop_stripes.png/.webp/.svg) instead of the strawberry
///   stand-in. A Test Kit asset with no file behind it falls back to the
///   strawberry for raster images (as Flutter and Android do), and 404s
///   otherwise, as the server would, so unloadable crops still drop.
/// - Every other external http(s) image URL (the fixtures' picsum and CDN
///   pictures) is answered with the Test Kit's `strawberry.jpg`, so a golden
///   shows how the picture is fitted instead of a loading placeholder.
/// - Reserved hosts (`.invalid`, `cdn.example.com`) fail, as the degradation
///   tests assert. API traffic (`app.digia.tech`, `dev.digia.tech`) is never
///   intercepted: the driver's network is injected as `overrideForTesting`,
///   not through image loading.
///
/// Fixture `{{TESTKIT_ASSET_ORIGIN}}` placeholders resolve to `file://` URLs
/// that never reach here, except videos, which the video range cache
/// downloads through `YamlTestkitVideoURLProtocol`. Installed once per process
/// from `bootForTest`, like the image stub loader.
class YamlTestkitURLProtocol: URLProtocol {
    private static var installed = false
    private static var strawberryData: Data?

    private static let rasterExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "bmp", "avif",
    ]

    static func installIfNeeded() {
        guard !installed else { return }
        installed = true
        if let workspace = FixtureLoader.workspaceURL(),
           let data = try? Data(contentsOf: workspace
               .appendingPathComponent("testkit/mock-server/assets/strawberry.jpg"))
        {
            strawberryData = data
        }
        URLProtocol.registerClass(YamlTestkitURLProtocol.self)
    }

    /// The session the engine's video range cache downloads through: an
    /// ephemeral session never sees the globally registered classes, so the
    /// protocol is set on its configuration explicitly. Same policy the SDK's
    /// own client builds its session with.
    static func mediaSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.protocolClasses = [YamlTestkitVideoURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url,
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host?.lowercased()
        else { return false }
        // Never API traffic: those have their own fakes.
        if host == "app.digia.tech" || host == "dev.digia.tech" { return false }
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let host = url.host?.lowercased() ?? ""
        // Reserved names that cannot resolve (RFC 2606) fail, as do the
        // degradation fixtures' example CDN crops: the guide drops them.
        if host.hasSuffix(".invalid") || host == "cdn.example.com" {
            answer(status: 404, data: Data())
            return
        }
        if host.hasSuffix("testkit.local"), url.path.hasPrefix("/assets/") {
            let relative = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !relative.isEmpty, !relative.contains(".."),
               let file = FixtureLoader.workspaceURL()?
                   .appendingPathComponent("testkit/mock-server")
                   .appendingPathComponent(relative),
               let data = try? Data(contentsOf: file)
            {
                answerAsset(data)
                return
            }
            // A Test Kit asset the mock server does not ship falls back to
            // the strawberry for raster images, as Flutter and Android do.
            if Self.isRasterImage(url), let strawberry = Self.strawberryData {
                answer(status: 200, data: strawberry)
            } else {
                answer(status: 404, data: Data())
            }
            return
        }
        // Every other external http(s) URL serves the strawberry stand-in for
        // images, mirroring Android's stand-in and Flutter's; anything else
        // 404s, as the server would.
        if Self.isImageURL(url), let strawberry = Self.strawberryData {
            answer(status: 200, data: strawberry)
        } else {
            answer(status: 404, data: Data())
        }
    }

    override func stopLoading() {}

    private func answer(status: Int, data: Data) {
        guard let url = request.url else { return }
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// A Test Kit asset as the mock server serves it: with its size and type,
    /// and a `Range` request answered 206 with that slice. The video engine's
    /// range cache reads videos in ranges and needs the size to cache them; a
    /// bare 200 with no headers left its player item loading forever.
    private func answerAsset(_ data: Data) {
        guard let url = request.url else { return }
        let total = data.count
        var headers = ["Content-Type": Self.mimeType(url), "Accept-Ranges": "bytes"]
        if let range = Self.byteRange(request.value(forHTTPHeaderField: "Range"), total: total) {
            headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)"
            headers["Content-Length"] = "\(range.count)"
            respond(url: url, status: 206, headers: headers, data: data.subdata(in: range))
        } else {
            headers["Content-Length"] = "\(total)"
            respond(url: url, status: 200, headers: headers, data: data)
        }
    }

    private func respond(url: URL, status: Int, headers: [String: String], data: Data) {
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// `bytes=a-b`, `bytes=a-` or `bytes=-n`, clamped to the asset; nil for no
    /// header or one this stand-in does not read (the whole asset is served).
    fileprivate static func byteRange(_ header: String?, total: Int) -> Range<Int>? {
        guard let header, header.hasPrefix("bytes="), total > 0 else { return nil }
        let parts = header.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let start: Int, end: Int
        if parts[0].isEmpty {
            guard let suffix = Int(parts[1]), suffix > 0 else { return nil }
            start = max(total - suffix, 0)
            end = total - 1
        } else {
            guard let first = Int(parts[0]), first < total else { return nil }
            start = first
            end = parts[1].isEmpty ? total - 1 : min(Int(parts[1]) ?? total - 1, total - 1)
        }
        guard start <= end else { return nil }
        return start ..< end + 1
    }

    fileprivate static func mimeType(_ url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
        }
    }

    private static func isRasterImage(_ url: URL) -> Bool {
        rasterExtensions.contains(url.pathExtension.lowercased())
    }

    private static func isImageURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return rasterExtensions.contains(ext) || ext == "svg"
    }
}

/// The video range cache's own downloads (`mediaSession`), answered as the
/// base protocol answers them, at the fake origin's boundary, as Android's
/// `YamlVideoFake` does:
/// - `requests` (read by `assertMedia`) lists every download the SDK started,
///   in arrival order. A request is a new download when it is the URL's first,
///   or when it asks for any byte this origin already sent for that URL (the
///   SDK fetching it again). A request for bytes never sent before continues
///   the URL's download: AVFoundation reads a video as a two-byte probe and
///   then the rest, two requests for one download. A request after the
///   origin broke off that URL's answer is a new download: the SDK trying again.
/// - A URL whose query has `breakoff` breaks off its first answer that runs
///   to the end of the file: half of it arrives, then the connection is
///   lost, as Android's `YamlVideoFake` does. Every later answer is whole.
/// - While `hold` is set (`stallVideos`) no answer leaves, as against a
///   stalled origin; releasing answers every waiting request in order.
final class YamlTestkitVideoURLProtocol: YamlTestkitURLProtocol {
    private static let lock = NSLock()
    private static var downloads: [String] = []
    /// Per URL, the byte ranges this origin has sent.
    private static var sent: [String: [Range<Int>]] = [:]
    /// The `breakoff` URLs whose answer this origin already broke off.
    private static var brokeOff: Set<String> = []
    /// The URLs whose last answer broke off: their next request is a new download.
    private static var retryPending: Set<String> = []
    private static var holding = false
    private static var waiting: [(YamlTestkitVideoURLProtocol, Thread)] = []

    /// Every download the SDK started since the last `reset`, as URLs, in arrival order.
    static var requests: [String] { lock.withLock { downloads } }

    /// A new install: nothing downloaded, nothing held.
    static func reset() {
        hold(false)
        lock.withLock {
            downloads.removeAll()
            sent.removeAll()
            brokeOff.removeAll()
            retryPending.removeAll()
        }
    }

    /// While true, requests wait unanswered; false answers every waiting one in order.
    static func hold(_ on: Bool) {
        let released: [(YamlTestkitVideoURLProtocol, Thread)] = lock.withLock {
            holding = on
            if on { return [] }
            defer { waiting.removeAll() }
            return waiting
        }
        for (request, thread) in released {
            request.perform(#selector(serveNow), on: thread, with: nil, waitUntilDone: false)
        }
    }

    override func startLoading() {
        let url = request.url?.absoluteString ?? ""
        let asked = Self.askedRange(request.value(forHTTPHeaderField: "Range"))
        let held: Bool = Self.lock.withLock {
            if Self.retryPending.remove(url) != nil {
                Self.downloads.append(url)
            } else if let previous = Self.sent[url] {
                if previous.contains(where: { $0.overlaps(asked) }) { Self.downloads.append(url) }
            } else {
                Self.downloads.append(url)
                Self.sent[url] = []
            }
            if Self.holding { Self.waiting.append((self, Thread.current)) }
            return Self.holding
        }
        if !held { serveNow() }
    }

    override func stopLoading() {
        Self.lock.withLock { Self.waiting.removeAll { $0.0 === self } }
    }

    @objc private func serveNow() {
        if let url = request.url, let size = Self.assetSize(url) {
            let served = Self.byteRange(request.value(forHTTPHeaderField: "Range"), total: size) ?? 0 ..< size
            let breaks: Bool = Self.lock.withLock {
                let breaks = url.query?.contains("breakoff") == true && served.upperBound == size
                    && served.count > 2 && Self.brokeOff.insert(url.absoluteString).inserted
                if breaks { Self.retryPending.insert(url.absoluteString) }
                let sentEnd = breaks ? served.lowerBound + served.count / 2 : served.upperBound
                Self.sent[url.absoluteString, default: []].append(served.lowerBound ..< sentEnd)
                return breaks
            }
            if breaks {
                breakOff(url: url, range: served, total: size)
                return
            }
        }
        super.startLoading()
    }

    /// Announces `range` of the asset, sends its first half and loses the connection.
    private func breakOff(url: URL, range: Range<Int>, total: Int) {
        let relative = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let file = FixtureLoader.workspaceURL()?
            .appendingPathComponent("testkit/mock-server").appendingPathComponent(relative),
            let data = try? Data(contentsOf: file)
        else { return }
        var headers = [
            "Content-Type": Self.mimeType(url), "Accept-Ranges": "bytes", "Content-Length": "\(range.count)",
        ]
        let partial = request.value(forHTTPHeaderField: "Range") != nil
        if partial { headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)" }
        let response = HTTPURLResponse(
            url: url, statusCode: partial ? 206 : 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data.subdata(in: range.lowerBound ..< range.lowerBound + range.count / 2))
        client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
    }

    /// The bytes a `Range` header asks for, open ends unbounded; the whole resource with none.
    private static func askedRange(_ header: String?) -> Range<Int> {
        guard let header, header.hasPrefix("bytes=") else { return 0 ..< Int.max }
        let parts = header.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let start = Int(parts[0]) else { return 0 ..< Int.max }
        guard let end = Int(parts[1]) else { return start ..< Int.max }
        return start ..< max(start, end) + 1
    }

    /// The size of the Test Kit asset behind `url`, when the mock server ships one.
    private static func assetSize(_ url: URL) -> Int? {
        guard url.host?.lowercased().hasSuffix("testkit.local") == true, url.path.hasPrefix("/assets/") else {
            return nil
        }
        let relative = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !relative.isEmpty, !relative.contains(".."),
              let path = FixtureLoader.workspaceURL()?
                  .appendingPathComponent("testkit/mock-server").appendingPathComponent(relative).path,
              let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int
        else { return nil }
        return size
    }
}
