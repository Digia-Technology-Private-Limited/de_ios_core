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
/// that never reach here. Installed once per process from `bootForTest`, like
/// the image stub loader.
final class YamlTestkitURLProtocol: URLProtocol {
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
        configuration.protocolClasses = [YamlTestkitURLProtocol.self]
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
    private static func byteRange(_ header: String?, total: Int) -> Range<Int>? {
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

    private static func mimeType(_ url: URL) -> String {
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
