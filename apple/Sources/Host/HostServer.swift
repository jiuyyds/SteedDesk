#if os(macOS)
import AppKit
#endif
import CryptoKit
import Foundation
import Network

/// All stream and gateway state is serialized on the main queue.
/// No listener exists until the local user enables hosting.
@MainActor
final class HostServer {
    // LAN and EasyTier advertise the same ports. Only the internal mesh
    // forwarders use ephemeral loopback ports.
    enum Port: UInt16, CaseIterable {
        case gateway = 48190
        case stream = 48191
    }

    @MainActor private final class Peer {
        let connection: NWConnection
        // Preserve the upgrade, hello and video order without blocking other connections.
        let queue = DispatchQueue(label: "SteedDesk.HostPeer", qos: .userInitiated)
        let port: Port
        let route: LANHost.Route?
        var credential: SHA256.Digest?
        var controlToken: String?
        let started = ProcessInfo.processInfo.systemUptime
        var request: HostRequest?
        var probeBytes = 0
        var socket = HostWebSocket()
        var viewOnly = false
        var localCursor = false
        var pendingSends = 0
        var pendingBytes = 0
        #if os(macOS)
        var clipboard: ClipboardChannel?
        #endif

        init(_ connection: NWConnection, port: Port, route: LANHost.Route?) {
            self.connection = connection
            self.port = port
            self.route = route
        }
    }

    var onConnect: ((String, HostOptions) -> Void)?
    var onDisconnect: (() -> Void)?
    var onCommand: ((HostCommand) -> Void)?
    #if os(macOS)
    var onInput: ((Data) -> Void)?
    private var pasteboard: NSPasteboard?
    private var addressExpiry: Task<Void, Never>? {
        didSet { oldValue?.cancel() }
    }
    #endif
    var onFailure: ((Error) -> Void)?
    private(set) var gatewayPort: UInt16 = 0
    private(set) var streamPort: UInt16 = 0
    var streamIsLAN: Bool { stream?.route != nil }
    var clipboardAllowed: Bool { stream?.viewOnly == false }
    let lan = LANHost()

    private let digest: SHA256.Digest
    private let hostname: String
    private let viewOnly: Bool
    private var listeners = [NWListener]()
    private var peers = [ObjectIdentifier: Peer]()
    private var stream: Peer?
    private var control: Peer?
    private var clipboard: Peer?
    private var startup: CheckedContinuation<Void, Error>?

    #if os(macOS)
    convenience init(address: String, secret: String, hostname: String, pasteboard: NSPasteboard?) throws {
        try self.init(address: address, secret: secret, hostname: hostname)
        self.pasteboard = pasteboard
    }
    #endif

    init(address: String, secret: String, hostname: String, viewOnly: Bool = false) throws {
        guard address == "127.0.0.1" else {
            throw HostError("共享服务只能绑定本机回环地址")
        }
        guard !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HostError("共享密钥不能为空")
        }
        self.digest = SHA256.hash(data: Data(secret.utf8))
        self.hostname = hostname
        #if os(macOS)
        self.viewOnly = viewOnly
        #else
        // A mobile broadcast can never grant access to input or the clipboard.
        self.viewOnly = true
        #endif
        lan.onAccept = { [weak self] connection, port, route in
            guard let self else { connection.cancel(); return }
            self.accept(connection, port: port, route: route)
        }
    }

    func configureLAN(deviceID: String, addresses: [String], pairingTag: String?, discoverable: Bool, hostname: String) {
        // Account broadcasts identify the host by its registered device ID.
        // Only temporary invitations have a pairing tag. Neither accepts LAN grants.
        let addresses = viewOnly && deviceID.isEmpty && pairingTag?.isEmpty != false ? [] : addresses
        #if os(macOS)
        // Discovery polls every second. Give an established account stream one
        // more poll, without retaining listeners, handshakes or temporary grants.
        if !viewOnly, let stream, let route = stream.route, !addresses.contains(route.local),
           stream.credential == digest, case .ready = stream.connection.state,
           !deviceID.isEmpty, deviceID == lan.deviceID, pairingTag == nil, lan.pairingTag == nil {
            if addressExpiry == nil {
                addressExpiry = Task { [weak self, weak stream] in
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled, let stream else { return }
                    self?.close(stream)
                }
            }
        } else {
            addressExpiry = nil
        }
        #endif
        for peer in peers.values {
            guard let route = peer.route, !addresses.contains(route.local) else { continue }
            #if os(macOS)
            if addressExpiry != nil, upgraded(peer) { continue }
            #endif
            close(peer)
        }
        lan.configure(deviceID: deviceID, addresses: addresses, pairingTag: pairingTag,
                      discoverable: !viewOnly && discoverable, hostname: hostname)
    }

    private func authorized(_ key: String, for peer: Peer) -> Bool {
        guard !key.isEmpty else { return false }
        if SHA256.hash(data: Data(key.utf8)) == digest { return true }
        #if os(macOS)
        guard !viewOnly, let route = peer.route else { return false }
        return lan.accepts(key, from: route.remote)
        #else
        return false
        #endif
    }

    private func matchesStream(_ key: String, from peer: Peer) -> Bool {
        guard let stream, stream.route == peer.route else { return false }
        return stream.credential == SHA256.hash(data: Data(key.utf8))
    }

    private func upgraded(_ peer: Peer) -> Bool {
        peer === stream || peer === control || peer === clipboard
    }

    func start() async throws {
        do {
            for port in Port.allCases {
                let tcp = NWProtocolTCP.Options()
                tcp.noDelay = true
                let parameters = NWParameters(tls: nil, tcp: tcp)
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
                let listener = try NWListener(using: parameters)
                listeners.append(listener)
                listener.newConnectionHandler = { [weak self] connection in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.listeners.count == Port.allCases.count, self.startup == nil else {
                            connection.cancel()
                            return
                        }
                        self.accept(connection, port: port)
                    }
                }
                try await withCheckedThrowingContinuation { continuation in
                    startup = continuation
                    listener.stateUpdateHandler = { [weak self, weak listener] state in
                        DispatchQueue.main.async { [weak self, weak listener] in
                            guard let self, self.listeners.contains(where: { $0 === listener }) else { return }
                            switch state {
                            case .ready:
                                if listener === self.listeners.last {
                                    self.startup?.resume()
                                    self.startup = nil
                                }
                            case .failed(let error), .waiting(let error):
                                if let startup = self.startup {
                                    self.startup = nil
                                    startup.resume(throwing: error)
                                } else {
                                    self.stop()
                                    self.onFailure?(error)
                                }
                            default: break
                            }
                        }
                    }
                    listener.start(queue: .main)
                }
                guard listeners.last === listener else { throw CancellationError() }
                try Task.checkCancellation()
                guard let assigned = listener.port?.rawValue, assigned > 0 else {
                    throw HostError("系统未分配共享端口")
                }
                switch port {
                case .gateway: gatewayPort = assigned
                case .stream: streamPort = assigned
                }
            }
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        lan.stop()
        startup?.resume(throwing: CancellationError())
        startup = nil
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
        gatewayPort = 0
        streamPort = 0
        for peer in peers.values { close(peer) }
    }

    func disconnect() {
        if let stream { close(stream) }
    }

    private func close(_ peer: Peer) {
        guard peers.removeValue(forKey: ObjectIdentifier(peer)) != nil else { return }
        peer.connection.forceCancel()
        #if os(macOS)
        if peer === stream { addressExpiry = nil }
        if peer === clipboard {
            peer.clipboard?.stop()
            clipboard = nil
        }
        #endif
        if peer === stream {
            stream = nil
            if let control { close(control) }
            if let clipboard { close(clipboard) }
            onDisconnect?()
        } else if peer === control {
            // Never fall back with potentially held keys after losing a bound controller.
            control = nil
            disconnect()
        }
    }

    private func accept(_ connection: NWConnection, port: Port, route: LANHost.Route? = nil) {
        guard peers.count < (viewOnly ? 6 : 16), case .hostPort(.ipv4(let ip), _) = connection.endpoint,
              route != nil || ip == .loopback else {
            connection.cancel()
            return
        }
        let peer = Peer(connection, port: port, route: route)
        peers[ObjectIdentifier(peer)] = peer
        connection.start(queue: peer.queue)
        receive(peer)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak peer] in
            guard let self, let peer, peer !== self.stream, peer !== self.control else { return }
            #if os(macOS)
            guard peer.clipboard?.active != true else { return }
            #endif
            self.close(peer)
        }
    }

    private func receive(_ peer: Peer) {
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) {
            [weak self, weak peer] data, _, done, error in
            DispatchQueue.main.async { [weak self, weak peer] in
                guard let self, let peer, self.peers[ObjectIdentifier(peer)] != nil else { return }
                guard let data, !data.isEmpty, error == nil else { return self.close(peer) }
                do {
                    peer.socket.buffer.append(data)
                    if !self.upgraded(peer) {
                        try self.handshake(peer)
                        if !self.upgraded(peer), peer.pendingSends > 0 { return }
                    }
                    try self.handleFrames(peer)
                    if done { self.close(peer) }
                    else if self.peers[ObjectIdentifier(peer)] != nil { self.receive(peer) }
                } catch {
                    self.close(peer)
                }
            }
        }
    }

    private func handshake(_ peer: Peer) throws {
        if peer.request == nil {
            let buffer = peer.socket.buffer
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if buffer.count >= 16_384 { throw HostError("请求头过长") }
                return
            }
            guard end.lowerBound < 16_384 else { throw HostError("请求头过长") }
            peer.request = try HostRequest(Data(buffer[..<end.lowerBound]))
            peer.socket.buffer.removeFirst(end.upperBound)
        }
        guard let request = peer.request else { return }
        // Count bandwidth probes incrementally. Never retain a multi-megabyte upload per peer.
        if request.method == "POST", request.path == "/probe/burst" {
            peer.probeBytes += peer.socket.buffer.count
            peer.socket.buffer.removeAll(keepingCapacity: true)
            guard peer.probeBytes >= request.bodyLength else { return }
        } else if peer.socket.buffer.count < request.bodyLength { return }
        if peer.port == .gateway {
            gateway(peer, request)
            return
        }
        guard let response = request.upgrade else { return reply(peer, "400 Bad Request") }
        guard let key = request.query["secret"], !key.isEmpty else { return reply(peer, "403 Forbidden") }
        if request.path == "/control" {
            guard control == nil, let stream, !stream.viewOnly, matchesStream(key, from: peer),
                  let token = stream.controlToken, request.query["control_token"] == token else {
                return reply(peer, "403 Forbidden")
            }
            control = peer
            peer.request = nil
            send(response, to: peer)
            sendJSON(["type": "control_ready"])
            return
        }
        if request.path == "/clipboard" {
            #if os(macOS)
            guard clipboardAllowed, clipboard == nil, matchesStream(key, from: peer) else {
                return reply(peer, "403 Forbidden")
            }
            clipboard = peer
            peer.request = nil
            peer.socket.limit = ClipboardChannel.imageLimit + 1024
            send(response, to: peer)
            let channel = ClipboardChannel(role: .host) { [weak self, weak peer] opcode, data in
                guard let self, let peer, self.clipboard === peer else { return }
                self.send(data, to: peer, opcode: opcode)
            }
            channel.board = pasteboard ?? .general
            peer.clipboard = channel
            channel.start()
            return
            #else
            return reply(peer, "403 Forbidden")
            #endif
        }
        guard authorized(key, for: peer) else { return reply(peer, "403 Forbidden") }
        guard stream == nil else { return reply(peer, "409 Conflict") }
        let options = HostOptions(request.query, userAgent: request.headers["user-agent"] ?? "",
                                  forceViewOnly: viewOnly, directLAN: peer.route != nil)
        peer.viewOnly = options.viewOnly
        peer.localCursor = options.localCursor
        #if os(macOS)
        if !peer.viewOnly, request.query["split_control"] == "1" {
            peer.controlToken = UUID().uuidString
        }
        #endif
        // Consume any one-time grant on upgrade. From here only this connection's
        // digest and route can open auxiliary channels or end the stream.
        peer.credential = SHA256.hash(data: Data(key.utf8))
        // Keep the name the local user approved throughout the session.
        let raw = (peer.credential == digest ? request.query["controller"] : lan.approvedController) ?? ""
        stream = peer
        lan.revoke()
        peer.request = nil
        send(response, to: peer)
        let name = raw.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespaces)
        let fallback = options.viewOnly ? "观看设备" : "远程控制端"
        onConnect?(name.isEmpty ? fallback : String(name.prefix(64)), options)
    }

    private func gateway(_ peer: Peer, _ request: HostRequest) {
        let route = (request.method, request.path)
        // Gateway probes precede authentication. Broadcast hosts only support the legacy probes.
        if route == ("GET", "/probe/ping") {
            return reply(peer, "200 OK", ["ok": true])
        }
        if !viewOnly, route == ("GET", "/probe/download") {
            let requested = request.query["bytes"].flatMap(UInt.init) ?? 2 * 1024 * 1024
            let count = Int(min(4 * 1024 * 1024, max(256 * 1024, requested)))
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
            send(Data(head.utf8), to: peer) { [weak self, weak peer] in
                if let peer { self?.sendProbe(to: peer, remaining: count) }
            }
            return
        }
        if route == ("POST", "/probe/burst") {
            let elapsed = max(0.001, ProcessInfo.processInfo.systemUptime - peer.started)
            return reply(peer, "200 OK", [
                "ok": true, "bytes": request.bodyLength, "elapsed_ms": elapsed * 1000,
                "throughput_mbps": Double(request.bodyLength) * 8 / elapsed / 1_000_000
            ])
        }
        if request.method == "POST", request.path.hasPrefix("/lan/request") {
            #if os(macOS)
            guard !viewOnly, let source = peer.route?.remote, lan.discoverable else {
                return reply(peer, "403 Forbidden", ["ok": false, "error": "对方未开启局域网发现"])
            }
            guard stream == nil else {
                return reply(peer, "409 Conflict", ["ok": false, "error": "对方正在共享桌面"])
            }
            do {
                let result = try lan.request(path: request.path,
                                             body: Data(peer.socket.buffer.prefix(request.bodyLength)), source: source)
                return reply(peer, result.status, body: Data(result.body.utf8))
            } catch {
                return reply(peer, "400 Bad Request", ["ok": false, "error": "无效的局域网请求"])
            }
            #else
            return reply(peer, "403 Forbidden")
            #endif
        }
        guard let key = request.headers["x-freedesk-secret"],
              authorized(key, for: peer) || matchesStream(key, from: peer) else {
            return reply(peer, "403 Forbidden")
        }
        switch route {
        case ("GET", "/host/capabilities"):
            var caps: [String: Any] = [
                "allow_remote": stream == nil, "hostname": lan.hostname.isEmpty ? hostname : lan.hostname,
                "native_stream_online": true,
                "stream_port": Port.stream.rawValue, "encoder_hint": "VideoToolbox",
                "recommended_app": "Desktop", "used_virtual_display": false
            ]
            if !lan.deviceID.isEmpty { caps["device_id"] = lan.deviceID }
            if let tag = lan.pairingTag { caps["pairing_code_tag"] = tag }
            if viewOnly { caps["view_only"] = true }
            reply(peer, "200 OK", caps)
        case ("POST", "/host/disconnect"):
            guard stream == nil || matchesStream(key, from: peer) else { return reply(peer, "403 Forbidden") }
            disconnect()
            reply(peer, "200 OK", ["ok": true])
        case ("POST", "/host/session-start"):
            // A notification does not authorize capture. Only a verified upgrade can do so.
            reply(peer, "200 OK", ["ok": true])
        default:
            reply(peer, "404 Not Found")
        }
    }

    // Keep at most one chunk pending per connection, including for slow or stalled readers.
    private static let probeChunk = Data(repeating: 0x5a, count: 64 * 1024)

    private func sendProbe(to peer: Peer, remaining: Int) {
        let chunk = Self.probeChunk.prefix(remaining)
        let last = remaining == chunk.count
        send(chunk, to: peer, final: last) { [weak self, weak peer] in
            guard let self, let peer else { return }
            if last {
                // Let TCP flush the final partial chunk before closing the gateway connection.
                self.peers.removeValue(forKey: ObjectIdentifier(peer))
                peer.connection.cancel()
            } else {
                self.sendProbe(to: peer, remaining: remaining - chunk.count)
            }
        }
    }

    private func reply(_ peer: Peer, _ status: String, _ json: [String: Any] = ["ok": false]) {
        guard let body = try? JSONSerialization.data(withJSONObject: json) else { return close(peer) }
        reply(peer, status, body: body)
    }

    private func reply(_ peer: Peer, _ status: String, body: Data) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        send(Data(head.utf8) + body, to: peer) { [weak self, weak peer] in
            if let peer { self?.close(peer) }
        }
    }

    private func handleFrames(_ peer: Peer) throws {
        while upgraded(peer), let frame = try peer.socket.next() {
            #if os(macOS)
            if let channel = peer.clipboard, frame.opcode == 1 || frame.opcode == 2 {
                channel.receive(frame.opcode, frame.payload)
                continue
            }
            #endif
            // Keep RFC 6455 ping/close on each socket. Application commands and
            // input belong to exactly one socket, including during negotiation.
            if frame.opcode == 1 || frame.opcode == 2, peer !== (control ?? stream) { continue }
            switch frame.opcode {
            case 1:
                if let command = HostCommand.decode(frame.payload, viewOnly: peer.viewOnly, localCursor: peer.localCursor) {
                    onCommand?(command)
                }
            #if os(macOS)
            case 2:
                if !peer.viewOnly { onInput?(frame.payload) }
            #endif
            case 8:
                close(peer)
            case 9:
                send(frame.payload, to: peer, opcode: 10)
            default: break
            }
        }
    }

    func sendJSON(_ message: [String: Any], completion: (@MainActor @Sendable () -> Void)? = nil) {
        guard let stream else { return }
        var payload = message
        let type = message["type"] as? String
        if type == "hello" { payload["control_token"] = stream.controlToken }
        if stream.viewOnly, type == "hello" {
            payload["view_only"] = true
            payload["clipboard_enabled"] = false
            payload["supports_terminal"] = false
            payload["supports_privacy_screen"] = false
            payload["supports_text_input"] = false
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let target = type == "hello" || type == "error" ? stream : (control ?? stream)
        send(data, to: target, opcode: 1, completion: completion)
    }

    func sendVideo(_ data: Data, completion: @escaping @MainActor @Sendable () -> Void) {
        guard let stream else { return }
        send(data, to: stream, opcode: 2, completion: completion)
    }

    private func send(_ data: Data, to peer: Peer, opcode: UInt8? = nil, final: Bool = false,
                      completion: (@MainActor @Sendable () -> Void)? = nil) {
        // Reserve capacity before enqueueing work so a slow send cannot grow the queue.
        let length = data.count + (opcode == nil ? 0 : HostWebSocket.headerSize(data.count))
        let limit = (viewOnly ? 4 : 32) * 1024 * 1024
        guard peer.pendingSends < 32, peer.pendingBytes + length <= limit else { return close(peer) }
        peer.pendingSends += 1
        peer.pendingBytes += length
        peer.queue.async { [weak self, weak peer, connection = peer.connection] in
            let content = opcode.map { HostWebSocket.encode(opcode: $0, payload: data) } ?? data
            connection.send(content: content, contentContext: final ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { [weak self, weak peer] error in
                DispatchQueue.main.async { [weak self, weak peer] in
                    guard let self, let peer, self.peers[ObjectIdentifier(peer)] != nil else { return }
                    peer.pendingSends -= 1
                    peer.pendingBytes -= length
                    if error != nil { self.close(peer) } else { completion?() }
                }
            })
        }
    }
}
