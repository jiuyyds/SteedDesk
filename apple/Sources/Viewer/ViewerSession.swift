import AVFoundation
import SwiftUI

// AVFoundation exposes readiness rather than a queue length. Bound the number
// of consecutive submissions under pressure, independent of the stats timer.
struct ViewerRenderPressure {
    private var stalled = 0
    private var peak = 0

    mutating func canEnqueue(ready: Bool) -> Bool {
        stalled = ready ? 0 : stalled + 1
        // Ignore isolated stalls, but retain a burst across a renderer flush.
        if stalled > 1 { peak = max(peak, stalled) }
        return stalled <= 3
    }

    mutating func flushed() { stalled = 0 }

    mutating func report(ready: Bool) -> Int {
        if ready { stalled = 0 }
        defer { peak = 0 }
        return max(peak, stalled)
    }
}

@MainActor
final class ViewerSession: ObservableObject {
    typealias RefreshEndpoint = @MainActor () async throws -> URL?
    private(set) var endpoint: ViewerEndpoint?
    let layer = AVSampleBufferDisplayLayer()
    let clipboard: ViewerClipboard
    var viewOnly: Bool { endpoint?.viewOnly == true }
    var canControl: Bool { commandsReady && !viewOnly }
    @Published private(set) var hasSeparateControl = false
    @Published private(set) var failure: String?
    @Published private(set) var connected = false
    @Published private(set) var keyboardVisible = false
    @Published private(set) var videoSize = CGSize.zero
    @Published private(set) var sourceSize = CGSize.zero
    @Published private(set) var privacy = false
    @Published private(set) var features: ViewerFeatures
    @Published private(set) var fps = 0
    @Published private(set) var kbps = 0
    @Published private(set) var hostFPS: Int?
    @Published private(set) var targetKbps: Int?
    @Published private(set) var encodePeakMS: Int?
    @Published private(set) var videoAckPeakMS: Int?
    @Published private(set) var incomingFPS = 0
    @Published private(set) var incomingKbps = 0
    @Published private(set) var rtt: Double?
    @Published private(set) var codec = ""
    @Published private(set) var encoder = ""
    @Published var notice: String?
    @Published var snapshot: ViewerSnapshot?
    @Published private(set) var captureID: UUID?
    private var decodingSnapshot = false
    @Published var config: ViewerConfig {
        didSet {
            guard stream != nil else { return }
            configPending = true
            flushVideoCommands()
        }
    }

    private enum FrameRequest: String { case keyframe = "request_keyframe", fallback = "fallback_h264" }
    private var configPending = false
    private var frameRequest: FrameRequest?
    private var videoAckEnabled = false
    private var pendingVideoAck: UInt64?
    private var stream: ViewerSocket?
    private var control: ViewerSocket?
    // Keep all commands on one ordered socket. Input stays disabled during the
    // handshake, so a key down and its release can never straddle the switch.
    private var commandsReady: Bool { connected && (control == nil || hasSeparateControl) }
    private var commandSocket: ViewerSocket? { commandsReady ? (control ?? stream) : nil }
    private var timer: Task<Void, Never>?
    private let refreshEndpoint: RefreshEndpoint?
    private var lastRetry = -Double.infinity
    private lazy var video = ViewerVideoProcessor(hevc: false, layer: layer)
    private var awaitingKeyframe = true
    private var fallbackSent = false
    private var lastKeyRequest = 0.0
    private var frames = 0
    private var incomingFrames = 0
    private var incomingBytes = 0
    private var pressure = ViewerRenderPressure()
    private var keyboard = ViewerKeyboard()
    private var focusID: UInt32 = 0
    private var pendingFocus: (id: UInt32, deadline: CFTimeInterval)?
    private var buttons = Set<UInt8>()
    #if os(iOS)
    var onInputReleased: (() -> Void)?
    #endif
    private var pointerQueryID: UInt32 = 0
    private var pointerQuery: (id: UInt32, following: Bool)?
    private var resumePointer: Task<Void, Never>?
    private var supportsCursorSync = false
    private var cursorInVideo = true
    private var pointerKnown = false
    private var tracksPointer: Bool { supportsCursorSync && !cursorInVideo }
    private var canQueryPointer: Bool { commandsReady && (!viewOnly || tracksPointer) }
    var showsLocalPointer: Bool { commandsReady && !cursorInVideo && pointerKnown }
    var onPointerChanged: (() -> Void)?
    private(set) var position = CGPoint(x: 0.5, y: 0.5) {
        didSet {
            guard !cursorInVideo else { return }
            pointerKnown = true
            onPointerChanged?()
        }
    }
    private var lastMove = 0.0
    private var pendingMove: Task<Void, Never>?
    private var orientation = CGImagePropertyOrientation.up
    private var viewport = CGRect.zero

    private var renderer: any ViewerRenderer {
        if #available(iOS 17, macOS 14, *) { return layer.sampleBufferRenderer }
        return layer
    }

    var decodeFailures: NotificationCenter.Publisher {
        let renderer = self.renderer
        return NotificationCenter.default.publisher(for: renderer.decodeFailureNotification, object: renderer)
    }

    var displaySize: CGSize {
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored:
            return CGSize(width: videoSize.height, height: videoSize.width)
        default: return videoSize
        }
    }

    // The phone sends native pixel order with the display orientation in hello.
    // Rotate the display layer instead of allocating a second full-sized frame.
    func layoutVideo(in rect: CGRect) {
        viewport = rect
        let transform: CGAffineTransform
        switch orientation {
        case .upMirrored: transform = CGAffineTransform(scaleX: -1, y: 1)
        case .down: transform = CGAffineTransform(scaleX: -1, y: -1)
        case .downMirrored: transform = CGAffineTransform(scaleX: 1, y: -1)
        case .leftMirrored: transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .right: transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
        case .rightMirrored: transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 0, ty: 0)
        case .left: transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
        default: transform = .identity
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.bounds = CGRect(origin: .zero, size: rect.applying(transform).size)
        layer.position = CGPoint(x: rect.midX, y: rect.midY)
        layer.setAffineTransform(transform)
        CATransaction.commit()
    }

    init(url: URL, clipboard: ViewerClipboard? = nil, refreshEndpoint: RefreshEndpoint? = nil) {
        self.refreshEndpoint = refreshEndpoint
        self.clipboard = clipboard ?? ViewerClipboard()
        endpoint = ViewerEndpoint(url)
        features = ViewerFeatures([:], viewOnly: endpoint?.viewOnly == true)
        rtt = endpoint?.measuredRTT
        config = ViewerConfig(url)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    func connect() {
        guard stream == nil else { return }
        guard let endpoint, let channel = ViewerSocket(endpoint, .stream) else {
            failure = "串流地址无效，请重新连接"
            return
        }
        failure = nil
        config = ViewerConfig(endpoint.url(.stream))
        stream = channel
        channel.open { [weak self] message in
            switch message {
            case .string(let text): self?.receiveControl(text)
            case .data(let data): await self?.frame(data)
            @unknown default: break
            }
        } disconnected: { [weak self] in
            self?.connectionLost()
        }
        timer = Task { [weak self] in
            var ticks = 0
            var lastSample = CACurrentMediaTime()
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                ticks += 1
                guard let self else { return }
                if self.videoSize == .zero, ticks >= 20 {
                    self.stop("未能收到画面，请确认远端已授权屏幕录制并允许连接")
                    return
                }
                let now = CACurrentMediaTime()
                let elapsed = max(0.001, now - lastSample)
                lastSample = now
                guard self.connected else { continue }
                self.fps = Int((Double(self.frames) / elapsed).rounded())
                self.incomingFPS = Int((Double(self.incomingFrames) / elapsed).rounded())
                self.incomingKbps = Int((Double(self.incomingBytes) * 0.008 / elapsed).rounded())
                self.frames = 0
                self.incomingFrames = 0
                self.incomingBytes = 0
                // Older hosts answer once and ignore the request to follow movement.
                if self.tracksPointer && self.pointerQuery?.following != true
                    && now - self.lastMove > 0.6 {
                    self.requestPointerPosition()
                }
                if let socket = self.commandSocket {
                    let queue = self.pressure.report(ready: self.renderer.isReadyForMoreMediaData)
                    socket.send(["type": "client_stats", "decode_queue": queue, "recv_fps": self.fps])
                }
                if self.renderer.status == .failed {
                    self.recover(decodeError: true)
                } else if self.awaitingKeyframe {
                    self.requestKeyframe()
                }
            }
        }
    }

    private func openControl(_ token: UUID) {
        guard let endpoint, stream != nil, let channel = ViewerSocket(endpoint, .control(token)) else { return }
        control = channel
        channel.open { [weak self] message in
            if case .string(let text) = message { self?.receiveControl(text, onControl: true) }
        } disconnected: { [weak self] in
            guard let self else { return }
            if self.hasSeparateControl {
                // The host releases held keys on disconnect. Never replay them on the stream.
                self.connectionLost()
            } else {
                self.closeControl()
                self.flushVideoCommands()
            }
        }
        Task { [weak self, weak channel] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, let channel, self.control === channel, !self.hasSeparateControl else { return }
            self.closeControl()
            self.flushVideoCommands()
        }
    }

    private func closeControl() {
        control?.close()
        control = nil
        hasSeparateControl = false
    }

    // Until the control route is known, keep only the latest progress, settings
    // and one frame request. Never replay user input across this switch.
    private func flushVideoCommands() {
        guard let socket = commandSocket else { return }
        if let stamp = pendingVideoAck {
            pendingVideoAck = nil
            socket.send(["type": "video_ack", "ts_us": stamp])
        }
        if configPending {
            configPending = false
            socket.send(config.message)
        }
        if let request = frameRequest {
            frameRequest = nil
            socket.send(["type": request.rawValue])
        }
    }

    private func connectionLost() {
        let message = "与远端的连接已断开"
        let now = CACurrentMediaTime()
        guard refreshEndpoint != nil, canControl, videoSize != .zero, now - lastRetry >= 20 else {
            return stop(message)
        }
        lastRetry = now
        reconnect(automatic: true)
    }

    func reconnect(automatic: Bool = false) {
        guard let refreshEndpoint else { return connect() }
        let previous = config
        // Tear down held input and the old connection before verifying the peer again.
        stop()
        notice = "局域网连接中断，正在重新连接…"
        timer = Task { [weak self] in
            let delays: [UInt64] = automatic ? [500_000_000, 1_500_000_000] : [0]
            for delay in delays {
                do { try await Task.sleep(nanoseconds: delay) } catch { return }
                // A peer may still be releasing the old stream on the first probe.
                guard let url = try? await refreshEndpoint() else { continue }
                guard !Task.isCancelled, let self, let fresh = ViewerEndpoint(url),
                      fresh.isLAN == self.endpoint?.isLAN, !fresh.viewOnly else { break }
                self.endpoint = fresh
                self.rtt = fresh.measuredRTT
                self.notice = nil
                self.connect()
                if previous.quality != self.config.quality || previous.resolution != self.config.resolution {
                    self.config = previous
                }
                return
            }
            if !Task.isCancelled { self?.stop("局域网连接已断开，请确认对方仍在共享") }
        }
    }

    func stop(_ reason: String? = nil) {
        timer?.cancel()
        timer = nil
        releaseInput()
        cancelPointerQuery()
        setKeyboard(false)
        supportsCursorSync = false
        cursorInVideo = true
        pointerKnown = false
        onPointerChanged?()
        position = CGPoint(x: 0.5, y: 0.5)
        clipboard.endSession()
        closeControl()
        stream?.close()
        stream = nil
        configPending = false
        frameRequest = nil
        videoAckEnabled = false
        pendingVideoAck = nil
        video.flush(resetTo: false, removeImage: true)
        awaitingKeyframe = true
        fallbackSent = false
        lastKeyRequest = 0
        pressure = ViewerRenderPressure()
        notice = nil
        snapshot = nil
        captureID = nil
        decodingSnapshot = false
        connected = false
        privacy = false
        videoSize = .zero
        sourceSize = .zero
        frames = 0
        fps = 0
        kbps = 0
        hostFPS = nil
        targetKbps = nil
        encodePeakMS = nil
        videoAckPeakMS = nil
        incomingFrames = 0
        incomingBytes = 0
        incomingFPS = 0
        incomingKbps = 0
        rtt = endpoint?.measuredRTT
        encoder = ""
        codec = ""
        failure = reason
    }

    func receiveControl(_ text: String, onControl: Bool = false) {
        guard text.utf8.count <= 65536,
              let info = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        switch info["type"] as? String {
        case "control_ready":
            guard onControl, control != nil else { return }
            hasSeparateControl = true
            flushVideoCommands()
            if tracksPointer { requestPointerPosition() }
        case "hello":
            guard !onControl else { return }
            let phone = (info["platform"] as? String)?.lowercased() == "ios"
            if !viewOnly, phone || info["view_only"] as? Bool == true {
                releaseInput()
                setKeyboard(false)
                endpoint?.restrictToViewing()
                clipboard.endSession()
                privacy = false
            }
            if phone {
                let raw = (info["orientation"] as? NSNumber)?.uint32Value ?? 1
                orientation = CGImagePropertyOrientation(rawValue: raw) ?? .up
                layoutVideo(in: viewport)
            }
            features = ViewerFeatures(info, viewOnly: viewOnly)
            videoAckEnabled = !viewOnly && info["video_ack"] as? Bool == true
            if !videoAckEnabled { pendingVideoAck = nil }
            let family = info["codec_family"] as? String
            let name = info["codec"] as? String ?? ""
            let hevc = family == "HEVC" || name.hasPrefix("hev1") || name.hasPrefix("hvc1")
            if hevc != video.hevc {
                video.flush(resetTo: hevc)
                pressure = ViewerRenderPressure()
                awaitingKeyframe = true
            }
            codec = hevc ? "HEVC" : "H.264"
            encoder = info["encoder"] as? String ?? ""
            if let w = info["src_width"] as? Int, let h = info["src_height"] as? Int,
               (1...65535).contains(w), (1...65535).contains(h) {
                sourceSize = CGSize(width: w, height: h)
            }
            if !viewOnly, let enabled = info["clipboard_enabled"] as? Bool {
                clipboard.updateHostPermission(enabled)
            }
            if !connected, !viewOnly, let value = info["control_token"] as? String,
               let token = UUID(uuidString: value) {
                openControl(token)
            }
            #if os(macOS)
            // Encoder changes may send hello again. Open only once per stream.
            if !viewOnly, !connected, let endpoint { clipboard.open(endpoint) }
            #endif
            connected = true
            supportsCursorSync = !phone && info["local_cursor"] as? Bool == true
            let included = info["cursor_in_video"] as? Bool
            var drawPointer = supportsCursorSync && included == false
            #if os(iOS)
            // Older Windows hosts omit the hardware cursor and send no cursor flags.
            // Only a controller knows where its own touches put that cursor.
            if !supportsCursorSync && !viewOnly && features.windowsHost {
                let identified = info["platform"] != nil || !encoder.isEmpty
                drawPointer = included == false || (included == nil && identified)
            }
            #endif
            setCursorInVideo(!drawPointer)
            flushVideoCommands()
        case "cursor_state":
            // Even a legacy host can explicitly report that it now draws the cursor.
            guard let included = info["cursor_in_video"] as? Bool, included || supportsCursorSync else { return }
            setCursorInVideo(included)
        case "pointer_position":
            guard canQueryPointer, let id = info["id"] as? UInt32, id == pointerQuery?.id,
                  let x = info["x"] as? CGFloat, let y = info["y"] as? CGFloat,
                  let width = info["width"] as? CGFloat, let height = info["height"] as? CGFloat,
                  width > 0, height > 0, x >= 0, x < width, y >= 0, y < height else { return }
            let following = tracksPointer && info["follow"] as? Bool == true
            pointerQuery = following ? (id, true) : nil
            position = CGPoint(x: x / width, y: y / height)
        case "text_focus":
            guard canControl, let pendingFocus, info["id"] as? UInt32 == pendingFocus.id,
                  CACurrentMediaTime() <= pendingFocus.deadline,
                  let editable = info["editable"] as? Bool else { return }
            setKeyboard(editable)
        case "clipboard_state":
            if canControl, let enabled = info["enabled"] as? Bool {
                clipboard.updateHostPermission(enabled)
            }
        case "telemetry":
            kbps = info["actual_kbps"] as? Int ?? kbps
            hostFPS = info["fps"] as? Int
            targetKbps = info["target_kbps"] as? Int
            encodePeakMS = info["encode_peak_ms"] as? Int
            videoAckPeakMS = info["video_ack_peak_ms"] as? Int
            if let ms = info["rtt_ms"] as? Double, ms.isFinite && ms >= 0 { rtt = ms }
            encoder = info["encoder"] as? String ?? encoder
        case "privacy_screen_state":
            guard canControl else { return }
            privacy = info["active"] as? Bool == true
            notice = info["reason"] as? String == "error" ? "远端无法启用隐私屏" : (privacy ? "隐私屏已开启" : "隐私屏已关闭")
        case "error":
            stop("远端无法提供画面，请检查配对状态、控制权限和编码设置")
        default: break
        }
    }

    private func frame(_ bytes: Data) async {
        guard connected, let source = stream, bytes.count > 14, bytes.first == 1 else { return }
        incomingFrames += 1
        incomingBytes += bytes.count
        // Delivery is ordered. Return credit only after enqueue or discard, and
        // never let work finishing after a reconnect acknowledge another stream.
        defer {
            if videoAckEnabled, stream === source {
                pendingVideoAck = bytes.withUnsafeBytes {
                    UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 6, as: UInt64.self))
                }
                flushVideoCommands()
            }
        }
        let isKey = bytes[bytes.startIndex + 1] & 1 == 1
        guard isKey || !awaitingKeyframe else { requestKeyframe(); return }
        let renderer = self.renderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            recover(decodeError: true)
            return
        }
        if !pressure.canEnqueue(ready: renderer.isReadyForMoreMediaData) {
            recover(decodeError: false)
            return
        }
        do {
            let frame = try await video.prepare(bytes)
            let sample = frame.sample
            if isKey, let id = captureID, !decodingSnapshot {
                decodingSnapshot = true
                Task { [weak self, orientation] in
                    let frame = await ViewerSnapshot.decode(sample, orientation: orientation)
                    guard let self, self.captureID == id else { return }
                    self.captureID = nil
                    self.decodingSnapshot = false
                    self.snapshot = frame
                    self.notice = frame == nil ? "无法读取画面，请重试" : nil
                }
            }
            frames += 1
            awaitingKeyframe = false
            if videoSize != frame.size { videoSize = frame.size }
        } catch is CancellationError {
            // A stop, codec change or decoder flush superseded this packet.
            return
        } catch {
            recover(decodeError: isKey)
        }
    }

    func recover(decodeError: Bool) {
        guard connected else { return }
        video.flush()
        pressure.flushed()
        awaitingKeyframe = true
        if decodeError && video.hevc && !fallbackSent {
            fallbackSent = true
            frameRequest = .fallback
            flushVideoCommands()
            notice = "当前画面无法解码，正在切换到 H.264"
        } else {
            requestKeyframe()
        }
    }

    func requestKeyframe() {
        guard CACurrentMediaTime() - lastKeyRequest >= 0.5 else { return }
        sendKeyframeRequest()
    }

    private func sendKeyframeRequest() {
        lastKeyRequest = CACurrentMediaTime()
        if frameRequest == nil { frameRequest = .keyframe }
        flushVideoCommands()
    }

    func captureText() {
        guard connected, captureID == nil else { return }
        releaseInput()
        let id = UUID()
        captureID = id
        if #available(macOS 14.4, iOS 17.4, *),
           let pixels = layer.sampleBufferRenderer.displayedPixelBuffer() {
            decodingSnapshot = true
            Task { [weak self, orientation] in
                let frame = await ViewerSnapshot.capture(pixels, orientation: orientation)
                guard let self, self.captureID == id else { return }
                self.decodingSnapshot = false
                if let frame {
                    self.captureID = nil
                    self.snapshot = frame
                } else {
                    self.sendKeyframeRequest()
                }
            }
        } else {
            notice = "正在读取远端画面…"
            sendKeyframeRequest()
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, self.captureID == id else { return }
            self.captureID = nil
            self.decodingSnapshot = false
            self.notice = "未收到画面，请重试"
        }
    }

    func togglePrivacy() {
        guard canControl, features.privacyScreen else { return }
        commandSocket?.send(["type": "set_privacy_screen", "enabled": !privacy])
    }

    var hasHeldKeys: Bool { keyboard.hasHeldKeys }

    func key(_ key: ViewerKey, down: Bool) {
        guard canControl else { return }
        sendKeys(keyboard.key(key, down: down))
    }

    private func sendKeys(_ packets: [Data]) {
        if pendingMove != nil { sendPosition() }
        for packet in packets { commandSocket?.send(packet) }
    }

    #if os(macOS)
    func isDown(_ key: ViewerKey) -> Bool { keyboard.isDown(key) }

    func commandChanged(_ vk: UInt16, active: Bool) {
        guard canControl else { return }
        sendKeys(keyboard.command(vk, active: active, windows: features.windowsHost))
    }

    func macDown(_ key: ViewerKey, flags: NSEvent.ModifierFlags, equivalent: Bool) {
        guard canControl else { return }
        sendKeys(keyboard.macDown(key, flags: flags, equivalent: equivalent, windows: features.windowsHost))
    }
    #endif

    func chord(_ values: [UInt16]) {
        guard canControl else { return }
        sendKeys(keyboard.chord(values))
    }

    func typeText(_ text: String) {
        guard canControl, !text.isEmpty else { return }
        guard text.utf8.count <= 16_384 else { notice = "长文本请通过剪贴板发送"; return }
        if features.textInput {
            guard let packets = keyboard.textPackets(text) else { notice = "文字包含不支持的字符"; return }
            sendKeys(packets)
            return
        }
        // Older hosts only understand physical keys. Never drop part of a mixed string.
        guard text.count <= 256 else { notice = "长文本请通过剪贴板发送"; return }
        let codes = text.compactMap(ViewerKey.ascii)
        guard codes.count == text.count else { notice = "请升级被控端以直接输入中文，或使用剪贴板"; return }
        for code in codes { chord(code.shift ? [0xa0, code.vk] : [code.vk]) }
    }

    func setKeyboard(_ visible: Bool) {
        pendingFocus = nil
        let show = visible && canControl
        if keyboardVisible != show { keyboardVisible = show }
    }

    func click(_ number: UInt8, at point: CGPoint, count: Int = 1) {
        guard canControl, count == 1 || (number == 0 && count == 2) else { return }
        // Keep both clicks on the same remote pixel and query focus only after the last up.
        for _ in 0..<count {
            button(number, down: true, at: point)
            button(number, down: false, at: point)
        }
        // Older hosts ignore unknown commands. Never infer editability from the video.
        guard number == 0, features.textInput else { return }
        focusID &+= 1
        pendingFocus = (focusID, CACurrentMediaTime() + 2)
        let id = focusID
        #if os(iOS)
        if !features.windowsHost {
            // Mac hosts consume one query per click. Allow time for window activation first.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard let self, self.pendingFocus?.id == id, self.canControl else { return }
                self.commandSocket?.send(["type": "query_text_focus", "id": id])
            }
            return
        }
        #endif
        commandSocket?.send(["type": "query_text_focus", "id": id])
    }

    private func setCursorInVideo(_ included: Bool) {
        guard cursorInVideo != included else { return }
        cancelPointerQuery()
        cursorInVideo = included
        pointerKnown = !included && !supportsCursorSync
        onPointerChanged?()
        if tracksPointer { requestPointerPosition() }
    }

    func requestPointerPosition() {
        // Older hosts ignore this request. Keep the last known position until a matching reply.
        guard canQueryPointer, buttons.isEmpty, pendingMove == nil else { return }
        cancelPointerQuery()
        pointerQueryID &+= 1
        pointerQuery = (pointerQueryID, false)
        var message: [String: Any] = ["type": "query_pointer_position", "id": pointerQueryID]
        if tracksPointer { message["follow"] = true }
        commandSocket?.send(message)
    }

    private func cancelPointerQuery() {
        pointerQuery = nil
        resumePointer?.cancel()
        resumePointer = nil
    }

    private func setLocalPosition(_ point: CGPoint) {
        // Invalidate even in-flight samples immediately. Resume with a new ID
        // once the last gesture has reached the host on the ordered control socket.
        pointerQuery = nil
        position = point
        resumePointerWhenIdle()
    }

    private func resumePointerWhenIdle() {
        guard tracksPointer, buttons.isEmpty, resumePointer == nil else { return }
        resumePointer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if CACurrentMediaTime() - self.lastMove < 0.1 || self.pendingMove != nil { continue }
                self.resumePointer = nil
                self.requestPointerPosition()
                return
            }
        }
    }

    func move(_ point: CGPoint, force: Bool = false) {
        guard canControl else { return }
        setLocalPosition(point)
        let delay = 0.008 - (CACurrentMediaTime() - lastMove)
        guard !force, delay > 0 else { return sendPosition() }
        // Keep just the latest sample, including when the pointer stops between ticks.
        guard pendingMove == nil else { return }
        pendingMove = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.sendPosition()
        }
    }

    private func sendPosition() {
        pendingMove?.cancel()
        pendingMove = nil
        guard canControl else { return }
        lastMove = CACurrentMediaTime()
        commandSocket?.send(ViewerInput.move(to: position))
    }

    func button(_ button: UInt8, down: Bool, at point: CGPoint) {
        guard canControl else { return }
        pendingFocus = nil
        if down { buttons.insert(button) }
        else if buttons.remove(button) == nil { return }
        // Absolute button packets already include the destination.
        pendingMove?.cancel()
        pendingMove = nil
        #if os(macOS)
        if down { sendKeys(keyboard.forwardCommands()) }
        #endif
        lastMove = CACurrentMediaTime()
        setLocalPosition(point)
        commandSocket?.send(ViewerInput.button(button, down: down, at: point))
    }

    func scroll(x: Int, y: Int) {
        guard canControl, x != 0 || y != 0 else { return }
        if pendingMove != nil { sendPosition() }
        #if os(macOS)
        sendKeys(keyboard.forwardCommands())
        #endif
        commandSocket?.send(ViewerInput.wheel(x: x, y: y))
    }

    func releaseInput() {
        pendingFocus = nil
        // Showing the keyboard also releases input. Keep an established
        // subscription, but discard any stale one-shot response.
        if pointerQuery?.following != true { pointerQuery = nil }
        pendingMove?.cancel()
        pendingMove = nil
        guard !viewOnly else { return }
        sendKeys(keyboard.releaseAll())
        for button in buttons { commandSocket?.send(ViewerInput.button(button, down: false, at: position)) }
        buttons.removeAll()
        if pointerQuery == nil { resumePointerWhenIdle() }
        #if os(iOS)
        onInputReleased?()
        #endif
    }
}
