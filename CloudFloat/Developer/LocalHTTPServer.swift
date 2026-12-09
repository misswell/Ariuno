import Foundation
import Network
import CryptoKit

/// Minimal loopback-only static file server used by the developer test lab and integration
/// tests. It serves only files inside `TestPages` (no directory listing, no path traversal),
/// supports HTTP Range for video seeking, and never binds to a non-loopback interface.
final class LocalHTTPServer {
    struct WebSocketMetrics: Equatable {
        var connections = 0
        var acceptedConnections = 0
        var messagesSent = 0
        var messagesReceived = 0
        var lastMessageAt: Date?
    }

    enum ServerError: LocalizedError {
        case failedToStart(String)
        case testPagesMissing

        var errorDescription: String? {
            switch self {
            case .failedToStart(let message): return "本地测试服务器启动失败：\(message)"
            case .testPagesMissing: return "App Bundle 中缺少 TestPages 资源"
            }
        }
    }

    private(set) var port: UInt16?
    private let rootDirectory: URL
    private let queue = DispatchQueue(label: "com.cloudfloat.local-http", qos: .userInitiated)
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var webSocketSessions: [ObjectIdentifier: LocalWebSocketSession] = [:]
    private let metricsLock = NSLock()
    private var metrics = WebSocketMetrics()
    private var isStopped = true

    init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory.standardizedFileURL
    }

    static func testPagesDirectory(bundle: Bundle = .main) -> URL? {
        if let directory = bundle.url(forResource: "TestPages", withExtension: nil) {
            return directory
        }
        // XcodeGen folder references normally keep the directory, but support a flattened
        // bundle as a fallback for local experiments.
        if bundle.url(forResource: "native-video", withExtension: "html") != nil {
            return bundle.bundleURL
        }
        return nil
    }

    /// Starts a listener bound to 127.0.0.1 on an ephemeral port.
    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: .any
        )

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw ServerError.failedToStart(error.localizedDescription)
        }
        self.listener = listener
        isStopped = false

        return try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeGate()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard gate.tryResume() else { return }
                    guard let port = listener.port?.rawValue, port != 0 else {
                        continuation.resume(
                            throwing: ServerError.failedToStart("未能分配本地端口")
                        )
                        return
                    }
                    self?.port = port
                    continuation.resume(returning: port)
                case .failed(let error):
                    guard gate.tryResume() else { return }
                    continuation.resume(
                        throwing: ServerError.failedToStart(error.localizedDescription)
                    )
                case .cancelled:
                    guard gate.tryResume() else { return }
                    continuation.resume(
                        throwing: ServerError.failedToStart("监听器被取消")
                    )
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: self.queue)
        }
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            for connection in self.connections.values {
                connection.cancel()
            }
            self.connections.removeAll()
            self.webSocketSessions.values.forEach { $0.stop() }
            self.webSocketSessions.removeAll()
        }
    }

    func webSocketMetrics() -> WebSocketMetrics {
        metricsLock.lock()
        defer { metricsLock.unlock() }
        return metrics
    }

    // MARK: - Connection handling

    private func handle(_ connection: NWConnection) {
        connections[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.connections.removeValue(forKey: ObjectIdentifier(connection))
                self?.webSocketSessions.removeValue(forKey: ObjectIdentifier(connection))?.stop()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) {
            [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            if buffer.count > 32_768 {
                self.sendError(status: 431, reason: "Request Header Fields Too Large", on: connection)
                return
            }
            if let terminator = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buffer.subdata(in: 0..<terminator.lowerBound)
                let remaining = buffer.subdata(in: terminator.upperBound..<buffer.endIndex)
                self.respond(to: headerData, remainingData: remaining, on: connection)
                return
            }
            if isComplete || error != nil {
                self.sendError(status: 400, reason: "Bad Request", on: connection)
                return
            }
            self.receiveRequest(on: connection, buffer: buffer)
        }
    }

    private func respond(to headerData: Data, remainingData: Data, on connection: NWConnection) {
        guard let header = String(data: headerData, encoding: .utf8) else {
            sendError(status: 400, reason: "Bad Request", on: connection)
            return
        }
        let lines = header.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendError(status: 400, reason: "Bad Request", on: connection)
            return
        }
        let parts = requestLine.split(separator: " ").map(String.init)
        guard parts.count >= 2 else {
            sendError(status: 400, reason: "Bad Request", on: connection)
            return
        }
        let method = parts[0].uppercased()
        guard method == "GET" || method == "HEAD" else {
            sendError(status: 405, reason: "Method Not Allowed", on: connection)
            return
        }

        var headerMap: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<separator]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            headerMap[key] = value
        }

        var target = parts[1]
        if target.lowercased().hasPrefix("http://") || target.lowercased().hasPrefix("https://") {
            if let url = URL(string: target) {
                target = url.path
            }
        }
        let pathOnly = target.components(separatedBy: "?").first ?? target
        let decoded = pathOnly.removingPercentEncoding ?? pathOnly
        guard decoded.hasPrefix("/") else {
            sendError(status: 400, reason: "Bad Request", on: connection)
            return
        }
        let relative = String(decoded.dropFirst())
        guard !relative.contains(".."), !relative.hasPrefix("."), !relative.contains("\\") else {
            sendError(status: 403, reason: "Forbidden", on: connection)
            return
        }

        if headerMap["upgrade"]?.lowercased() == "websocket",
           headerMap["connection"]?.lowercased().contains("upgrade") == true,
           decoded == "/runtime" {
            guard headerMap["sec-websocket-version"] == "13" else {
                sendWebSocketVersionRequired(on: connection)
                return
            }
            upgradeToWebSocket(
                key: headerMap["sec-websocket-key"],
                remainingData: remainingData,
                on: connection
            )
            return
        }

        let filename = relative.isEmpty ? "index.html" : relative
        let fileURL = rootDirectory.appendingPathComponent(filename).standardizedFileURL
        let rootPath = rootDirectory.path.hasSuffix("/") ? rootDirectory.path : rootDirectory.path + "/"
        guard fileURL.path.hasPrefix(rootPath) else {
            sendError(status: 403, reason: "Forbidden", on: connection)
            return
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            sendError(status: 404, reason: "Not Found", on: connection)
            return
        }

        var headers: [String: String] = [
            "Content-Type": Self.mimeType(forExtension: fileURL.pathExtension),
            "Cache-Control": "no-store",
            "Access-Control-Allow-Origin": "*",
            "Accept-Ranges": "bytes",
            "Connection": "close"
        ]

        if let rangeHeader = headerMap["range"],
           let range = Self.parseRange(rangeHeader, totalLength: data.count) {
            let chunk = data.subdata(in: range)
            headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(data.count)"
            send(
                status: 206,
                reason: "Partial Content",
                headers: headers,
                body: method == "HEAD" ? Data() : chunk,
                contentLength: chunk.count,
                on: connection
            )
        } else {
            send(
                status: 200,
                reason: "OK",
                headers: headers,
                body: method == "HEAD" ? Data() : data,
                contentLength: data.count,
                on: connection
            )
        }
    }

    private func upgradeToWebSocket(
        key: String?,
        remainingData: Data,
        on connection: NWConnection
    ) {
        guard let key, !key.isEmpty else {
            sendError(status: 400, reason: "Missing WebSocket Key", on: connection)
            return
        }
        let digest = Insecure.SHA1.hash(
            data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        )
        let accept = Data(digest).base64EncodedString()
        let response = """
        HTTP/1.1 101 Switching Protocols\r
        Upgrade: websocket\r
        Connection: Upgrade\r
        Sec-WebSocket-Accept: \(accept)\r
        \r

        """
        connection.send(content: Data(response.utf8), completion: .contentProcessed { error in
            guard error == nil else {
                connection.cancel()
                return
            }
        })

        let session = LocalWebSocketSession(
            connection: connection,
            queue: queue,
            onMetrics: { [weak self] event in
                self?.recordWebSocket(event)
            }
        )
        webSocketSessions[ObjectIdentifier(connection)] = session
        metricsLock.lock()
        metrics.connections += 1
        metrics.acceptedConnections += 1
        metricsLock.unlock()
        session.start(initialData: remainingData)
    }

    private func recordWebSocket(_ event: LocalWebSocketEvent) {
        metricsLock.lock()
        switch event {
        case .sent:
            metrics.messagesSent += 1
        case .received:
            metrics.messagesReceived += 1
        }
        metrics.lastMessageAt = Date()
        metricsLock.unlock()
    }

    private func sendError(status: Int, reason: String, on connection: NWConnection) {
        let body = Data("\(status) \(reason)".utf8)
        let headers = [
            "Content-Type": "text/plain; charset=utf-8",
            "Cache-Control": "no-store",
            "Connection": "close"
        ]
        send(
            status: status,
            reason: reason,
            headers: headers,
            body: body,
            contentLength: body.count,
            on: connection
        )
    }

    private func sendWebSocketVersionRequired(on connection: NWConnection) {
        let body = Data("426 Upgrade Required".utf8)
        send(
            status: 426,
            reason: "Upgrade Required",
            headers: [
                "Content-Type": "text/plain; charset=utf-8",
                "Cache-Control": "no-store",
                "Connection": "close",
                "Sec-WebSocket-Version": "13"
            ],
            body: body,
            contentLength: body.count,
            on: connection
        )
    }

    private func send(
        status: Int,
        reason: String,
        headers: [String: String],
        body: Data,
        contentLength: Int,
        on connection: NWConnection
    ) {
        var response = "HTTP/1.1 \(status) \(reason)\r\n"
        var allHeaders = headers
        allHeaders["Content-Length"] = String(contentLength)
        allHeaders["Date"] = Self.httpDate()
        for (key, value) in allHeaders.sorted(by: { $0.key < $1.key }) {
            response += "\(key): \(value)\r\n"
        }
        response += "\r\n"
        var payload = Data(response.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    static func parseRange(_ header: String, totalLength: Int) -> Range<Int>? {
        let lowered = header.lowercased()
        guard lowered.hasPrefix("bytes="), totalLength >= 0 else { return nil }
        let spec = String(header.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let pieces = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard pieces.count == 2 else { return nil }

        if pieces[0].isEmpty {
            guard let suffixLength = Int(pieces[1]), suffixLength > 0 else { return nil }
            let start = max(totalLength - suffixLength, 0)
            return start..<totalLength
        }
        guard let start = Int(pieces[0]), start >= 0, start < totalLength else { return nil }
        let requestedEnd = pieces[1].isEmpty ? totalLength - 1 : (Int(pieces[1]) ?? totalLength - 1)
        let end = min(max(requestedEnd, start), totalLength - 1)
        return start..<(end + 1)
    }

    static func mimeType(forExtension pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "svg": return "image/svg+xml"
        case "webm": return "video/webm"
        default: return "application/octet-stream"
        }
    }

    private static func httpDate() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: Date())
    }
}

private final class ResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func tryResume() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return false }
        resumed = true
        return true
    }
}

private enum LocalWebSocketEvent {
    case sent
    case received
}

/// Minimal RFC 6455 server endpoint for the loopback test lab. It is intentionally scoped to
/// text ping/ack traffic and is never exposed outside 127.0.0.1. Client frames must be
/// masked; text fragmentation, ping/pong and the close handshake are handled so a real
/// browser WebSocket survives long enough to prove background message flow.
private final class LocalWebSocketSession: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let onMetrics: (LocalWebSocketEvent) -> Void
    private var timer: DispatchSourceTimer?
    private var buffer = Data()
    private var sequence = 0
    private var stopped = false
    private var fragmentedOpcode: UInt8?
    private var fragmentedPayload = Data()
    private static let maximumMessageBytes = 65_536

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        onMetrics: @escaping (LocalWebSocketEvent) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.onMetrics = onMetrics
    }

    func start(initialData: Data) {
        if !initialData.isEmpty {
            consume(initialData)
        }
        receive()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            self.sequence += 1
            let payload = #"{"type":"tick","sequence":\#(self.sequence)}"#
            self.sendText(payload)
        }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        timer?.cancel()
        timer = nil
        connection.cancel()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.stopped else { return }
            if let data, !data.isEmpty {
                self.consume(data)
            }
            if isComplete || error != nil {
                self.stop()
            } else {
                self.receive()
            }
        }
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while true {
            guard let frame = Self.extractFrame(from: &buffer) else { return }
            if !frame.isMasked {
                sendClose(code: 1002)
                return
            }
            switch frame.opcode {
            case 0x0:
                guard let opcode = fragmentedOpcode else {
                    sendClose(code: 1002)
                    return
                }
                guard fragmentedPayload.count + frame.payload.count
                        <= Self.maximumMessageBytes else {
                    sendClose(code: 1009)
                    return
                }
                fragmentedPayload.append(frame.payload)
                if frame.isFinal {
                    fragmentedOpcode = nil
                    if opcode == 0x1 {
                        onMetrics(.received)
                    }
                    fragmentedPayload.removeAll(keepingCapacity: true)
                }
            case 0x1, 0x2:
                guard fragmentedOpcode == nil else {
                    sendClose(code: 1002)
                    return
                }
                if frame.isFinal {
                    if frame.opcode == 0x1 { onMetrics(.received) }
                } else {
                    fragmentedOpcode = frame.opcode
                    fragmentedPayload = frame.payload
                }
            case 0x8:
                sendClose(code: Self.closeCode(from: frame.payload) ?? 1000)
                return
            case 0x9:
                sendFrame(opcode: 0xA, payload: frame.payload)
            case 0xA:
                break
            default:
                sendClose(code: 1003)
                return
            }
        }
    }

    private func sendText(_ text: String) {
        let payload = Data(text.utf8)
        guard payload.count <= 65_535 else { return }
        sendFrame(opcode: 0x1, payload: payload, reportsMetric: true)
    }

    private func sendFrame(
        opcode: UInt8,
        payload: Data,
        reportsMetric: Bool = false
    ) {
        guard !stopped else { return }
        var frame = Data([0x80 | opcode])
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else {
            frame.append(126)
            frame.append(UInt8((payload.count >> 8) & 0xFF))
            frame.append(UInt8(payload.count & 0xFF))
        }
        frame.append(payload)
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.stop()
            } else if reportsMetric {
                self.onMetrics(.sent)
            }
        })
    }

    private func sendClose(code: UInt16) {
        var payload = Data([UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)])
        if code != 1000 {
            payload.append(Data("protocol error".utf8))
        }
        var frame = Data([0x88])
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else {
            frame.append(126)
            frame.append(UInt8((payload.count >> 8) & 0xFF))
            frame.append(UInt8(payload.count & 0xFF))
        }
        frame.append(payload)
        stopped = true
        timer?.cancel()
        timer = nil
        connection.send(content: frame, completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
        })
    }

    private static func closeCode(from payload: Data) -> UInt16? {
        guard payload.count >= 2 else { return nil }
        return UInt16(payload[payload.startIndex]) << 8
            | UInt16(payload[payload.index(after: payload.startIndex)])
    }

    private struct Frame {
        let isFinal: Bool
        let opcode: UInt8
        let isMasked: Bool
        let payload: Data
    }

    private static func extractFrame(from buffer: inout Data) -> Frame? {
        guard buffer.count >= 2 else { return nil }
        let first = buffer[buffer.startIndex]
        let second = buffer[buffer.index(after: buffer.startIndex)]
        let isFinal = first & 0x80 != 0
        let opcode = first & 0x0F
        let masked = second & 0x80 != 0
        var length = Int(second & 0x7F)
        var headerLength = 2
        if length == 126 {
            guard buffer.count >= 4 else { return nil }
            length = Int(buffer[buffer.startIndex + 2]) << 8
                | Int(buffer[buffer.startIndex + 3])
            headerLength = 4
        } else if length == 127 {
            return nil
        }
        let maskLength = masked ? 4 : 0
        let total = headerLength + maskLength + length
        guard buffer.count >= total else { return nil }
        var payloadStart = buffer.startIndex + headerLength
        let mask: [UInt8]? = masked
            ? (0..<4).map { buffer[buffer.startIndex + headerLength + $0] }
            : nil
        payloadStart += maskLength
        var payload = buffer.subdata(in: payloadStart..<(payloadStart + length))
        if let mask {
            for index in payload.indices {
                payload[index] ^= mask[(index - payload.startIndex) % 4]
            }
        }
        buffer.removeFirst(total)
        return Frame(
            isFinal: isFinal,
            opcode: opcode,
            isMasked: masked,
            payload: payload
        )
    }
}
