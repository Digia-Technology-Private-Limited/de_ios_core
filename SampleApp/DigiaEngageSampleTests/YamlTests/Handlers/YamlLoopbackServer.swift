import Foundation
import Network
@testable import DigiaEngage

/// The mock API over a real loopback socket (`launchApp: { network: real }`),
/// like the Flutter driver's `_RealLoopbackServer`. The SDK's own
/// `URLSessionNetworkClient` talks HTTP/1.1 to 127.0.0.1, so its transport,
/// status handling and SSE framing run for real. Answers come from the same
/// `YamlNetworkFake` rules and request log as the in-process fake, so
/// `mockApi` / `assertApi` mean the same thing; only what crossed the socket
/// is logged.
///
/// - `fail: network` resets the connection after the request arrives.
/// - `liveTestConnect` without a failing rule opens a chunked
///   `text/event-stream`; `emitSse` writes events down it split mid-CRLF.
final class YamlLoopbackServer: @unchecked Sendable {
    private let network: YamlNetworkFake
    private let queue = DispatchQueue(label: "yaml.loopback")
    private var listener: NWListener?
    private let lock = NSLock()
    private var streams: [ObjectIdentifier: NWConnection] = [:]
    private var sseSeq = 0

    private(set) var port: UInt16 = 0

    init(network: YamlNetworkFake) {
        self.network = network
    }

    var root: String { "http://127.0.0.1:\(port)" }

    /// Binds 127.0.0.1 on a free port and waits until it listens.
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
        let open = lock.withLock { () -> [NWConnection] in
            let all = Array(streams.values)
            streams.removeAll()
            return all
        }
        open.forEach { $0.cancel() }
    }

    var openStreamCount: Int { lock.withLock { streams.count } }

    // MARK: - Requests

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                Task { await self.serve(request, on: connection) }
                return
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.read(connection, buffer: buffer)
        }
    }

    private struct Request {
        let path: String
        let headers: [String: String]
        let body: Data?
    }

    /// A complete request (head plus `Content-Length` body), or nil while more is due.
    private static func parse(_ buffer: Data) -> Request? {
        guard let headEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<headEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "") ?? 0
        let bodyStart = headEnd.upperBound
        guard buffer.count - bodyStart >= length else { return nil }
        let body = length > 0 ? Data(buffer[bodyStart..<(bodyStart + length)]) : nil
        return Request(path: String(requestLine[1]), headers: headers, body: body)
    }

    private func serve(_ request: Request, on connection: NWConnection) async {
        guard let url = URL(string: root + request.path) else { connection.cancel(); return }
        // A multipart upload is logged as its decoded `capture` field, as the
        // in-process fake logs it (the file part is wire detail).
        let body = Self.captureField(request) ?? request.body
        switch await network.answerOverWire(url: url, body: body, headers: request.headers) {
        case .drop:
            // A reset mid-request: the client sees the connection lost.
            connection.forceCancel()
        case .reply(let response):
            var head = "HTTP/1.1 \(response.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: response.statusCode))\r\n"
            let body = response.body ?? Data()
            var headers = response.headers
            headers["Content-Type"] = headers["Content-Type"] ?? "application/json"
            headers["Content-Length"] = "\(body.count)"
            headers["Connection"] = "close"
            for (name, value) in headers { head += "\(name): \(value)\r\n" }
            head += "\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
                connection.cancel()
            })
        case .stream:
            openStream(on: connection)
        }
    }

    /// The `capture` form field of a multipart body, or nil when not multipart.
    private static func captureField(_ request: Request) -> Data? {
        guard let type = request.headers["content-type"], type.hasPrefix("multipart/form-data"),
              let boundary = type.components(separatedBy: "boundary=").last, let body = request.body
        else { return nil }
        let text = String(decoding: body, as: UTF8.self)
        for part in text.components(separatedBy: "--" + boundary) where part.contains("name=\"capture\"") {
            guard let sep = part.range(of: "\r\n\r\n") else { continue }
            var value = String(part[sep.upperBound...])
            // "\r\n" is one Character in Swift.
            if value.hasSuffix("\r\n") { value.removeLast() }
            return Data(value.utf8)
        }
        return nil
    }

    // MARK: - Live-test SSE

    private func openStream(on connection: NWConnection) {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n"
            + "Cache-Control: no-cache\r\nTransfer-Encoding: chunked\r\n\r\n"
        connection.send(content: Data(head.utf8) + Self.chunk(": ping\r\n\r\n"), completion: .contentProcessed { _ in })
        let id = ObjectIdentifier(connection)
        lock.withLock { streams[id] = connection }
        // The client closing the stream (cancel) ends it here.
        func watch() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
                if isComplete || error != nil {
                    _ = self?.lock.withLock { self?.streams.removeValue(forKey: id) }
                    connection.cancel()
                    return
                }
                watch()
            }
        }
        watch()
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                _ = self?.lock.withLock { self?.streams.removeValue(forKey: id) }
            default: break
            }
        }
    }

    private static func chunk(_ text: String) -> Data {
        let bytes = Data(text.utf8)
        return Data("\(String(bytes.count, radix: 16))\r\n".utf8) + bytes + Data("\r\n".utf8)
    }

    /// Writes one event down every open stream as two sends: a comment, an
    /// `id`, and the `event` line cut between its CR and LF, then the LF and a
    /// JSON `data` spread over two lines. Mirrors Flutter's `emitRealSse`.
    /// Returns how many streams it was written to.
    @discardableResult
    func emit(event: String, data: String) async -> Int {
        let (open, id) = lock.withLock { () -> ([NWConnection], Int) in
            sseSeq += 1
            return (Array(streams.values), sseSeq)
        }
        let dataLines = data.hasPrefix("{") && data.count > 2
            ? "data: {\r\ndata: \(data.dropFirst())\n"
            : "data: \(data)\n"
        let first = ": heartbeat\nid: \(id)\r\nevent: \(event)\r"
        let second = "\n\(dataLines)\n"
        for connection in open {
            await send(Self.chunk(first), on: connection)
            await send(Self.chunk(second), on: connection)
        }
        return open.count
    }

    private func send(_ data: Data, on connection: NWConnection) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: data, completion: .contentProcessed { _ in continuation.resume() })
        }
    }
}
