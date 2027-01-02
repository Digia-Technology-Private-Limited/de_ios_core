import Foundation
import Network
import SQLite3
import Testing
@testable import DigiaEngage

/// The media the launch splash downloads, as a splash test shapes it (`mockMedia`), and what the
/// downloader was asked for (`assertMediaRequests`).
///
/// Two transports, both behind the SDK's own downloader seam (`SplashController(download:)`):
/// - `fake` (default): this class answers in process. A rule shapes the answer; the failure kinds it
///   throws are the ones the real downloader reports for the same cause.
/// - `real`: the SDK's real `SplashDownloader` fetches over HTTP from `YamlMediaServer`, a loopback
///   server that serves the Test Kit assets and applies the same rules on the wire. The driver wraps the
///   downloader only to map `https://testkit.local/` to the loopback origin.
///
/// A request is logged when the downloader is called, before a rule answers, so a request that fails
/// or hangs still counts as asked. A file the store already holds is never asked for: the store decides.
final class YamlSplashMedia: @unchecked Sendable {
    struct Rule {
        var match = ""
        var status = 200
        var bytes: Int?
        var body: String?
        var contentType: String?
        var declaredLength: Int?
        var chunked = false
        var refuse = false
        var hang = false
        var delayMs = 0
        var headers: [String: String] = [:]
    }

    enum Transport { case fake, real }

    /// One request as the loopback server saw it (real transport): its path and lowercased header names.
    struct WireRequest {
        let target: String
        let headers: [String: String]
    }

    private let lock = NSLock()
    private var _rules: [Rule] = []
    private var _serveAnyHost = false
    private var _transport: Transport = .fake
    private var _asked: [String] = []
    private var _held: [CheckedContinuation<Void, Never>] = []
    private var _wire: [WireRequest] = []
    private var server: YamlMediaServer?

    // MARK: Configuration (`mockMedia`)

    var rules: [Rule] { lock.withLock { _rules } }
    var serveAnyHost: Bool { lock.withLock { _serveAnyHost } }
    var transport: Transport { lock.withLock { _transport } }

    /// The whole behaviour at once: an argument left out is back at its default.
    func configure(transport: Transport, serveAnyHost: Bool, rules: [Rule]) async throws {
        lock.withLock {
            _transport = transport
            _serveAnyHost = serveAnyHost
            _rules = rules
        }
        if transport == .real {
            if lock.withLock({ server }) == nil {
                let started = YamlMediaServer(media: self)
                try await started.start()
                lock.withLock { server = started }
            }
        } else {
            stopServer()
        }
    }

    private func stopServer() {
        let old = lock.withLock { () -> YamlMediaServer? in
            let current = server
            server = nil
            return current
        }
        old?.stop()
    }

    /// The process is over: nothing is held, nothing listens, the defaults are back.
    func reset() {
        _ = release()
        stopServer()
        lock.withLock {
            _rules = []
            _serveAnyHost = false
            _transport = .fake
            _asked = []
            _wire = []
        }
    }

    // MARK: What was asked

    /// A new splash process: its requests start from none.
    func startLaunch() {
        lock.withLock {
            _asked = []
            _wire = []
        }
    }

    var asked: [String] { lock.withLock { _asked } }
    var wire: [WireRequest] { lock.withLock { _wire } }
    func record(wire request: WireRequest) { lock.withLock { _wire.append(request) } }

    /// Downloads a `hang` rule holds, which a settle does not wait for.
    var heldCount: Int { lock.withLock { _held.count } }

    /// Whether any rule holds its downloads (so a selection round that waits on one is not busy).
    var hasHangRule: Bool { lock.withLock { _rules.contains { $0.hang } } }

    /// Completes every held download as its rule would have answered, and stops holding. False when
    /// nothing was held.
    func release() -> Bool {
        let held = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            for index in _rules.indices { _rules[index].hang = false }
            let all = _held
            _held = []
            return all
        }
        held.forEach { $0.resume() }
        return !held.isEmpty
    }

    // MARK: The downloader

    /// The SDK's downloader seam.
    @Sendable func download(_ url: String) async throws -> Data {
        lock.withLock { _asked.append(url) }
        let rule = matching(url)
        if let rule, rule.hang {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.withLock { _held.append(continuation) }
            }
        }
        if let rule, rule.delayMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(rule.delayMs) * 1_000_000)
        }
        switch transport {
        case .fake:
            return try answer(url, rule)
        case .real:
            return try await overTheWire(url)
        }
    }

    func matching(_ text: String) -> Rule? {
        rules.first { !$0.match.isEmpty && text.contains($0.match) }
    }

    private func answer(_ url: String, _ rule: Rule?) throws -> Data {
        if let rule {
            if rule.refuse { throw SplashDownloadError.network }
            if !(200...299).contains(rule.status) { throw SplashDownloadError.badResponse }
            if let body = rule.body { return Data(body.utf8) }
            // The store judges the size and an empty body, as it does for what the real downloader returns.
            if let bytes = rule.bytes { return Data(count: bytes) }
        }
        return try standIn(for: url)
    }

    /// The Test Kit media a URL names, or the strawberry for a missing picture (unless `failMissing`).
    func standIn(for urlString: String) throws -> Data {
        guard let url = URL(string: urlString), url.scheme?.lowercased() == "https" else {
            throw SplashDownloadError.badResponse
        }
        let host = url.host?.lowercased()
        let anyHost = serveAnyHost && host != "testkit.local"
        guard host == "testkit.local" || serveAnyHost else { throw SplashDownloadError.badResponse }
        guard let workspace = FixtureLoader.workspaceURL() else { throw SplashDownloadError.network }
        let assets = workspace.appendingPathComponent("testkit/mock-server")
        let strawberry = { try? Data(contentsOf: assets.appendingPathComponent("assets/strawberry.jpg")) }
        if anyHost {
            // A CDN host the kit does not have: the Test Kit asset of that file name, or the stand-in.
            let name = url.lastPathComponent
            if !name.isEmpty, !name.contains(".."),
               let data = try? Data(contentsOf: assets.appendingPathComponent("assets/\(name)"))
            {
                return data
            }
            guard let data = strawberry() else { throw SplashDownloadError.network }
            return data
        }
        let relative = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !relative.isEmpty, !relative.contains(".."),
           let data = try? Data(contentsOf: assets.appendingPathComponent(relative))
        {
            return data
        }
        // A Test Kit asset the mock server does not ship is the strawberry, unless `mockMedia failMissing`.
        guard !YamlImageStubLoader.failMissing, let data = strawberry() else {
            throw SplashDownloadError.badResponse
        }
        return data
    }

    // MARK: Real transport

    private func overTheWire(_ urlString: String) async throws -> Data {
        guard let origin = lock.withLock({ server })?.origin,
              let url = URL(string: urlString), url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "testkit.local" || serveAnyHost
        else { throw SplashDownloadError.badResponse }
        var target = url.path.isEmpty ? "/" : url.path
        if let query = url.query { target += "?\(query)" }
        return try await SplashDownloader.download(origin + target)
    }
}

/// A loopback HTTP server for the real transport: it serves the Test Kit assets and applies the media rules
/// on the wire (status, size, a declared length, a chunked body, a refused connection) and records what each
/// request carried. HTTP/1.1, one request per connection.
final class YamlMediaServer: @unchecked Sendable {
    private let media: YamlSplashMedia
    private let queue = DispatchQueue(label: "yaml.media.loopback")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    init(media: YamlSplashMedia) { self.media = media }

    var origin: String { "http://127.0.0.1:\(port)" }

    func start() async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.read(connection, buffer: Data())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    continuation.resume()
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        port = listener.port?.rawValue ?? 0
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let head = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.serve(Self.parse(Data(buffer[..<head.lowerBound])), on: connection)
                return
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.read(connection, buffer: buffer)
        }
    }

    private static func parse(_ head: Data) -> YamlSplashMedia.WireRequest {
        var lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return .init(target: requestLine.count >= 2 ? String(requestLine[1]) : "/", headers: headers)
    }

    private func serve(_ request: YamlSplashMedia.WireRequest, on connection: NWConnection) {
        media.record(wire: request)
        let rule = media.matching(request.target)
        if rule?.refuse == true {
            connection.forceCancel()
            return
        }
        var status = rule?.status ?? 200
        var body: Data
        var contentType = rule?.contentType ?? "application/octet-stream"
        if let text = rule?.body {
            body = Data(text.utf8)
            contentType = rule?.contentType ?? "text/html"
        } else if let bytes = rule?.bytes {
            body = Data(count: bytes)
        } else if let found = standIn(request.target) {
            body = found
        } else {
            status = 404
            body = Data()
        }
        var head = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\n"
        head += "Content-Type: \(contentType)\r\nConnection: close\r\n"
        for (name, value) in rule?.headers ?? [:] { head += "\(name): \(value)\r\n" }
        if rule?.chunked == true {
            head += "Transfer-Encoding: chunked\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            var offset = 0
            let step = 64 * 1024
            while offset < body.count {
                let piece = body[offset..<min(offset + step, body.count)]
                var framed = Data("\(String(piece.count, radix: 16))\r\n".utf8)
                framed.append(piece)
                framed.append(Data("\r\n".utf8))
                connection.send(content: framed, completion: .contentProcessed { _ in })
                offset += step
            }
            connection.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        // A declared length wins over the real body: the header says that many bytes, whatever follows.
        head += "Content-Length: \(rule?.declaredLength ?? body.count)\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// The Test Kit asset a path names, or the strawberry for a missing picture (unless `failMissing`).
    private func standIn(_ target: String) -> Data? {
        guard let workspace = FixtureLoader.workspaceURL() else { return nil }
        let assets = workspace.appendingPathComponent("testkit/mock-server")
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        let relative = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !relative.isEmpty, !relative.contains(".."),
           let data = try? Data(contentsOf: assets.appendingPathComponent(relative))
        {
            return data
        }
        guard !YamlImageStubLoader.failMissing else { return nil }
        return try? Data(contentsOf: assets.appendingPathComponent("assets/strawberry.jpg"))
    }
}

// MARK: - Commands

let yamlSplashMediaHandlers: [String: YamlHandler] = [
    "assertMediaRequests": assertMediaRequests,
    "assertNetworkMediaCache": assertNetworkMediaCache,
]

/// `mockMedia` for a splash test: sets the whole behaviour (the transport, serving any host, the rules).
@MainActor
func configureSplashMedia(_ world: YamlWorld, _ args: [String: Any]) async throws {
    let transport = args["transport"] as? String ?? "fake"
    guard transport == "fake" || transport == "real" else {
        throw YamlTestFailure(
            "mockMedia: unknown transport", expected: "fake or real", actual: transport, line: world.step.line)
    }
    var rules: [YamlSplashMedia.Rule] = []
    for (index, raw) in (args["rules"] as? [Any] ?? []).enumerated() {
        guard let map = raw as? [String: Any], let match = map["match"] as? String, !match.isEmpty else {
            throw YamlTestFailure(
                "mockMedia: rule \(index) needs a match", expected: "{ match: <url substring>, ... }",
                line: world.step.line)
        }
        let known: Set<String> = [
            "match", "status", "bytes", "body", "contentType", "declaredLength", "chunked", "refuse", "hang",
            "delay", "headers",
        ]
        if let unknown = map.keys.first(where: { !known.contains($0) }) {
            throw YamlTestFailure(
                "mockMedia: rule \(index) has an unknown key \"\(unknown)\"", expected: "\(known.sorted())",
                line: world.step.line)
        }
        var rule = YamlSplashMedia.Rule()
        rule.match = match
        rule.status = map["status"] as? Int ?? 200
        rule.bytes = map["bytes"] as? Int
        rule.body = map["body"] as? String
        rule.contentType = map["contentType"] as? String
        rule.declaredLength = map["declaredLength"] as? Int
        rule.chunked = map["chunked"] as? Bool ?? false
        rule.refuse = map["refuse"] as? Bool ?? false
        rule.hang = map["hang"] as? Bool ?? false
        if let delay = map["delay"] { rule.delayMs = splashDurationMs(delay) ?? 0 }
        rule.headers = (map["headers"] as? [String: Any] ?? [:]).mapValues { "\($0)" }
        if (rule.declaredLength != nil || rule.chunked) && transport != "real" {
            throw YamlTestFailure(
                "mockMedia: declaredLength and chunked need transport: real", expected: "transport: real",
                line: world.step.line)
        }
        rules.append(rule)
    }
    try await world.splash.media.configure(
        transport: transport == "real" ? .real : .fake, serveAnyHost: args["serveAnyHost"] as? Bool ?? false,
        rules: rules)
}

/// What the media downloader was asked for since the last launch.
@MainActor private func assertMediaRequests(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "assertMediaRequests")
    guard !args.isEmpty else {
        throw YamlTestFailure(
            "assertMediaRequests: nothing to check", expected: "requests, count, notRequested, noHeaders or headers",
            line: world.step.line)
    }
    let media = world.splash.media
    if args["noHeaders"] != nil || args["headers"] != nil, media.transport != .real {
        throw YamlTestFailure(
            "assertMediaRequests: noHeaders and headers need mockMedia { transport: real }",
            expected: "the real transport (the fake downloader has no headers)", line: world.step.line)
    }
    await world.settle()
    // Downloads run off the main thread: poll until what was asked for holds, or give up.
    let deadline = Date().addingTimeInterval(3)
    var failure = check(media, args)
    while failure != nil, Date() < deadline {
        try? await Task.sleep(nanoseconds: 20_000_000)
        failure = check(media, args)
    }
    if let failure {
        throw YamlTestFailure(
            "media requests: \(failure.what)", expected: failure.expected, actual: failure.actual, line: world.step.line)
    }
}

private func check(_ media: YamlSplashMedia, _ args: [String: Any]) -> (what: String, expected: String, actual: String)? {
    let asked = media.asked
    if let count = args["count"] as? Int, asked.count != count {
        return ("count", "\(count)", "\(asked.count): \(asked)")
    }
    for want in args["requests"] as? [Any] ?? [] where !asked.contains(where: { YamlMatch.matches($0, want) }) {
        return ("requested", "\(want)", "\(asked)")
    }
    for url in args["notRequested"] as? [Any] ?? [] where asked.contains(where: { YamlMatch.matches($0, url) }) {
        return ("not requested", "no request for \(url)", "\(asked)")
    }
    let wire = media.wire
    for name in args["noHeaders"] as? [Any] ?? [] {
        guard let text = (name as? String)?.lowercased() else { continue }
        let prefix = text.hasSuffix("*")
        let stem = prefix ? String(text.dropLast()) : text
        for request in wire {
            if let found = request.headers.keys.first(where: { prefix ? $0.hasPrefix(stem) : $0 == stem }) {
                return ("header \(text) absent", "no request carried \(text)", "\(request.target) carried \(found)")
            }
        }
    }
    if let headers = args["headers"] as? [String: Any] {
        guard let latest = wire.last else { return ("headers", "a request on the wire", "none") }
        for (name, want) in headers {
            let key = name.lowercased()
            if !YamlMatch.matchValueOrEqual(latest.headers[key], want, present: latest.headers[key] != nil) {
                return ("header \(name)", "\(want)", "\(latest.headers[key] ?? "absent")")
            }
        }
    }
    return nil
}

extension YamlMatch {
    /// A written value (a literal or a `$` matcher) against a read one.
    static func matchValueOrEqual(_ got: Any?, _ want: Any?, present: Bool) -> Bool {
        if let matcher = valueMatcher(want) { return matchValue(matcher, got, present: present) }
        return matches(got, want)
    }
}

/// The stack's network media caches hold exactly that many entries: a splash picture or animation read
/// from a local file leaves none. The owned image disk cache and the Lottie HTTP cache folder.
@MainActor private func assertNetworkMediaCache(_ world: YamlWorld, _ args: [String: Any]) async throws {
    try requireSplashTest(world, "assertNetworkMediaCache")
    await world.settle()
    let want = args["entries"] as? Int ?? -1
    let deadline = Date().addingTimeInterval(2)
    var actual = networkMediaCacheEntries()
    while actual != want, Date() < deadline {
        try? await Task.sleep(nanoseconds: 20_000_000)
        actual = networkMediaCacheEntries()
    }
    if actual != want {
        throw YamlTestFailure(
            "network media cache entries", expected: "\(want)", actual: "\(actual): \(networkMediaCacheDescription())",
            line: world.step.line)
    }
}

/// Entries on disk in the SDK's image cache and its Lottie HTTP cache. A `data:` picture in the splash
/// carries its own bytes, so it is not a file of the splash and is not counted, as on Flutter.
@MainActor func networkMediaCacheEntries() -> Int {
    let inline = splashInlinePictures().filter { DigiaImagePipeline.imageCache.diskCache.containsData(forKey: $0) }
    return Int(DigiaImagePipeline.imageCache.diskCache.totalCount()) - inline.count + lottieCacheEntries()
}

/// The `data:` picture URLs in the cached splash configs (the image cache keys them by the URL itself).
@MainActor private func splashInlinePictures() -> Set<String> {
    guard let root = SplashStore.defaultRoot else { return [] }
    let configs = root.appendingPathComponent("configs", isDirectory: true)
    let files = (try? FileManager.default.contentsOfDirectory(at: configs, includingPropertiesForKeys: nil)) ?? []
    var urls = Set<String>()
    for file in files where file.pathExtension == "json" {
        guard let data = try? Data(contentsOf: file), let json = try? JSONSerialization.jsonObject(with: data) else { continue }
        collectInlinePictures(json, into: &urls)
    }
    return urls
}

private func collectInlinePictures(_ node: Any, into urls: inout Set<String>) {
    if let text = node as? String, text.lowercased().hasPrefix("data:") { urls.insert(text) }
    if let dict = node as? [String: Any] { dict.values.forEach { collectInlinePictures($0, into: &urls) } }
    if let array = node as? [Any] { array.forEach { collectInlinePictures($0, into: &urls) } }
}

/// The responses the Lottie download session's URL cache holds (its database rows).
@MainActor private func lottieCacheEntries() -> Int {
    guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return 0 }
    let database = caches.appendingPathComponent("DigiaEngageLottie/Cache.db").path
    guard FileManager.default.fileExists(atPath: database) else { return 0 }
    var handle: OpaquePointer?
    guard sqlite3_open_v2(database, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return 0 }
    defer { sqlite3_close(handle) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM cfurl_cache_response", -1, &statement, nil) == SQLITE_OK
    else { return 0 }
    defer { sqlite3_finalize(statement) }
    return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
}

/// What the caches hold, for a failure message.
@MainActor func networkMediaCacheDescription() -> String {
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    let imageFolder = caches?.appendingPathComponent("com.hackemist.SDImageCache/DigiaEngageImages")
    let images = imageFolder.map { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [] } ?? []
    return "\(images.count) image disk entries \(images.sorted()), \(lottieCacheEntries()) Lottie cache responses"
}
