import Foundation
import WebKit

/// Per-frame liveness data. The probe reports only execution signals (timers, visibility,
/// network state and WebSocket counters); it never uploads page content or credentials.
struct WebPageRuntimeSnapshot: Codable, Equatable {
    let type: String
    let frameID: String
    let origin: String
    let isTopFrame: Bool
    let timestamp: Double
    let visibility: String
    let heartbeatCount: Int
    let intervalMilliseconds: Int
    let online: Bool
    let title: String?
    let webSocketConnections: Int
    let webSocketOpenCount: Int
    let webSocketMessageCount: Int
    let webSocketSentCount: Int
    let webSocketCloseCount: Int
    let webSocketErrorCount: Int
    let webSocketOrigin: String?

    var age: TimeInterval {
        max(0, Date().timeIntervalSince1970 - timestamp / 1_000)
    }

    /// A page tick is a strictly newer top-frame counter. The initial `start` and periodic
    /// `snapshot` messages carry the same counter and are not ticks.
    func isNewTick(comparedTo previous: WebPageRuntimeSnapshot?) -> Bool {
        guard isTopFrame else { return false }
        switch type {
        case "heartbeat":
            guard let previous else { return true }
            return heartbeatCount > previous.heartbeatCount
        case "start":
            return false
        case "visibilitychange":
            // The page posts this synchronously from a DOM event, not from its timer. It is
            // still a genuine execution signal when the counter advanced.
            guard let previous else { return true }
            return heartbeatCount > previous.heartbeatCount
        default:
            return false
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case frameID = "frameId"
        case origin
        case isTopFrame
        case timestamp
        case visibility
        case heartbeatCount
        case intervalMilliseconds
        case online
        case title
        case webSocketConnections
        case webSocketOpenCount
        case webSocketMessageCount
        case webSocketSentCount
        case webSocketCloseCount
        case webSocketErrorCount
        case webSocketOrigin
    }

    init(
        type: String,
        frameID: String,
        origin: String,
        isTopFrame: Bool,
        timestamp: Double,
        visibility: String,
        heartbeatCount: Int,
        intervalMilliseconds: Int,
        online: Bool,
        title: String?,
        webSocketConnections: Int = 0,
        webSocketOpenCount: Int = 0,
        webSocketMessageCount: Int = 0,
        webSocketSentCount: Int = 0,
        webSocketCloseCount: Int = 0,
        webSocketErrorCount: Int = 0,
        webSocketOrigin: String? = nil
    ) {
        self.type = type
        self.frameID = frameID
        self.origin = origin
        self.isTopFrame = isTopFrame
        self.timestamp = timestamp
        self.visibility = visibility
        self.heartbeatCount = heartbeatCount
        self.intervalMilliseconds = intervalMilliseconds
        self.online = online
        self.title = title
        self.webSocketConnections = webSocketConnections
        self.webSocketOpenCount = webSocketOpenCount
        self.webSocketMessageCount = webSocketMessageCount
        self.webSocketSentCount = webSocketSentCount
        self.webSocketCloseCount = webSocketCloseCount
        self.webSocketErrorCount = webSocketErrorCount
        self.webSocketOrigin = webSocketOrigin
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decode(String.self, forKey: .type)
        frameID = try values.decode(String.self, forKey: .frameID)
        origin = try values.decode(String.self, forKey: .origin)
        isTopFrame = try values.decode(Bool.self, forKey: .isTopFrame)
        timestamp = try values.decode(Double.self, forKey: .timestamp)
        visibility = try values.decode(String.self, forKey: .visibility)
        heartbeatCount = try values.decode(Int.self, forKey: .heartbeatCount)
        intervalMilliseconds = try values.decode(Int.self, forKey: .intervalMilliseconds)
        online = try values.decode(Bool.self, forKey: .online)
        title = try values.decodeIfPresent(String.self, forKey: .title)
        webSocketConnections = try values.decodeIfPresent(Int.self, forKey: .webSocketConnections) ?? 0
        webSocketOpenCount = try values.decodeIfPresent(Int.self, forKey: .webSocketOpenCount) ?? 0
        webSocketMessageCount = try values.decodeIfPresent(Int.self, forKey: .webSocketMessageCount) ?? 0
        webSocketSentCount = try values.decodeIfPresent(Int.self, forKey: .webSocketSentCount) ?? 0
        webSocketCloseCount = try values.decodeIfPresent(Int.self, forKey: .webSocketCloseCount) ?? 0
        webSocketErrorCount = try values.decodeIfPresent(Int.self, forKey: .webSocketErrorCount) ?? 0
        webSocketOrigin = try values.decodeIfPresent(String.self, forKey: .webSocketOrigin)
    }
}

struct WebPageRuntimeAggregate: Equatable {
    var frameCount = 0
    var topFrame: WebPageRuntimeSnapshot?
    var latestSnapshot: WebPageRuntimeSnapshot?
    var webSocketConnections = 0
    var webSocketOpenCount = 0
    var webSocketMessageCount = 0
    var webSocketSentCount = 0
    var webSocketCloseCount = 0
    var webSocketErrorCount = 0
    var webSocketOrigins: Set<String> = []

    var hasWebSocketActivity: Bool {
        webSocketOpenCount > 0 || webSocketMessageCount > 0 || webSocketSentCount > 0
    }
}

enum WebPageRuntimeEvent: Equatable {
    case snapshot(WebPageRuntimeSnapshot)
    case heartbeatStale(TimeInterval)
    case processTerminated
    case networkChanged(Bool)
    case webSocketChanged(WebPageRuntimeAggregate)
}

/// Receives a lightweight heartbeat from every frame. It deliberately does not manipulate
/// `document.visibilityState`, synthesize input, or claim that a remote game session is alive.
@MainActor
final class WebPageRuntimeMonitor: NSObject, ObservableObject {
    static let messageHandlerName = "cloudFloatRuntime"

    @Published private(set) var frames: [String: WebPageRuntimeSnapshot] = [:]
    @Published private(set) var lastSnapshot: WebPageRuntimeSnapshot?
    @Published private(set) var lastSnapshotAt: Date?
    /// Last time a real page tick was observed. This is deliberately separate from
    /// `lastSnapshotAt`: WebSocket/visibility/title messages must not make a suspended
    /// heartbeat timer look alive.
    @Published private(set) var lastHeartbeatAt: Date?
    @Published private(set) var heartbeatCount: Int = 0
    @Published private(set) var isOnline: Bool = true
    @Published private(set) var visibility: String = "unknown"
    @Published private(set) var isStale: Bool = false
    @Published private(set) var aggregate = WebPageRuntimeAggregate()
    @Published private(set) var lastError: String?
    /// Longest wall-clock gap observed between two heartbeat messages. The page ticks every
    /// second, so a value near 1 s means timers kept running and a value of many seconds is
    /// direct evidence of throttling/suspension. It is measured, never inferred.
    @Published private(set) var maximumHeartbeatGap: TimeInterval = 0
    @Published private(set) var lastHeartbeatGap: TimeInterval = 0
    /// Time since the most recent real page tick. This is the only freshness signal used for
    /// scheduling evidence; `lastSnapshotAt` also moves for WebSocket/title/visibility events.
    var heartbeatAge: TimeInterval? {
        lastHeartbeatAt.map { max(0, now().timeIntervalSince($0)) }
    }

    /// Single convenience handler used by lightweight tools (e.g. Test Lab). Multiple
    /// observers can coexist with it; adding an observer never replaces `onEvent`.
    var onEvent: ((WebPageRuntimeEvent) -> Void)?

    private var observers: [UUID: (WebPageRuntimeEvent) -> Void] = [:]
    private var lastTopHeartbeatAt: Date?

    private let userContentController: WKUserContentController
    private weak var webView: WKWebView?
    private let now: () -> Date
    private let staleAfter: TimeInterval

    init(
        configuration: WKWebViewConfiguration,
        staleAfter: TimeInterval = 5.0,
        now: @escaping () -> Date = Date.init
    ) {
        self.userContentController = configuration.userContentController
        self.now = now
        self.staleAfter = staleAfter
        super.init()
        userContentController.add(self, name: Self.messageHandlerName)
    }

    func attach(webView: WKWebView) {
        self.webView = webView
    }

    func shutdown() {
        observers.removeAll()
        userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
        webView = nil
    }

    @discardableResult
    func addObserver(_ handler: @escaping (WebPageRuntimeEvent) -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        return id
    }

    func removeObserver(_ id: UUID?) {
        guard let id else { return }
        observers.removeValue(forKey: id)
    }

    private func emit(_ event: WebPageRuntimeEvent) {
        onEvent?(event)
        for handler in observers.values {
            handler(event)
        }
    }

    func reset(reason: String) {
        frames.removeAll()
        lastSnapshot = nil
        lastSnapshotAt = nil
        lastHeartbeatAt = nil
        lastTopHeartbeatAt = nil
        heartbeatCount = 0
        isStale = false
        aggregate = WebPageRuntimeAggregate()
        lastError = nil
        maximumHeartbeatGap = 0
        lastHeartbeatGap = 0
        _ = reason
    }

    func checkFreshness() {
        guard let lastHeartbeatAt else {
            if isStale { return }
            isStale = true
            emit(.heartbeatStale(staleAfter))
            return
        }
        let age = now().timeIntervalSince(lastHeartbeatAt)
        let nextStale = age > staleAfter
        guard nextStale != isStale else { return }
        isStale = nextStale
        if nextStale {
            emit(.heartbeatStale(age))
        }
    }

    /// Internal so tests can drive the exact message path without a live WebKit bridge.
    func receive(_ body: Any) {
        guard let dictionary = body as? [String: Any],
              JSONSerialization.isValidJSONObject(dictionary) else {
            lastError = "心跳消息格式无效"
            return
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: dictionary)
            guard data.count <= 24_576 else {
                lastError = "心跳消息过大"
                return
            }
            let snapshot = Self.sanitize(
                try JSONDecoder().decode(WebPageRuntimeSnapshot.self, from: data)
            )
            guard ["heartbeat", "snapshot", "websocket", "start", "stop", "visibilitychange",
                   "online", "offline", "titlechange"].contains(snapshot.type) else {
                return
            }
            let previousFrame = frames[snapshot.frameID]
            let previousTop = snapshot.isTopFrame
                ? (previousFrame?.isTopFrame == true ? previousFrame : aggregate.topFrame)
                : previousFrame
            frames[snapshot.frameID] = snapshot
            let previous = aggregate
            let previousOnline = isOnline
            let receivedAt = now()
            let isNewDocument = snapshot.type == "start" && snapshot.isTopFrame
            let isNewTick = snapshot.isNewTick(
                comparedTo: snapshot.isTopFrame ? previousTop : previousFrame
            )
            if isNewDocument {
                // A new document restarted the counter; the next heartbeat anchors itself
                // without inventing a gap from the document-start notification.
                lastTopHeartbeatAt = nil
            } else if isNewTick {
                // Measure only real page ticks, so an extra snapshot/visibility message does
                // not look like a scheduling gap. The top-frame baseline is independent of
                // messages from subframes.
                let baseline = lastTopHeartbeatAt ?? receivedAt
                lastHeartbeatGap = max(0, receivedAt.timeIntervalSince(baseline))
                maximumHeartbeatGap = max(maximumHeartbeatGap, lastHeartbeatGap)
                lastTopHeartbeatAt = receivedAt
            }
            if isNewTick {
                lastHeartbeatAt = receivedAt
            }
            aggregate = Self.makeAggregate(frames: frames)
            lastSnapshot = aggregate.topFrame ?? aggregate.latestSnapshot
            lastSnapshotAt = receivedAt
            heartbeatCount = aggregate.topFrame?.heartbeatCount
                ?? frames.values.map(\.heartbeatCount).max()
                ?? 0
            visibility = snapshot.visibility
            isOnline = snapshot.online
            if isNewTick {
                isStale = false
            }
            lastError = nil
            emit(.snapshot(snapshot))
            if previousOnline != snapshot.online {
                emit(.networkChanged(snapshot.online))
            }
            if previous.webSocketOpenCount != aggregate.webSocketOpenCount
                || previous.webSocketMessageCount != aggregate.webSocketMessageCount
                || previous.webSocketConnections != aggregate.webSocketConnections {
                emit(.webSocketChanged(aggregate))
            }
        } catch {
            lastError = "心跳消息解析失败"
        }
    }

    private static func makeAggregate(
        frames: [String: WebPageRuntimeSnapshot]
    ) -> WebPageRuntimeAggregate {
        var result = WebPageRuntimeAggregate()
        result.frameCount = frames.count
        result.topFrame = frames.values
            .filter(\.isTopFrame)
            .max(by: { $0.timestamp < $1.timestamp })
        result.latestSnapshot = frames.values.max(by: { $0.timestamp < $1.timestamp })
        result.webSocketConnections = frames.values.map(\.webSocketConnections).reduce(0, +)
        result.webSocketOpenCount = frames.values.map(\.webSocketOpenCount).reduce(0, +)
        result.webSocketMessageCount = frames.values.map(\.webSocketMessageCount).reduce(0, +)
        result.webSocketSentCount = frames.values.map(\.webSocketSentCount).reduce(0, +)
        result.webSocketCloseCount = frames.values.map(\.webSocketCloseCount).reduce(0, +)
        result.webSocketErrorCount = frames.values.map(\.webSocketErrorCount).reduce(0, +)
        result.webSocketOrigins = Set(frames.values.compactMap(\.webSocketOrigin))
        return result
    }

    private static func sanitize(_ snapshot: WebPageRuntimeSnapshot) -> WebPageRuntimeSnapshot {
        let origin = MediaFrameSnapshot.sanitizedOrigin(snapshot.origin)
        let wsOrigin = snapshot.webSocketOrigin.map(MediaFrameSnapshot.sanitizedOrigin)
        return WebPageRuntimeSnapshot(
            type: snapshot.type,
            frameID: String(snapshot.frameID.prefix(64)),
            origin: origin,
            isTopFrame: snapshot.isTopFrame,
            timestamp: snapshot.timestamp,
            visibility: String(snapshot.visibility.prefix(24)),
            heartbeatCount: max(0, snapshot.heartbeatCount),
            intervalMilliseconds: min(max(snapshot.intervalMilliseconds, 100), 60_000),
            online: snapshot.online,
            title: snapshot.title.map { String($0.prefix(120)) },
            webSocketConnections: max(0, snapshot.webSocketConnections),
            webSocketOpenCount: max(0, snapshot.webSocketOpenCount),
            webSocketMessageCount: max(0, snapshot.webSocketMessageCount),
            webSocketSentCount: max(0, snapshot.webSocketSentCount),
            webSocketCloseCount: max(0, snapshot.webSocketCloseCount),
            webSocketErrorCount: max(0, snapshot.webSocketErrorCount),
            webSocketOrigin: wsOrigin == "opaque" ? nil : wsOrigin
        )
    }

    static func makeUserScript() -> WKUserScript {
        WKUserScript(
            source: source,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }

    private static let source = """
        (function() {
          if (window.__airpipRuntimeProbe) { return; }
          var frameID = 'frame-' + Math.random().toString(36).slice(2, 10);
          var origin = '';
          try { origin = location.origin; } catch (e) {}
          var heartbeatCount = 0;
          var interval = 1000;
          var timer = null;
          var wsConnections = 0;
          var wsOpen = 0;
          var wsMessages = 0;
          var wsSent = 0;
          var wsClosed = 0;
          var wsErrors = 0;
          var wsOrigin = null;
          function post(type) {
            try {
              window.webkit.messageHandlers.cloudFloatRuntime.postMessage({
                type: type,
                frameId: frameID,
                origin: origin,
                isTopFrame: window === window.top,
                timestamp: Date.now(),
                visibility: document.visibilityState || 'unknown',
                heartbeatCount: heartbeatCount,
                intervalMilliseconds: interval,
                online: navigator.onLine !== false,
                title: (document.title || '').slice(0, 120),
                webSocketConnections: wsConnections,
                webSocketOpenCount: wsOpen,
                webSocketMessageCount: wsMessages,
                webSocketSentCount: wsSent,
                webSocketCloseCount: wsClosed,
                webSocketErrorCount: wsErrors,
                webSocketOrigin: wsOrigin
              });
            } catch (e) {}
          }
          function tick() {
            heartbeatCount += 1;
            post('heartbeat');
          }
          function start() {
            if (timer !== null) { return; }
            timer = setInterval(tick, interval);
            post('start');
          }
          function stop() {
            if (timer === null) { return; }
            clearInterval(timer);
            timer = null;
            post('stop');
          }
          try {
            var NativeWebSocket = window.WebSocket;
            if (typeof NativeWebSocket === 'function' && !NativeWebSocket.__airpipWrapped) {
              function AirpipWebSocket(url, protocols) {
                var socket = protocols === undefined
                  ? new NativeWebSocket(url)
                  : new NativeWebSocket(url, protocols);
                try {
                  wsOrigin = new URL(String(url), location.href).origin;
                } catch (e) {}
                wsConnections += 1;
                socket.addEventListener('open', function() {
                  wsOpen += 1;
                  post('websocket');
                });
                socket.addEventListener('message', function() {
                  wsMessages += 1;
                  post('websocket');
                });
                socket.addEventListener('close', function() {
                  wsConnections = Math.max(0, wsConnections - 1);
                  wsClosed += 1;
                  post('websocket');
                });
                socket.addEventListener('error', function() {
                  wsErrors += 1;
                  post('websocket');
                });
                var nativeSend = socket.send;
                socket.send = function(data) {
                  wsSent += 1;
                  post('websocket');
                  return nativeSend.call(socket, data);
                };
                return socket;
              }
              AirpipWebSocket.prototype = NativeWebSocket.prototype;
              AirpipWebSocket.CONNECTING = 0;
              AirpipWebSocket.OPEN = 1;
              AirpipWebSocket.CLOSING = 2;
              AirpipWebSocket.CLOSED = 3;
              AirpipWebSocket.__airpipWrapped = true;
              window.WebSocket = AirpipWebSocket;
            }
          } catch (e) {}
          window.__airpipRuntimeProbe = {
            snapshot: function() { post('snapshot'); },
            stop: stop,
            start: start
          };
          document.addEventListener('visibilitychange', function() {
            post('visibilitychange');
          });
          window.addEventListener('online', function() { post('online'); });
          window.addEventListener('offline', function() { post('offline'); });
          document.addEventListener('DOMContentLoaded', function() { post('titlechange'); });
          if (document.title) { post('titlechange'); }
          start();
        })();
        """
}

extension WebPageRuntimeMonitor: WKScriptMessageHandler {
    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        Task { @MainActor [weak self] in
            self?.receive(message.body)
        }
    }
}
