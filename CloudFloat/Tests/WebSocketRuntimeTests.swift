import CryptoKit
import Network
import XCTest
@testable import Ariuno

@MainActor
final class WebSocketRuntimeTests: XCTestCase {
    /// Public example key from RFC 6455 section 1.3 (not a secret).
    private static let rfcKey = "dGhlIHNhbXBsZSBub25jZQ=="
    private static let expectedRFCAccept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
    private static let rfcAccept: String = {
        let digest = Insecure.SHA1.hash(
            data: Data((rfcKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        )
        return Data(digest).base64EncodedString()
    }()

    func testRFC6455AcceptComputationMatchesPublishedExample() {
        XCTAssertEqual(Self.rfcAccept, Self.expectedRFCAccept)
    }

    func testHandshakeRequiresVersion13() async throws {
        let (server, port) = try await startServer()
        defer { server.stop() }
        let response = try await rawRequest(
            port: port,
            lines: [
                "GET /runtime HTTP/1.1",
                "Host: 127.0.0.1:\(port)",
                "Upgrade: websocket",
                "Connection: Upgrade",
                "Sec-WebSocket-Key: \(Self.rfcKey)",
                "Sec-WebSocket-Version: 12"
            ]
        )
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 426"), response)
        XCTAssertTrue(response.lowercased().contains("sec-websocket-version: 13"))
        XCTAssertEqual(server.webSocketMetrics().acceptedConnections, 0)
    }

    func testHandshakeAcceptsVersion13AndSendsTick() async throws {
        let (server, port) = try await startServer()
        defer { server.stop() }
        let connection = try await openSocket(port: port)
        defer { connection.close() }

        let handshake = try await connection.readUntil(Data("\r\n\r\n".utf8), timeout: 3)
        let text = String(decoding: handshake, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 101"), text)
        XCTAssertTrue(text.contains("Sec-WebSocket-Accept: \(Self.rfcAccept)"), text)
        XCTAssertEqual(server.webSocketMetrics().acceptedConnections, 1)

        let tick = try await connection.readFrame(timeout: 3)
        XCTAssertEqual(tick.opcode, 0x1)
        XCTAssertTrue(String(decoding: tick.payload, as: UTF8.self).contains("\"type\":\"tick\""))
        XCTAssertEqual(server.webSocketMetrics().messagesSent, 1)
    }

    func testMaskedClientFrameIsAcceptedAndCounted() async throws {
        let (server, port) = try await startServer()
        defer { server.stop() }
        let connection = try await openSocket(port: port)
        defer { connection.close() }
        _ = try await connection.readUntil(Data("\r\n\r\n".utf8), timeout: 3)

        try await connection.sendMasked(opcode: 0x1, payload: Data(#"{"type":"ack"}"#.utf8))
        try await waitFor { server.webSocketMetrics().messagesReceived == 1 }
        XCTAssertEqual(server.webSocketMetrics().messagesReceived, 1)
    }

    func testPingGetsPongAndCloseGetsClose() async throws {
        let (server, port) = try await startServer()
        defer { server.stop() }
        let connection = try await openSocket(port: port)
        defer { connection.close() }
        _ = try await connection.readUntil(Data("\r\n\r\n".utf8), timeout: 3)

        try await connection.sendMasked(opcode: 0x9, payload: Data("ping".utf8))
        let pong = try await connection.readFrame(timeout: 3)
        XCTAssertEqual(pong.opcode, 0xA)
        XCTAssertEqual(pong.payload, Data("ping".utf8))

        try await connection.sendMasked(opcode: 0x8, payload: Data([0x03, 0xE8]))
        let close = try await connection.readFrame(timeout: 3)
        XCTAssertEqual(close.opcode, 0x8)
        XCTAssertEqual(Array(close.payload.prefix(2)), [0x03, 0xE8])
    }

    func testUnmaskedClientFrameIsRejectedWithProtocolError() async throws {
        let (server, port) = try await startServer()
        defer { server.stop() }
        let connection = try await openSocket(port: port)
        defer { connection.close() }
        _ = try await connection.readUntil(Data("\r\n\r\n".utf8), timeout: 3)

        try await connection.sendRaw(Data([0x81, 0x05]) + Data("hello".utf8))
        let close = try await connection.readFrame(timeout: 3)
        XCTAssertEqual(close.opcode, 0x8)
        XCTAssertEqual(Array(close.payload.prefix(2)), [0x03, 0xEA])
        XCTAssertEqual(server.webSocketMetrics().messagesReceived, 0)
    }

    // MARK: - Helpers

    private func startServer() async throws -> (LocalHTTPServer, UInt16) {
        guard let directory = LocalHTTPServer.testPagesDirectory() else {
            throw LocalHTTPServer.ServerError.testPagesMissing
        }
        let server = LocalHTTPServer(rootDirectory: directory)
        let port = try await server.start()
        return (server, port)
    }

    private func openSocket(port: UInt16) async throws -> RawSocket {
        let socket = try await RawSocket.connect(port: port)
        let request = [
            "GET /runtime HTTP/1.1",
            "Host: 127.0.0.1:\(port)",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: \(Self.rfcKey)",
            "Sec-WebSocket-Version: 13",
            "",
            ""
        ].joined(separator: "\r\n")
        try await socket.sendRaw(Data(request.utf8))
        return socket
    }

    private func rawRequest(port: UInt16, lines: [String]) async throws -> String {
        let socket = try await RawSocket.connect(port: port)
        defer { socket.close() }
        try await socket.sendRaw(Data((lines + ["", ""]).joined(separator: "\r\n").utf8))
        let data = try await socket.readUntil(Data("\r\n\r\n".utf8), timeout: 3)
        return String(decoding: data, as: UTF8.self)
    }

    private func waitFor(
        timeout: TimeInterval = 3,
        condition: @escaping () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("condition not met before timeout")
    }
}

private final class RawSocket {
    struct Frame {
        let opcode: UInt8
        let payload: Data
    }

    private let connection: NWConnection
    private var buffer = Data()
    private let queue = DispatchQueue(label: "websocket.test.raw")

    private init(connection: NWConnection) {
        self.connection = connection
    }

    static func connect(port: UInt16) async throws -> RawSocket {
        let connection = NWConnection(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp
        )
        let socket = RawSocket(connection: connection)
        try await withCheckedThrowingContinuation { continuation in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    connection.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            connection.start(queue: socket.queue)
        }
        return socket
    }

    func close() {
        connection.cancel()
    }

    func sendRaw(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                guard let error else {
                    continuation.resume(returning: ())
                    return
                }
                continuation.resume(throwing: error)
            })
        }
    }

    func sendMasked(opcode: UInt8, payload: Data) async throws {
        let mask: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        var frame = Data([0x80 | opcode, 0x80 | UInt8(payload.count)])
        frame.append(contentsOf: mask)
        for (index, byte) in payload.enumerated() {
            frame.append(byte ^ mask[index % 4])
        }
        try await sendRaw(frame)
    }

    func readUntil(_ delimiter: Data, timeout: TimeInterval = 3) async throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while buffer.range(of: delimiter) == nil {
            guard Date() < deadline else { throw URLError(.timedOut) }
            let chunk = try await receiveChunk()
            if chunk.isEmpty { throw URLError(.cannotParseResponse) }
            buffer.append(chunk)
        }
        guard let range = buffer.range(of: delimiter) else {
            throw URLError(.cannotParseResponse)
        }
        let result = buffer.subdata(in: buffer.startIndex..<range.upperBound)
        buffer.removeSubrange(buffer.startIndex..<range.upperBound)
        return result
    }

    func readFrame(timeout: TimeInterval) async throws -> Frame {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let frame = extractFrame() { return frame }
            guard Date() < deadline else { throw URLError(.timedOut) }
            let chunk = try await receiveChunk()
            if chunk.isEmpty { throw URLError(.networkConnectionLost) }
            buffer.append(chunk)
        }
    }

    private func receiveChunk() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) {
                data, _, complete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if complete {
                    continuation.resume(returning: Data())
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    private func extractFrame() -> Frame? {
        guard buffer.count >= 2 else { return nil }
        let base = buffer.startIndex
        let first = buffer[base]
        let second = buffer[base + 1]
        var length = Int(second & 0x7F)
        var headerLength = 2
        if length == 126 {
            guard buffer.count >= 4 else { return nil }
            length = Int(buffer[base + 2]) << 8
                | Int(buffer[base + 3])
            headerLength = 4
        }
        let masked = second & 0x80 != 0
        let maskLength = masked ? 4 : 0
        guard buffer.count >= headerLength + maskLength + length else { return nil }
        let payloadStart = base + headerLength + maskLength
        var payload = buffer.subdata(in: payloadStart..<(payloadStart + length))
        if masked {
            let maskStart = base + headerLength
            for index in payload.indices {
                payload[index] ^= buffer[maskStart + (index - payload.startIndex) % 4]
            }
        }
        buffer.removeFirst(headerLength + maskLength + length)
        return Frame(opcode: first & 0x0F, payload: payload)
    }
}
