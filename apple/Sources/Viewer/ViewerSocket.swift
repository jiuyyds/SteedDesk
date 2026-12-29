import CoreGraphics
import Foundation

/// Only derive secondary channels from the caller's authenticated socket. No server message can change the peer.
struct ViewerEndpoint {
    enum Channel: Equatable { case stream, control(UUID), clipboard, terminal }
    private let stream: URL
    private let auxiliary: URLComponents
    private(set) var viewOnly: Bool
    let isLAN: Bool
    let measuredRTT: Double?

    // A new hello during a resolution change can only restrict this session.
    mutating func restrictToViewing() { viewOnly = true }

    init?(_ url: URL) {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "ws" || parts.scheme == "wss",
              let host = parts.percentEncodedHost, let port = parts.port, (1...65535).contains(port),
              parts.percentEncodedPath == "/stream", parts.fragment == nil,
              parts.user == nil, parts.password == nil,
              let query = parts.queryItems, query.filter({ $0.name == "secret" }).count == 1,
              let secrets = parts.percentEncodedQueryItems?.filter({ $0.name == "secret" }),
              secrets.count == 1, secrets[0].value?.isEmpty == false else { return nil }
        let routes = query.filter { $0.name == "route" }
        guard routes.count <= 1 else { return nil }
        isLAN = routes.first?.value == "lan"
        guard isLAN ? Self.isLANAddress(host) : host == "127.0.0.1" else { return nil }
        stream = url
        measuredRTT = query.first { $0.name == "rtt_ms" }?.value.flatMap(Double.init)
            .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        viewOnly = query.contains {
            $0.name == "view_only" && ($0.value == "1" || $0.value?.lowercased() == "true")
        }
        parts.percentEncodedQueryItems = secrets
        auxiliary = parts
    }

    // Match core/src/lan.rs and require canonical decimal octets, without DNS or percent escapes.
    static func isLANAddress(_ host: String) -> Bool {
        let octets = host.components(separatedBy: ".").compactMap(UInt8.init)
        guard octets.count == 4, octets.map(String.init).joined(separator: ".") == host else { return false }
        switch octets[0] {
        case 10: return octets[1] != 144
        case 172: return (16...31).contains(octets[1])
        case 192: return octets[1] == 168
        default: return false
        }
    }

    var streamRequestURL: URL {
        guard var parts = URLComponents(url: stream, resolvingAgainstBaseURL: false) else { return stream }
        // Keep the original escapes (notably %2B in form-encoded credentials).
        let capabilities = ["split_control", "video_ack", "local_cursor"]
        parts.percentEncodedQueryItems?.removeAll { capabilities.contains($0.name.removingPercentEncoding ?? "") }
        if !viewOnly {
            parts.percentEncodedQueryItems?.append(URLQueryItem(name: "split_control", value: "1"))
            parts.percentEncodedQueryItems?.append(URLQueryItem(name: "video_ack", value: "1"))
        }
        #if os(iOS)
        // A desktop can send its pointer separately even on a read-only stream.
        parts.percentEncodedQueryItems?.append(URLQueryItem(name: "local_cursor", value: "1"))
        #endif
        return parts.url!
    }

    func url(_ channel: Channel) -> URL {
        var copy = auxiliary
        switch channel {
        case .stream: return stream
        case .control(let token):
            copy.path = "/control"
            copy.percentEncodedQueryItems?.append(URLQueryItem(name: "control_token", value: token.uuidString))
        case .clipboard: copy.path = "/clipboard"
        case .terminal: copy.path = "/terminal"
        }
        return copy.url!
    }
}

private final class ViewerSocketDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class ViewerSocket {
    typealias Message = URLSessionWebSocketTask.Message
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let answersHeartbeat: Bool
    private var reader: Task<Void, Never>?
    private var closed = false
    private var pendingBytes = 0
    private var disconnected: (() -> Void)?

    init?(_ endpoint: ViewerEndpoint, _ channel: ViewerEndpoint.Channel) {
        guard channel == .stream || !endpoint.viewOnly else { return nil }
        answersHeartbeat = channel != .clipboard && channel != .terminal
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [
            "HTTPEnable": false, "HTTPSEnable": false, "SOCKSEnable": false,
            "ProxyAutoConfigEnable": false, "ProxyAutoDiscoveryEnable": false
        ]
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config, delegate: ViewerSocketDelegate(), delegateQueue: nil)
        task = session.webSocketTask(with: channel == .stream ? endpoint.streamRequestURL : endpoint.url(channel))
        switch channel {
        case .control: task.maximumMessageSize = 65536
        case .clipboard: task.maximumMessageSize = 21 * 1024 * 1024
        case .stream, .terminal: task.maximumMessageSize = 12 * 1024 * 1024
        }
    }

    func open(receive: @escaping @MainActor @Sendable (Message) async -> Void, disconnected: @escaping () -> Void) {
        self.disconnected = disconnected
        task.resume()
        reader = Task.detached(priority: .userInitiated) { [weak self, task, answersHeartbeat] in
            // Allow one read ahead. Await each delivery, including async video preparation,
            // before starting the next so a codec change cannot overtake a frame.
            var delivery: Task<Void, Never>?
            do {
                while !Task.isCancelled {
                    let message = try await task.receive()
                    if answersHeartbeat, case .string(let text) = message,
                       text.utf8.count <= 65536,
                       let info = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                       info["type"] as? String == "ping", let stamp = info["ts_ms"] as? UInt64 {
                        try await task.send(.string(#"{"type":"pong","ts_ms":\#(stamp)}"#))
                        continue
                    }
                    await delivery?.value
                    guard !Task.isCancelled else { return }
                    delivery = Task { @MainActor [weak self] in
                        if self?.closed == false { await receive(message) }
                    }
                }
            } catch {
                await delivery?.value
                await self?.failed()
            }
        }
    }

    func send(_ json: [String: Any]) {
        guard let bytes = try? JSONSerialization.data(withJSONObject: json) else { return }
        sendText(bytes)
    }

    func sendText(_ bytes: Data) {
        transmit(.string(String(decoding: bytes, as: UTF8.self)), bytes: bytes.count)
    }

    func send(_ data: Data) {
        transmit(.data(data), bytes: data.count)
    }

    private func transmit(_ message: Message, bytes: Int) {
        guard !closed else { return }
        // Control receives small JSON messages but can send many text/key packets
        // in one UI event, before any completion can decrement pendingBytes.
        let sendBudget = max(1024 * 1024, task.maximumMessageSize * 2)
        guard pendingBytes + bytes <= sendBudget else { failed(); return }
        pendingBytes += bytes
        task.send(message) { [weak self] error in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingBytes -= bytes
                if error != nil { self.failed() }
            }
        }
    }

    private func failed() {
        guard !closed else { return }
        let handler = disconnected
        close()
        handler?()
    }

    func close() {
        closed = true
        reader?.cancel()
        reader = nil
        disconnected = nil
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    deinit {
        reader?.cancel()
        session.invalidateAndCancel()
    }
}

/// Older Windows hosts support both channels and omit capability flags.
struct ViewerFeatures {
    let terminal: Bool
    let privacyScreen: Bool
    let windowsHost: Bool
    let textInput: Bool

    init(_ hello: [String: Any], viewOnly: Bool = false) {
        terminal = !viewOnly && (hello["supports_terminal"] as? Bool ?? true)
        privacyScreen = !viewOnly && (hello["supports_privacy_screen"] as? Bool ?? true)
        textInput = !viewOnly && hello["supports_text_input"] as? Bool == true
        // Original Windows hello has no platform. Earlier Mac hosts identified their encoder only.
        if let platform = hello["platform"] as? String {
            windowsHost = platform.lowercased() == "windows"
        } else {
            windowsHost = hello["encoder"] as? String != "VideoToolbox"
        }
    }
}

struct ViewerConfig {
    enum Quality: String, CaseIterable {
        case automatic = "自动"
        case lan = "局域网超清 (原生60fps · 35M)"
        case ultra = "原画"
        case high = "高清"
        case balanced = "均衡"
        case smooth = "流畅"

        var preset: (fps: Int, bitrate: Int)? {
            switch self {
            case .automatic: nil
            case .lan: (60, 35000)
            case .ultra: (60, 16000)
            case .high: (60, 6000)
            case .balanced: (60, 3000)
            case .smooth: (30, 1200)
            }
        }
    }

    private let initialFPS: Int
    private let initialBitrate: Int
    var quality: Quality {
        didSet { if quality == .lan { resolution = .zero } }
    }
    var resolution: CGSize

    init(_ url: URL) {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func number(_ key: String) -> Int? {
            query.first { $0.name == key }?.value.flatMap(UInt32.init).map(Int.init)
        }
        let fps = number("fps") ?? 60
        let bitrate = number("bitrate") ?? (ViewerEndpoint(url)?.isLAN == true ? 35000 : 10000)
        initialFPS = fps
        initialBitrate = bitrate
        resolution = CGSize(width: number("width") ?? 0, height: number("height") ?? 0)
        let abr = query.first { $0.name == "abr" }?.value?.lowercased()
        quality = abr == "0" || abr == "false"
            ? Quality.allCases.first { $0.preset?.bitrate == bitrate } ?? .high
            : .automatic
    }

    var message: [String: Any] {
        ["type": "config", "max_width": Int(resolution.width), "max_height": Int(resolution.height),
         "fps": quality.preset?.fps ?? initialFPS, "bitrate_kbps": quality.preset?.bitrate ?? initialBitrate,
         "auto_abr": quality == .automatic, "user_res_locked": quality != .automatic || resolution != .zero]
    }
}
