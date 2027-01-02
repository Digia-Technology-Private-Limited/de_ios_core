import Foundation

final class URLSessionNetworkClient: NetworkClient, @unchecked Sendable {
    private let session: URLSession
    private let uploadSession: URLSession
    private let sseSession: URLSession
    private let sessionIdProvider: @Sendable () -> String?
    private let headerProvider: @Sendable () -> [String: String]

    /// Test seam: while set, every request goes to this client instead of the network.
    /// `SDKInstance.shared` builds its client before a hosted test can run, so this is the
    /// one place such a test can serve the real `initialize` fetch. The SDK never sets it;
    /// `SDKInstance.resetForTesting` clears it.
    var overrideForTesting: (any NetworkClient)? {
        get { overrideLock.lock(); defer { overrideLock.unlock() }; return _overrideForTesting }
        set { overrideLock.lock(); defer { overrideLock.unlock() }; _overrideForTesting = newValue }
    }
    private var _overrideForTesting: (any NetworkClient)?
    private let overrideLock = NSLock()

    init(
        session: URLSession? = nil,
        sessionIdProvider: @escaping @Sendable () -> String?,
        headerProvider: @escaping @Sendable () -> [String: String]
    ) {
        self.sessionIdProvider = sessionIdProvider
        self.headerProvider = headerProvider
        if let session {
            self.session = session
            self.uploadSession = session
            self.sseSession = session
        } else {
            let config = URLSessionConfiguration.default
            config.httpCookieStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForRequest = 10
            config.timeoutIntervalForResource = 30
            self.session = URLSession(configuration: config)

            // Multipart: 30 s without progress in any phase (connect, write,
            // read), but no 30 s cap on the whole upload — a multi-MB capture
            // over cellular legitimately takes longer than that.
            let uploadConfig = URLSessionConfiguration.default
            uploadConfig.httpCookieStorage = nil
            uploadConfig.urlCache = nil
            uploadConfig.timeoutIntervalForRequest = 30
            self.uploadSession = URLSession(configuration: uploadConfig)

            let sseConfig = URLSessionConfiguration.default
            sseConfig.httpCookieStorage = nil
            sseConfig.urlCache = nil
            // 45s gap timer: matches the backend's presence-lease TTL, well past its 15s heartbeat
            sseConfig.timeoutIntervalForRequest = 45
            // No total-duration cap: a stream with regular heartbeats stays
            // open. `timeoutIntervalForResource` keeps its default (7 days),
            // effectively unbounded for a live-test session.
            self.sseSession = URLSession(configuration: sseConfig)
        }
    }

    // MARK: - NetworkClient

    func execute(request: NetworkRequest) async throws -> NetworkResponse {
        if let override = overrideForTesting { return try await override.execute(request: request) }
        let urlRequest = makeURLRequest(request)

        let (data, response) = request.followRedirects
            ? try await session.data(for: urlRequest)
            : try await session.data(for: urlRequest, delegate: RefuseRedirectDelegate.shared)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        var responseHeaders: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                responseHeaders[k] = v
            }
        }

        return NetworkResponse(
            statusCode: httpResponse.statusCode,
            headers: responseHeaders,
            body: data,
            isSuccessful: (200...299).contains(httpResponse.statusCode)
        )
    }

    /// Streams the body and stops the moment `maxBytes + 1` bytes arrive, so
    /// an oversized skin bundle is rejected without ever holding it — like
    /// Android aborting mid-stream. The caller enforces the cap (a body of
    /// `maxBytes + 1` means over); transport errors propagate unchanged.
    func executeCapped(request: NetworkRequest, maxBytes: Int) async throws -> NetworkResponse {
        if let override = overrideForTesting { return try await override.executeCapped(request: request, maxBytes: maxBytes) }
        let urlRequest = makeURLRequest(request)

        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        if request.followRedirects {
            (bytes, response) = try await session.bytes(for: urlRequest)
        } else {
            (bytes, response) = try await session.bytes(for: urlRequest, delegate: RefuseRedirectDelegate.shared)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }

        var responseHeaders: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                responseHeaders[k] = v
            }
        }

        // Bounded accumulation: aborts the read the moment cap + 1 bytes
        // arrive, so the buffer never grows past the cap.
        var data = Data()
        data.reserveCapacity(min(maxBytes + 1, 64 * 1024))
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxBytes {
                bytes.task.cancel()
                break
            }
        }

        return NetworkResponse(
            statusCode: httpResponse.statusCode,
            headers: responseHeaders,
            body: data,
            isSuccessful: (200...299).contains(httpResponse.statusCode)
        )
    }

    func executeMultipart(request: MultipartUploadRequest) async throws -> NetworkResponse {
        if let override = overrideForTesting { return try await override.executeMultipart(request: request) }
        let boundary = "DigiaMultipart-\(UUID().uuidString)"
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = request.timeout

        var requestHeaders = request.headers
        requestHeaders["Content-Type"] = "multipart/form-data; boundary=\(boundary)"
        let assembledHeaders = assembleHeaders(for: requestHeaders)
        for (key, value) in assembledHeaders {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        var body = Data()
        // Append form fields
        for (name, value) in request.formFields {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        // Append files
        for file in request.files {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(file.fieldName)\"; filename=\"\(file.fileName)\"\r\n".utf8))
            body.append(Data("Content-Type: \(file.mimeType)\r\n\r\n".utf8))
            body.append(file.data)
            body.append(Data("\r\n".utf8))
        }

        body.append(Data("--\(boundary)--\r\n".utf8))

        let (data, response) = try await uploadSession.upload(for: urlRequest, from: body)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        var responseHeaders: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                responseHeaders[k] = v
            }
        }

        return NetworkResponse(
            statusCode: httpResponse.statusCode,
            headers: responseHeaders,
            body: data,
            isSuccessful: (200...299).contains(httpResponse.statusCode)
        )
    }

    func openSseStream(request: NetworkRequest, handler: any SseStreamHandler) -> any CancellableSubscription {
        if let override = overrideForTesting { return override.openSseStream(request: request, handler: handler) }
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.timeoutInterval = 45

        var requestHeaders = request.headers
        if requestHeaders["Accept"] == nil {
            requestHeaders["Accept"] = "text/event-stream"
        }
        if requestHeaders["Cache-Control"] == nil {
            requestHeaders["Cache-Control"] = "no-cache"
        }

        let assembledHeaders = assembleHeaders(for: requestHeaders)
        for (key, value) in assembledHeaders {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        if let body = request.body {
            urlRequest.httpBody = body
            if urlRequest.value(forHTTPHeaderField: "Content-Type") == nil {
                urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }

        let subscription = URLSessionSseSubscription()
        let sseSession = self.sseSession

        // The task holds the handler strongly: callers keep only the
        // subscription, so the stream owns its handler until it ends or is
        // cancelled. The task's closure (and the handler) is released then.
        //
        // Every exit calls at most one terminal callback (`onError` or
        // `onClosed`), and none after a caller's `cancel()`.
        let task = Task {
            // URLSession has no connect timeout separate from the 45 s gap, so
            // the response headers get their own 10 s deadline.
            let connectDeadline = Task {
                try await Task.sleep(nanoseconds: Self.sseConnectTimeoutNs)
                subscription.connectTimedOut()
            }
            do {
                let (bytes, response) = try await sseSession.bytes(for: urlRequest)
                connectDeadline.cancel()
                // Decided under the subscription's lock, so a deadline firing
                // right as the headers arrive can't leave the stream silent.
                switch subscription.markConnected() {
                case .cancelled:
                    bytes.task.cancel()
                    return
                case .timedOut:
                    bytes.task.cancel()
                    handler.onError(URLError(.timedOut))
                    return
                case .connected:
                    break
                }

                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    // A rejected stream never opened: an error carrying the
                    // status, not an open followed by a close. Its connection
                    // is closed rather than left to drain.
                    bytes.task.cancel()
                    let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                    handler.onError(SseHTTPStatusError(statusCode: status))
                    return
                }

                handler.onOpen()

                var parser = SSEFrameParser()
                for try await byte in bytes {
                    if Task.isCancelled || subscription.isCancelled {
                        bytes.task.cancel()
                        return
                    }
                    if let frame = parser.feed(byte) {
                        handler.onEvent(SseEvent(id: frame.id, event: frame.event, data: frame.data))
                    }
                }

                if !subscription.isCancelled {
                    handler.onClosed()
                }
            } catch {
                connectDeadline.cancel()
                if subscription.isCancelled { return }
                if subscription.didTimeOutConnecting {
                    handler.onError(URLError(.timedOut))
                } else {
                    handler.onError(error)
                }
            }
        }
        subscription.setTask(task)

        return subscription
    }

    private static let sseConnectTimeoutNs: UInt64 = 10_000_000_000

    /// Builds the `URLRequest` `execute` and `executeCapped` share: method,
    /// timeout, assembled headers, and the JSON body with its default
    /// `Content-Type`.
    private func makeURLRequest(_ request: NetworkRequest) -> URLRequest {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method.rawValue
        if let timeout = request.timeoutInterval {
            urlRequest.timeoutInterval = timeout
        }

        let assembledHeaders = assembleHeaders(for: request.headers)
        for (key, value) in assembledHeaders {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        if let body = request.body {
            urlRequest.httpBody = body
            if urlRequest.value(forHTTPHeaderField: "Content-Type") == nil {
                urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        return urlRequest
    }

    // MARK: - Header Assembler
    /// One entry per header name, compared case-insensitively (HTTP names are).
    /// Later layers win: defaults, then `headerProvider`, the
    /// request's own headers, and last the per-request session ID (D8). The
    /// distinct legacy names `X-Digia-Environment` / `X-Digia-Sdk-Environment`
    /// are both sent; a missing one is filled from its partner, a present one
    /// is never overwritten (D7).
    func assembleHeaders(for requestHeaders: [String: String]) -> [String: String] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var headers = CaseInsensitiveHeaders()
        headers.merge([
            "X-Digia-Platform": "ios",
            "X-Digia-Device-Make": "Apple",
            "X-Digia-Os-Version": "iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "X-Digia-Device-Model": Self.deviceModel(),
        ])

        if let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty {
            headers["x-app-package-name"] = bundleId
        }
        if let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !appVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            headers["x-app-version"] = appVersion
        }
        if let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           !buildNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            headers["x-app-build-number"] = buildNumber
        }

        headers.merge(headerProvider())
        headers.merge(requestHeaders)

        headers.fillIfMissing("X-Digia-Sdk-Environment", from: "X-Digia-Environment")
        headers.fillIfMissing("X-Digia-Environment", from: "X-Digia-Sdk-Environment")

        if let sid = sessionIdProvider() {
            headers["X-Digia-Session-Id"] = sid
        }
        headers["X-Digia-Platform"] = "ios"

        return headers.dictionary
    }

    private static func deviceModel() -> String {
        var sysInfo = utsname()
        uname(&sysInfo)
        return withUnsafePointer(to: &sysInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }
}

/// Header storage keyed by lower-cased name, keeping the casing last written.
private struct CaseInsensitiveHeaders {
    private var entries: [String: (name: String, value: String)] = [:]

    subscript(name: String) -> String? {
        get { entries[name.lowercased()]?.value }
        set {
            if let newValue {
                entries[name.lowercased()] = (name, newValue)
            } else {
                entries[name.lowercased()] = nil
            }
        }
    }

    mutating func merge(_ headers: [String: String]) {
        for (name, value) in headers { self[name] = value }
    }

    mutating func fillIfMissing(_ name: String, from partner: String) {
        if self[name] == nil, let value = self[partner] { self[name] = value }
    }

    var dictionary: [String: String] {
        // trap-safe: `entries` is keyed by lowercased name upstream, so the
        // mapped pairs are unique by construction.
        Dictionary(uniqueKeysWithValues: entries.values.map { ($0.name, $0.value) })
    }
}

/// An SSE connect answered with a non-2xx status.
struct SseHTTPStatusError: Error, CustomStringConvertible {
    let statusCode: Int

    var description: String { "HTTP \(statusCode)" }
}

private final class URLSessionSseSubscription: CancellableSubscription, @unchecked Sendable {
    enum ConnectOutcome { case connected, timedOut, cancelled }

    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false
    private var timedOut = false
    private var connected = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    var didTimeOutConnecting: Bool { lock.withLock { timedOut } }

    /// Stores the stream's task. A cancel or timeout that raced ahead of it is
    /// applied now.
    func setTask(_ task: Task<Void, Never>) {
        lock.lock()
        if cancelled || timedOut {
            lock.unlock()
            task.cancel()
            return
        }
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }

    /// Abandons a connection whose response headers missed the deadline. Not
    /// a caller cancel: the handler still hears about it, as a timeout. A
    /// no-op once the headers have arrived.
    func connectTimedOut() {
        lock.lock()
        guard !connected, !cancelled else {
            lock.unlock()
            return
        }
        timedOut = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    /// Called once the response headers arrive; says which of the racing
    /// outcomes won.
    func markConnected() -> ConnectOutcome {
        lock.withLock {
            if cancelled { return .cancelled }
            if timedOut { return .timedOut }
            connected = true
            return .connected
        }
    }
}

/// Buffers raw SSE bytes into `(id, event, data)` frames on each blank-line boundary.
/// Not built on `bytes.lines` (`AsyncLineSequence`) — it silently drops blank
/// lines (`"a\n\nb"` yields `["a", "b"]`), so a parser waiting on `line.isEmpty` never fires.
///
/// Lines end at LF, CRLF or a bare CR. A line is decoded only once complete,
/// so a multi-byte character split across chunks is never broken. A field's
/// value loses exactly one leading space, as the SSE spec says.
struct SSEFrameParser {
    private var buffer = Data()
    private var lastWasCR = false
    private var eventName: String?
    private var eventId: String?
    private var dataLines: [String] = []

    /// Returns a completed frame once a blank-line boundary closes one, else `nil`.
    mutating func feed(_ byte: UInt8) -> (id: String?, event: String?, data: String)? {
        let cr = UInt8(ascii: "\r")
        let lf = UInt8(ascii: "\n")
        if byte == lf, lastWasCR {
            // The LF of a CRLF: the CR already ended the line.
            lastWasCR = false
            return nil
        }
        lastWasCR = byte == cr
        guard byte == lf || byte == cr else {
            buffer.append(byte)
            return nil
        }
        let line = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll(keepingCapacity: true)
        return process(line)
    }

    private mutating func process(_ line: String) -> (id: String?, event: String?, data: String)? {
        if line.isEmpty {
            defer {
                eventName = nil
                eventId = nil
                dataLines = []
            }
            guard eventName != nil || eventId != nil || !dataLines.isEmpty else { return nil }
            return (eventId, eventName, dataLines.joined(separator: "\n"))
        }
        if line.hasPrefix(":") { return nil } // heartbeat comment
        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = Substring(line)
            value = ""
        }
        switch field {
        case "event": eventName = String(value)
        case "data": dataLines.append(String(value))
        case "id": eventId = String(value)
        default: break
        }
        return nil
    }

    /// Convenience feed method for a slice or chunk of `Data`.
    mutating func feed(_ data: Data) -> [SseEvent] {
        var events: [SseEvent] = []
        for byte in data {
            if let frame = feed(byte) {
                events.append(SseEvent(id: frame.id, event: frame.event, data: frame.data))
            }
        }
        return events
    }
}

/// Answers a redirect with the 3xx itself, so a captive portal's login page is
/// never mistaken for the API's answer.
private final class RefuseRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = RefuseRedirectDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
