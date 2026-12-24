import AVFoundation
import AppKit
import Network

/// Runs the Apple host and viewer on loopback. No screen capture, physical
/// keyboard events, API account, or user pasteboard are used.
@main
struct StreamingTests {
    @MainActor static func main() async throws {
        try await heartbeatDuringRendering()
        try await hostPointerMotion()
        let secret = "test+authentication&key="
        let hostBoard = NSPasteboard.withUniqueName()
        let viewerBoard = NSPasteboard.withUniqueName()
        defer { hostBoard.releaseGlobally(); viewerBoard.releaseGlobally() }
        let server = try HostServer(address: "127.0.0.1", secret: secret, hostname: "测试 Mac", pasteboard: hostBoard)
        try await server.start()
        defer { server.stop() }

        let plan: StreamPlan = try await Core.call("prepare", [
            "port": server.gatewayPort, "secret": secret, "quality": "balanced", "direct": true
        ])
        precondition(plan.tier.height == 1080 && plan.streamPort == 48191)

        let url = try plan.viewerURL(localPort: server.streamPort, secret: secret,
                                     name: "桌面 + 1", quality: .balanced, hevc: false)
        let viewer = ViewerSession(url: url, clipboard: ViewerClipboard(board: viewerBoard))
        viewer.layer.frame = CGRect(x: 0, y: 0, width: 640, height: 360)
        defer { viewer.stop() }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, nil, &buffer)
        precondition(status == noErr)
        let encoder = try HostEncoder(width: 640, height: 360, fps: 60, bitrate: 3000, hevc: false)
        let video: HostEncodedFrame = try await withCheckedThrowingContinuation { result in
            encoder.encode(buffer!, timestamp: 100, force: true) { result.resume(with: $0) }
        }
        for mode in [ControlMode.separate, .legacy, .rejected] {
            try await controlRouting(mode, board: viewerBoard, video: video)
        }

        var received: [Data] = []
        var firstAck: UInt64?
        server.onInput = { received.append($0) }
        server.onCommand = { command in
            if command.type == "video_ack" { firstAck = command.ts_us }
        }
        server.onConnect = { [weak server] name, options in
            precondition(name == "桌面 + 1")
            precondition(options.bitrate == 3000 && !options.hevc)
            server?.sendJSON(["type":"hello", "codec_family":"H.264", "codec":video.codec!,
                              "src_width":1920, "src_height":1080, "width":640, "height":360,
                              "fps":60, "bitrate_kbps":3000, "encoder":"VideoToolbox",
                              "supports_text_input":true, "video_ack":true])
            server?.sendVideo(video.packet) {}
        }
        viewer.connect()
        for _ in 0..<100 where viewer.videoSize == .zero || !viewer.clipboard.active || !viewer.canControl || firstAck == nil {
            try await Task.sleep(for: .milliseconds(40))
        }
        precondition(firstAck == 100, "The Apple host must receive the processed frame timestamp")
        precondition(viewer.videoSize == CGSize(width: 640, height: 360))
        precondition(viewer.sourceSize == CGSize(width: 1920, height: 1080))
        precondition(viewer.clipboard.active, "hello did not start clipboard sync")
        precondition(viewer.hasSeparateControl && viewer.canControl, "Expected the Apple host to bind /control")
        server.onCommand = { [weak server] command in
            guard command.type == "query_pointer_position", let id = command.id else { return }
            let area = CGRect(x: -960, y: 40, width: 960, height: 540)
            server?.sendJSON(HostCapture.pointerPosition(id: id, cursor: CGPoint(x: -240, y: 175), in: area))
        }
        viewer.requestPointerPosition()
        for _ in 0..<100 where viewer.position.x != 0.75 {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(viewer.position == CGPoint(x: 0.75, y: 0.25) && received.isEmpty,
                     "Sampling the host cursor must not send any input")
        viewer.typeText("中文🪁 a\r\nB")
        viewer.chord([8])
        for _ in 0..<100 where received.count < 6 {
            try await Task.sleep(for: .milliseconds(30))
        }
        precondition(received == [
            Data([0x16]) + Data("中文🪁 a".utf8),
            Data([0x13, 13, 0, 1, 0]), Data([0x13, 13, 0, 0, 0]),
            Data([0x16, 66]),
            Data([0x13, 8, 0, 1, 0]), Data([0x13, 8, 0, 0, 0])
        ], "Committed text and editing keys must arrive in order")
        let location = CGPoint(x: 0.75, y: 0.25)
        let down = Data([0x11, 0, 1, 0, 0, 64, 63, 0, 0, 128, 62])
        let up = Data([0x11, 0, 0, 0, 0, 64, 63, 0, 0, 128, 62])
        for count in [1, 2] {
            viewer.setKeyboard(false)
            received.removeAll()
            var queries = 0
            server.onCommand = { [weak server] command in
                guard command.type == "query_text_focus", let id = command.id else { return }
                queries += 1
                precondition(received == (count == 1 ? [down, up] : [down, up, down, up]),
                             "Finish the entire click at one position before checking keyboard focus")
                server?.sendJSON(["type": "text_focus", "id": id, "editable": true])
            }
            viewer.click(0, at: location, count: count)
            for _ in 0..<100 where !viewer.keyboardVisible {
                try await Task.sleep(for: .milliseconds(20))
            }
            precondition(viewer.keyboardVisible && queries == 1)
        }
        // A burst of controls must not lose releases or leave the host pointer one sample behind.
        received.removeAll()
        var pongs: [UInt64] = []
        server.onCommand = { command in
            if command.type == "pong", let stamp = command.ts_ms { pongs.append(stamp) }
        }
        for index in 0..<128 {
            viewer.move(location, force: true)
            viewer.scroll(x: 0, y: 120)
            viewer.click(0, at: location)
            viewer.chord([8])
            if index.isMultiple(of: 32) {
                server.sendVideo(video.packet) {}
                server.sendJSON(["type":"ping", "ts_ms":index])
            }
        }
        for _ in 0..<150 where received.count < 128 * 6 || pongs.count < 4 {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(viewer.connected && pongs == [0, 32, 64, 96])
        let sequence = [ViewerInput.move(to: location), ViewerInput.wheel(x: 0, y: 120), down, up,
                        Data([0x13, 8, 0, 1, 0]), Data([0x13, 8, 0, 0, 0])]
        precondition(received == Array(repeating: sequence, count: 128).flatMap { $0 })
        received.removeAll()
        // Several committed edits can be sent before the main actor processes any send completions.
        let chunk = String(repeating: "a", count: ViewerInput.textPayloadLimit)
        let edit = String(repeating: chunk, count: 16)
        for _ in 0..<8 { viewer.typeText(edit) }
        precondition(viewer.canControl, "A burst of valid edits closed the control socket")
        for _ in 0..<100 where received.count < 128 { try await Task.sleep(for: .milliseconds(20)) }
        precondition(received == Array(repeating: Data([0x16]) + Data(chunk.utf8), count: 128))
        received.removeAll()
        viewer.move(.zero, force: true)
        for x in 1...64 { viewer.move(CGPoint(x: CGFloat(x) / 64, y: 0.5)) }
        let last = ViewerInput.move(to: CGPoint(x: 1, y: 0.5))
        for _ in 0..<50 where received.last != last { try await Task.sleep(for: .milliseconds(10)) }
        precondition(received.last == last && received.count < 64, "Coalescing must deliver the final pointer position")
        server.disconnect()
        for _ in 0..<100 where viewer.connected {
            try await Task.sleep(for: .milliseconds(30))
        }
        precondition(!viewer.connected && !viewer.keyboardVisible && !viewer.hasSeparateControl)
        // The app supplies an endpoint resolver only for eligible account sessions.
        // Stand in for rediscovery with a separate loopback connection.
        var probes = 0
        let recovering = ViewerSession(url: url, clipboard: ViewerClipboard(board: viewerBoard)) {
            probes += 1
            if probes == 1 { throw URLError(.timedOut) }
            return url
        }
        defer { recovering.stop() }
        recovering.connect()
        for _ in 0..<100 where recovering.videoSize == .zero || !recovering.canControl {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(recovering.canControl && recovering.hasSeparateControl && recovering.videoSize != .zero)
        recovering.key(ViewerKey(vk: 65), down: true)
        for _ in 0..<100 where received.last?.first != 0x13 { try await Task.sleep(for: .milliseconds(10)) }
        received.removeAll()
        server.disconnect()
        for _ in 0..<250 where probes < 2 || recovering.videoSize == .zero || !recovering.canControl {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(probes == 2 && recovering.canControl && recovering.hasSeparateControl &&
                     recovering.videoSize != .zero && !recovering.hasHeldKeys && received.isEmpty,
                     "Recover the verified stream without replaying input")
        server.disconnect()
        for _ in 0..<100 where recovering.connected { try await Task.sleep(for: .milliseconds(20)) }
        precondition(recovering.failure != nil, "A rapidly failing connection must not retry forever")
        recovering.stop()
        let cancelled = ViewerSession(url: url, clipboard: ViewerClipboard(board: viewerBoard)) {
            preconditionFailure("Explicit stop must cancel pending rediscovery")
        }
        cancelled.connect()
        for _ in 0..<100 where cancelled.videoSize == .zero || !cancelled.canControl {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(cancelled.canControl && cancelled.hasSeparateControl && cancelled.videoSize != .zero)
        server.disconnect()
        for _ in 0..<100 where cancelled.connected { try await Task.sleep(for: .milliseconds(20)) }
        precondition(!cancelled.connected && cancelled.failure == nil)
        cancelled.stop()
        try await Task.sleep(for: .milliseconds(600))
        precondition(!cancelled.connected && cancelled.failure == nil)
        try await screenShare(video: video, board: viewerBoard)
        print("Streaming tests passed")
    }

    // Simulate a local-cursor LAN session over loopback with a static desktop.
    @MainActor private static func hostPointerMotion() async throws {
        let server = try HostServer(address: "127.0.0.1", secret: "test", hostname: "Mac")
        try await server.start()
        defer { server.stop() }
        let url = URL(string: "ws://127.0.0.1:\(server.streamPort)/stream?secret=test")!
        let viewer = ViewerSession(url: url)
        defer { viewer.stop() }
        let area = CGRect(x: -1000, y: 100, width: 1000, height: 500)
        var cursor = CGPoint(x: -900, y: 225)
        let updates = HostPointerUpdates()
        defer { updates.stop() }
        var samples = [CGPoint]()
        var queries = 0
        var inputs = [Data]()
        server.onInput = { inputs.append($0) }
        server.onConnect = { [weak server] _, _ in
            server?.sendJSON(["type": "hello", "platform": "macos", "clipboard_enabled": false,
                              "local_cursor": true, "cursor_in_video": false])
        }
        server.onCommand = { [weak server] command in
            guard let server, command.type == "query_pointer_position" else { return }
            queries += 1
            updates.query(command, canFollow: true, server: server) { (cursor, area) }
        }
        viewer.onPointerChanged = { [weak viewer] in
            if let viewer, viewer.showsLocalPointer { samples.append(viewer.position) }
        }
        viewer.connect()
        for _ in 0..<100 where samples.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        precondition(viewer.hasSeparateControl && samples == [CGPoint(x: 0.1, y: 0.25)])
        for x in [200, 400, 800] {
            cursor.x = CGFloat(x - 1000)
            let expected = CGPoint(x: CGFloat(x) / 1000, y: 0.25)
            for _ in 0..<40 where samples.last != expected { try await Task.sleep(for: .milliseconds(10)) }
            precondition(samples.last == expected, "Mac movement must reach the viewer between telemetry ticks")
        }
        try await Task.sleep(for: .milliseconds(80))
        precondition(queries == 1 && samples.count == 4 && inputs.isEmpty,
                     "Only send changed coordinates, without polling or echoing input")
        viewer.button(0, down: true, at: .zero)
        cursor.x = -500
        try await Task.sleep(for: .milliseconds(200))
        precondition(viewer.position == .zero && queries == 1, "Host samples must not interrupt a local drag")
        viewer.button(0, down: false, at: .zero)
        for _ in 0..<50 where viewer.position.x != 0.5 { try await Task.sleep(for: .milliseconds(10)) }
        precondition(viewer.position.x == 0.5 && queries == 2, "Resume following after release, even on a still desktop")
    }

    private static func socketListener() throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        return try NWListener(using: parameters)
    }

    private static func send(_ text: String, to peer: NWConnection) {
        send(Data(text.utf8), to: peer, opcode: .text)
    }

    private static func send(_ data: Data, to peer: NWConnection, opcode: NWProtocolWebSocket.Opcode = .binary) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "test", metadata: [metadata])
        peer.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    // Disable clipboard so a second WebSocket can only be the negotiated control channel.
    private enum ControlMode { case separate, legacy, rejected }

    @MainActor private static func controlRouting(_ mode: ControlMode, board: NSPasteboard, video: HostEncodedFrame) async throws {
        let offered = mode != .legacy, split = mode == .separate
        let listener = try socketListener()
        var peers = [NWConnection]()
        listener.newConnectionHandler = { peer in
            DispatchQueue.main.async {
                peer.start(queue: .main)
                peers.append(peer)
            }
        }
        listener.start(queue: .main)
        defer { listener.cancel(); peers.forEach { $0.cancel() } }
        for _ in 0..<100 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let url = URL(string: "ws://127.0.0.1:\(listener.port!.rawValue)/stream?secret=test")!
        let viewer = ViewerSession(url: url, clipboard: ViewerClipboard(board: board))
        defer { viewer.stop() }
        viewer.connect()
        for _ in 0..<100 where peers.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        precondition(peers.count == 1, "Expected a stream connection")
        var hello: [String: Any] = ["type": "hello", "clipboard_enabled": false]
        if offered {
            hello["control_token"] = UUID().uuidString
            hello["codec_family"] = "HEVC"
            hello["video_ack"] = true
        }
        func sendHello(width: Int) throws {
            hello["src_width"] = width
            hello["src_height"] = 360
            send(String(decoding: try JSONSerialization.data(withJSONObject: hello), as: UTF8.self), to: peers[0])
        }
        func truncatedFrame(_ stamp: UInt64, key: Bool) -> Data {
            var packet = video.packet.prefix(15)
            packet[1] = key ? 1 : 0
            withUnsafeBytes(of: stamp.littleEndian) { packet.replaceSubrange(6..<14, with: $0) }
            return packet
        }
        try sendHello(width: 640)
        for _ in 0..<100 where offered ? peers.count < 2 : !viewer.canControl {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(peers.count == (offered ? 2 : 1), "An advertised token must open a separate control connection")
        let control = peers[split ? 1 : 0]
        var packets = [Data]()
        var pong: UInt64?
        var queried = false
        var settings = [String]()
        var acknowledgements = [UInt64]()
        var streamClosed = false
        func observe(_ peer: NWConnection) {
            peer.receiveMessage { data, context, _, error in
                DispatchQueue.main.async {
                    let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                        as? NWProtocolWebSocket.Metadata
                    guard let data, error == nil, metadata?.opcode != .close else {
                        if peer === peers[0] { streamClosed = true }
                        return
                    }
                    switch metadata?.opcode {
                    case .binary:
                        precondition(peer === control, "Input leaked onto the video socket")
                        packets.append(data)
                    case .text:
                        if let command = HostCommand.decode(data, viewOnly: false) {
                            precondition(peer === control, "Command leaked onto the video socket")
                            if command.type == "pong" { pong = command.ts_ms }
                            if command.type == "query_pointer_position" { queried = true }
                            if command.type == "config" || command.type == "fallback_h264" { settings.append(command.type) }
                            if command.type == "video_ack" {
                                guard let stamp = command.ts_us else { preconditionFailure("Missing video timestamp") }
                                if stamp == 100 { precondition(viewer.videoSize != .zero, "ACK sent before enqueue") }
                                acknowledgements.append(stamp)
                            }
                        }
                    default: return
                    }
                    observe(peer)
                }
            }
        }
        peers.forEach(observe)
        if offered {
            precondition(!viewer.canControl && !viewer.hasSeparateControl, "Input must wait for control_ready")
            viewer.key(ViewerKey(vk: 66), down: true)
            viewer.config.quality = .high
            viewer.config.quality = .smooth
            // A corrupt keyframe and a skipped delta arrive before the control route is known.
            send(truncatedFrame(98, key: true), to: peers[0])
            send(truncatedFrame(99, key: false), to: peers[0])
            try sendHello(width: 800)
            for _ in 0..<100 where viewer.sourceSize.width != 800 { try await Task.sleep(for: .milliseconds(10)) }
            precondition(viewer.sourceSize.width == 800 && acknowledgements.isEmpty)
            if split { send(#"{"type":"control_ready"}"#, to: control) }
            else { peers[1].forceCancel() }
        }
        for _ in 0..<100 where !viewer.canControl { try await Task.sleep(for: .milliseconds(20)) }
        precondition(viewer.canControl && viewer.hasSeparateControl == split)
        viewer.key(ViewerKey(vk: 65), down: true)
        viewer.requestPointerPosition()
        send(#"{"type":"ping","ts_ms":4321}"#, to: control)
        for _ in 0..<100 where packets.isEmpty || !queried || pong == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(packets == [Data([0x13, 65, 0, 1, 0])] && queried && pong == 4321 && viewer.hasHeldKeys)
        if offered {
            precondition(settings == ["config", "fallback_h264"], "Keep the latest settings and codec fallback through binding")
            precondition(acknowledgements == [99], "Flush the cumulative video ACK when the command route becomes ready")
        }
        hello["codec_family"] = "H.264"
        try sendHello(width: 640)
        send(video.packet, to: peers[0])
        // Both a decode failure and a discarded delta must release the host's in-flight slots.
        let stamp = UInt64(UInt32.max) + 1
        send(truncatedFrame(stamp, key: true), to: peers[0])
        send(truncatedFrame(stamp + 1, key: false), to: peers[0])
        // A later hello can withdraw support. Use the next size change and input
        // as ordering barriers on the stream and control sockets, respectively.
        hello["video_ack"] = nil
        try sendHello(width: 960)
        send(truncatedFrame(stamp + 2, key: false), to: peers[0])
        try sendHello(width: 1280)
        for _ in 0..<100 where viewer.sourceSize.width != 1280 { try await Task.sleep(for: .milliseconds(10)) }
        precondition(viewer.sourceSize.width == 1280 && viewer.videoSize == CGSize(width: 640, height: 360))
        viewer.move(.zero, force: true)
        for _ in 0..<100 where packets.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        precondition(packets.count == 2 && acknowledgements == (offered ? [99, 100, stamp, stamp + 1] : []),
                     "Acknowledge processed and discarded frames in wire order only after negotiation")
        control.forceCancel()
        for _ in 0..<100 where viewer.connected || (split && !streamClosed) {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(!split || streamClosed, "The video connection must close when the bound control socket is lost")
        precondition(!viewer.connected && !viewer.hasSeparateControl && !viewer.hasHeldKeys && viewer.failure != nil,
                     "Losing the control socket must stop the session and release input")
    }

    @MainActor private static func heartbeatDuringRendering() async throws {
        // Keep the test host off the UI queue. The ping is sent only after the frame handler starts.
        let listener = try socketListener()
        let queue = DispatchQueue(label: "StreamingTests.heartbeat")
        let rendering = DispatchSemaphore(value: 0), replied = DispatchSemaphore(value: 0)
        listener.newConnectionHandler = { peer in
            peer.start(queue: queue)
            send(#"{"type":"hello"}"#, to: peer)
            peer.receiveMessage { bytes, _, _, _ in
                if let bytes, let command = HostCommand.decode(bytes, viewOnly: false),
                   command.type == "pong", command.ts_ms == 1234 { replied.signal() }
                peer.cancel()
            }
            DispatchQueue.global().async {
                guard rendering.wait(timeout: .now() + 3) == .success else { peer.cancel(); return }
                send(#"{"type":"ping","ts_ms":1234}"#, to: peer)
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        for _ in 0..<100 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let url = URL(string: "ws://127.0.0.1:\(listener.port!.rawValue)/stream?secret=test")!
        let channel = ViewerSocket(ViewerEndpoint(url)!, .stream)!
        defer { channel.close() }
        var handled = false
        channel.open { _ in
            rendering.signal()
            precondition(replied.wait(timeout: .now() + 1) == .success, "Heartbeat stalled behind UI work")
            handled = true
        } disconnected: {}
        for _ in 0..<150 where !handled { try await Task.sleep(for: .milliseconds(20)) }
        precondition(handled)
    }

    @MainActor private static func screenShare(video: HostEncodedFrame, board: NSPasteboard) async throws {
        let server = try HostServer(address: "127.0.0.1", secret: "pair-key", hostname: "iPhone", viewOnly: true)
        try await server.start()
        defer { server.stop() }
        server.configureLAN(deviceID: "phone", addresses: [], pairingTag: nil, discoverable: true, hostname: "iPhone")
        precondition(!server.lan.discoverable, "screen sharing must not offer LAN control requests")
        server.configureLAN(deviceID: "phone", addresses: [], pairingTag: "pair-tag", discoverable: false, hostname: "iPhone")

        var commands = [String]()
        server.onInput = { _ in preconditionFailure("screen sharing forwarded input") }
        server.onCommand = { command in
            precondition(command.pointer_locked == nil)
            commands.append(command.type)
        }
        server.onConnect = { [weak server] _, options in
            precondition(options.viewOnly && server?.clipboardAllowed == false)
            server?.sendJSON(["type": "hello", "codec_family": "H.264", "codec": video.codec!,
                              "src_width": 640, "src_height": 360])
            server?.sendVideo(video.packet) {}
        }

        // Bypass the viewer UI and explicitly ask for control with a valid pairing credential.
        let base = "ws://127.0.0.1:\(server.streamPort)"
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let probe = URL(string: "http://127.0.0.1:\(server.gatewayPort)/probe/download")!
        let (_, response) = try await session.data(from: probe)
        precondition((response as? HTTPURLResponse)?.statusCode == 403, "broadcast exposed an unauthenticated download")
        let raw = session.webSocketTask(with: URL(string: base + "/stream?secret=pair-key&view_only=0")!)
        raw.resume()
        guard case .string(let hello) = try await raw.receive(),
              let info = try JSONSerialization.jsonObject(with: Data(hello.utf8)) as? [String: Any],
              info["view_only"] as? Bool == true, info["clipboard_enabled"] as? Bool == false, info["control_token"] == nil,
              case .data(let frame) = try await raw.receive(), frame == video.packet else {
            preconditionFailure("expected read-only hello and video")
        }
        let clipboard = session.webSocketTask(with: URL(string: base + "/clipboard?secret=pair-key")!)
        clipboard.resume()
        do {
            _ = try await clipboard.receive()
            preconditionFailure("screen sharing exposed the clipboard")
        } catch {}
        try await raw.send(.data(Data([0x13, 65, 0, 1, 0])))
        try await raw.send(.string(#"{"type":"set_privacy_screen","enabled":true}"#))
        try await raw.send(.string(#"{"type":"query_text_focus","id":1}"#))
        try await raw.send(.string(#"{"type":"unknown_command"}"#))
        try await raw.send(.string(#"{"type":"config","max_width":720,"pointer_locked":true}"#))
        try await raw.send(.string(#"{"type":"client_stats","decode_queue":1}"#))
        try await raw.send(.string(#"{"type":"request_keyframe"}"#))
        for _ in 0..<100 where commands.last != "request_keyframe" {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(commands == ["config", "client_stats", "request_keyframe"])
        server.disconnect()

        // Pairing does not include the platform in the URL. The host's hello must restrict the viewer.
        let viewer = ViewerSession(url: URL(string: base + "/stream?secret=pair-key")!,
                                   clipboard: ViewerClipboard(board: board))
        defer { viewer.stop() }
        viewer.connect()
        for _ in 0..<100 where viewer.videoSize == .zero { try await Task.sleep(for: .milliseconds(40)) }
        precondition(viewer.videoSize == CGSize(width: 640, height: 360))
        precondition(viewer.viewOnly && !viewer.canControl && !viewer.hasSeparateControl && !viewer.clipboard.waiting)

        let ips: [String] = try Core.local("lan_ips", [:])
        for address in ips + ["127.0.0.1", "10.144.1.1", "8.8.8.8"] {
            let peer: Bool = try Core.local("lan_peer", ["ip": address])
            precondition(!peer, "accepted a local, virtual or public address")
        }
    }
}
