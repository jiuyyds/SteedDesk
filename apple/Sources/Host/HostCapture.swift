import AppKit
import ScreenCaptureKit

/// One 500 ms window per step, matching core/src/protocol/abr.rs. Keep the
/// current rate separate from the viewer's preset across encoder rebuilds.
struct HostRateControl {
    private(set) var bitrate: Int
    private var congestion = 0
    private var cleanWindows = 0
    private var nativeWindows = 0
    var skipped = 0
    var encoded = 0
    var sendMS = 0
    var decodeQueue: UInt32 = 0
    var rttMS: UInt64?
    private let adaptiveLAN: Bool

    init(_ options: HostOptions) {
        adaptiveLAN = options.directLAN && options.automatic && options.highBandwidth
        // Fast connect skips bandwidth probing. Earn the higher requested
        // bitrate from live LAN feedback.
        bitrate = adaptiveLAN ? 16_000 : options.bitrate
    }

    func frameLimit(_ options: HostOptions) -> Int {
        // A one-second client report can be stale by the very next frame.
        // Keep the newest screen moving instead of pausing until another report.
        if decodeQueue >= (options.highBandwidth && !adaptiveLAN ? 4 : 3) { return 1 }
        if adaptiveLAN { return options.videoAck ? 3 : 2 }
        return options.highBandwidth ? 4 : 3
    }

    mutating func step(_ options: inout HostOptions, inFlight: Int, encodedWidth: Int, sourceWidth: Int) {
        // A static desktop may not send another frame for many windows.
        defer { skipped = 0; encoded = 0; sendMS = 0; decodeQueue = 0; rttMS = nil }
        guard options.automatic else { return }
        let lan = options.highBandwidth
        let interval = 1000 / options.fps
        let blocked = adaptiveLAN
            ? decodeQueue >= 3 || (skipped > 0 && inFlight >= frameLimit(options)) || (rttMS ?? 0) > 40
            : inFlight >= (lan ? 4 : 3) || frameLimit(options) == 1
        let congested = blocked || skipped >= 2 || sendMS > max(2 * interval, lan ? 40 : 35)
        let clean = !congested && skipped == 0 && encoded > 0 && inFlight <= (adaptiveLAN && options.videoAck ? 2 : 1)
            && decodeQueue <= (lan ? 2 : 1)
            && sendMS <= max(interval, lan ? 16 : 12)
        if adaptiveLAN {
            return stepLAN(&options, congested: congested, clean: clean,
                           encodedWidth: encodedWidth, sourceWidth: sourceWidth)
        }
        congestion = congested ? congestion + 1 : 0
        cleanWindows = clean ? cleanWindows + 1 : 0
        if congested {
            bitrate = options.nextBitrate(bitrate, congested: true)
            guard !lan, !options.resolutionLocked, congestion >= 8 else { return }
            if encodedWidth > 1920, bitrate <= 1500 {
                (options.width, options.height) = (1920, 1080)
            } else if encodedWidth > 1280, bitrate <= 750 {
                (options.width, options.height) = (1280, 720)
            } else { return }
            congestion = 0
        } else if cleanWindows >= (lan ? 2 : 3) {
            bitrate = options.nextBitrate(bitrate, congested: false)
            // This also covers a lower initial tier explicitly marked res_locked=0.
            guard !options.resolutionLocked, cleanWindows >= 12, encodedWidth < sourceWidth,
                  options.width > 0, options.height > 0 else { return }
            if encodedWidth <= 1280, sourceWidth > 1920, bitrate >= 3000, options.width < 1920 {
                (options.width, options.height) = (1920, 1080)
            } else if (encodedWidth <= 1280 && sourceWidth <= 1920 && bitrate >= 3000)
                        || (encodedWidth <= 1920 && sourceWidth > 1920 && bitrate >= 5000) {
                (options.width, options.height) = (0, 0)
            } else { return }
            cleanWindows = 0
        }
    }

    private mutating func stepLAN(_ options: inout HostOptions, congested: Bool, clean: Bool,
                                  encodedWidth: Int, sourceWidth: Int) {
        // A lone update on an idle desktop can be a large keyframe.
        // A stalled video socket can skip frames without encoding any.
        let active = encoded > 1 || skipped > 0
        let fps = encoded * 2
        let healthy = clean && fps >= options.fps / 2 && (rttMS ?? 0) <= 20
        cleanWindows = healthy ? cleanWindows + 1 : 0
        // Require 85% of the requested frame rate for 12 seconds before trying native again.
        nativeWindows = healthy && fps * 100 >= options.fps * 85 ? nativeWindows + 1 : 0
        if active && congested {
            bitrate = max(1_200, bitrate * 3 / 4)
            // Each congested half-second adds two points. A clear interval
            // between one-second client reports removes one.
            congestion = min(6, congestion + 2)
            guard !options.resolutionLocked, congestion >= 6 else { return }
            if encodedWidth > 1920, bitrate <= 8_000 {
                (options.width, options.height) = (1920, 1080)
            } else if encodedWidth > 1280, bitrate <= 3_000 {
                (options.width, options.height) = (1280, 720)
            } else { return }
            congestion = 0
            return
        }

        congestion = active ? max(0, congestion - 1) : 0
        guard cleanWindows >= 4, rttMS != nil else { return }
        bitrate = min(options.bitrate, bitrate * 110 / 100 + 500)
        guard !options.resolutionLocked, cleanWindows >= 12, encodedWidth < sourceWidth,
              options.width > 0, options.height > 0 else { return }
        if options.width < 1920, sourceWidth > 1920, bitrate >= 3_000 {
            (options.width, options.height) = (1920, 1080)
        } else if nativeWindows >= 24, bitrate >= 8_000 {
            (options.width, options.height) = (0, 0)
        } else { return }
        cleanWindows = 0
        nativeWindows = 0
    }
}

// Both peaks use the Mac's monotonic clock. The acknowledgement includes
// encoding, transport, receiver processing and the return trip.
struct HostVideoTiming {
    var encodePeakUS: UInt64 = 0
    var ackPeakUS: UInt64 = 0

    mutating func merge(_ sample: HostVideoTiming) {
        encodePeakUS = max(encodePeakUS, sample.encodePeakUS)
        ackPeakUS = max(ackPeakUS, sample.ackPeakUS)
    }
}

/// A hidden cursor can move without ScreenCaptureKit producing any frames.
@MainActor
final class HostPointerUpdates {
    private var timer: DispatchSourceTimer?
    private var sending = false

    func stop() {
        timer?.cancel()
        timer = nil
    }

    func query(_ command: HostCommand, canFollow: Bool, server: HostServer,
               read: @escaping () -> (cursor: CGPoint, area: CGRect)?) {
        guard let id = command.id else { return }
        stop()
        guard canFollow, command.follow == true else {
            if let sample = read(), !sample.area.isEmpty {
                server.sendJSON(HostCapture.pointerPosition(id: id, cursor: sample.cursor, in: sample.area))
            }
            return
        }

        // Keep one send in flight. A slow socket will get the latest sample
        // on the next tick instead of a queue of obsolete positions.
        var previous: (CGPoint, CGRect)?
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in
            guard let self, !self.sending, let sample = read(), !sample.area.isEmpty else { return }
            if let previous, previous == sample { return }
            previous = sample
            var message = HostCapture.pointerPosition(id: id, cursor: sample.cursor, in: sample.area)
            message["follow"] = true
            self.sending = true
            server.sendJSON(message) { [weak self] in self?.sending = false }
        }
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / 60), leeway: .milliseconds(1))
        timer.resume()
        self.timer = timer
    }
}

/// One authenticated session. Keep input, heartbeat and configuration on the
/// main actor. ScreenCaptureKit delivers pixels directly to HostVideoOutput.
@MainActor
final class HostCapture: NSObject, SCStreamDelegate {
    var onFailure: ((Error) -> Void)?
    private let server: HostServer
    private let input = HostInput()
    private let textFocus = HostTextFocus()
    private let pointerUpdates = HostPointerUpdates()
    private let displayID = CGMainDisplayID()
    private var stream: SCStream?
    private let video = HostVideoOutput()
    private var sourceWidth = 0
    private var sourceHeight = 0
    private var requested: HostOptions
    private var applied: HostOptions?
    private var pointerLocked = false
    private var cursorInVideo = true
    private var wantsCursor: Bool {
        requested.showsCursor(inputAllowed: CGPreflightPostEventAccess(), pointerLocked: pointerLocked)
    }
    private var updating = false
    private var active = false
    private var heartbeat: Task<Void, Never>?

    private var lastPong = DispatchTime.now().uptimeNanoseconds / 1_000_000
    private var rtt: UInt64 = 0
    private var bytesSent = 0
    private var framesSent = 0
    private var timing = HostVideoTiming()
    private var lastReport = DispatchTime.now().uptimeNanoseconds / 1_000_000
    private var rate: HostRateControl

    init(server: HostServer, options: HostOptions) {
        self.server = server
        requested = options
        rate = HostRateControl(options)
    }

    func start() {
        active = true
        Task {
            guard active else { return }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard active else { return }
                guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                    throw HostError("未找到主显示器")
                }
                let mode = CGDisplayCopyDisplayMode(displayID)
                sourceWidth = mode?.pixelWidth ?? display.width
                sourceHeight = mode?.pixelHeight ?? display.height
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let stream = SCStream(filter: filter, configuration: configure(), delegate: self)
                self.stream = stream
                try stream.addStreamOutput(video, type: .screen, sampleHandlerQueue: video.queue)
                updating = true
                try await stream.startCapture()
                guard active else {
                    try? await stream.stopCapture()
                    return
                }
                updating = false
                updateIfNeeded()
            } catch {
                if active { onFailure?(error) }
            }
        }
        heartbeat = Task { [weak self] in
            var telemetryDue = false
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, self.active else { return }
                self.adapt()
                if telemetryDue { self.tick() }
                telemetryDue.toggle()
            }
        }
    }

    func stop() {
        active = false
        heartbeat?.cancel()
        heartbeat = nil
        pointerUpdates.stop()
        input.releaseAll()
        if let stream {
            try? stream.removeStreamOutput(video, type: .screen)
            stream.stopCapture { _ in }
        }
        stream = nil
        video.stop()
    }

    private func configure() -> SCStreamConfiguration {
        let size = requested.size(width: sourceWidth, height: sourceHeight)
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(requested.fps))
        config.queueDepth = 5
        config.showsCursor = wantsCursor
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.capturesAudio = false
        cursorInVideo = config.showsCursor
        if cursorInVideo { pointerUpdates.stop() }
        // A pointer lock or permission change only affects screen capture.
        // Keep the encoder and input session running across these transitions.
        guard requested != applied else { return config }
        applied = requested
        video.configure(width: size.width, height: size.height, options: requested,
                        bitrate: rate.bitrate, limit: rate.frameLimit(requested)) { [weak self] result, epoch in
            guard let self, self.active, let applied = self.applied else { return }
            switch result {
            case .failure where applied.hevc:
                self.requested.hevc = false
                self.updateIfNeeded()
            case .failure(let error): self.onFailure?(error)
            case .success(let frame): self.send(frame, epoch: epoch, options: applied)
            }
        }
        return config
    }

    private func updateIfNeeded() {
        guard active, !updating, let stream, requested != applied || wantsCursor != cursorInVideo else { return }
        updating = true
        let previousCursor = cursorInVideo
        let config = configure()
        Task {
            guard active else { return }
            do {
                try await stream.updateConfiguration(config)
                guard active else { return }
                if video.readyForInput, previousCursor != cursorInVideo {
                    server.sendJSON(["type": "cursor_state", "cursor_in_video": cursorInVideo])
                }
                updating = false
                updateIfNeeded()
            } catch {
                if active { onFailure?(error) }
            }
        }
    }

    func handleInput(_ data: Data) {
        guard active, video.readyForInput, CGDisplayIsActive(displayID) != 0 else { return }
        let area = CGDisplayBounds(displayID)
        guard let packet = HostInputPacket(data, area: area) else { return }
        // The viewer resumes with a fresh query ID once local input settles.
        if packet.relativePointer != nil { pointerUpdates.stop() }
        if requested.windowsController, let locked = packet.relativePointer, locked != pointerLocked {
            pointerLocked = locked
            updateIfNeeded()
        }
        input.receive(packet, area: area, windowsController: requested.windowsController)
    }

    func handle(_ command: HostCommand) {
        guard active else { return }
        switch command.type {
        case "query_pointer_position":
            let canFollow = requested.localCursor && !cursorInVideo
            guard video.readyForInput, !requested.viewOnly || canFollow else { return }
            pointerUpdates.query(command, canFollow: canFollow, server: server) {
                [displayID] in
                guard let cursor = CGEvent(source: nil)?.location else { return nil }
                return (cursor, CGDisplayBounds(displayID))
            }
        case "query_text_focus":
            guard video.readyForInput, !requested.viewOnly, let id = command.id else { return }
            let area = CGDisplayBounds(displayID)
            input.focus.request(id: id, caret: { [video] point in
                await video.detectCaret(at: point, in: area)
            }, read: { [textFocus] point in
                await textFocus.read(at: point)
            }) { [weak self] response in
                guard let self, self.active else { return }
                self.server.sendJSON(response)
            }
        case "fallback_h264" where requested.hevc:
            requested.hevc = false
            updateIfNeeded()
        case "request_keyframe", "fallback_h264":
            video.requestKeyframe()
        case "config":
            if let locked = command.pointer_locked { pointerLocked = locked }
            let previous = requested
            requested.update(command)
            if requested != previous || command.bitrate_kbps != nil {
                rate = HostRateControl(requested)
                if requested == applied { video.update(limit: rate.frameLimit(requested), bitrate: rate.bitrate) }
            }
            updateIfNeeded()
        case "pong":
            let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
            if let sent = command.ts_ms, sent <= now, now - sent < 15_000 {
                lastPong = now
                rtt = now - sent
                rate.rttMS = rtt
            }
        case "video_ack":
            if requested.videoAck, let stamp = command.ts_us { video.acknowledge(stamp) }
        case "client_stats":
            rate.decodeQueue = command.decode_queue ?? 0
            video.update(limit: rate.frameLimit(requested))
        case "set_privacy_screen":
            server.sendJSON(["type": "privacy_screen_state", "active": false,
                             "reason": "error", "message": "macOS 主机不支持隐私屏"])
        default: break
        }
    }

    // Quartz reports both the cursor and the display in points, even when the stream is Retina.
    static func pointerPosition(id: UInt32, cursor: CGPoint, in area: CGRect) -> [String: Any] {
        ["type": "pointer_position", "id": id,
         "x": min(area.width - 1, max(0, cursor.x - area.minX)),
         "y": min(area.height - 1, max(0, cursor.y - area.minY)),
         "width": area.width, "height": area.height]
    }

    private func adapt() {
        guard !updating, requested == applied else { return }
        video.takeStats { [weak self] inFlight, skipped, window in
            guard let self, active, !updating, requested == applied else { return }
            timing.merge(window)
            let previous = rate.bitrate
            let width = requested.size(width: sourceWidth, height: sourceHeight).width
            rate.skipped = skipped
            rate.step(&requested, inFlight: inFlight, encodedWidth: width, sourceWidth: sourceWidth)
            if requested != applied { updateIfNeeded() }
            else { video.update(limit: rate.frameLimit(requested), bitrate: rate.bitrate == previous ? nil : rate.bitrate) }
        }
    }

    private func tick() {
        let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
        guard now - lastPong < 15_000 else {
            return server.disconnect()
        }
        server.sendJSON(["type": "ping", "ts_ms": now])
        // Accessibility access can be granted or revoked during a session.
        if requested.localCursor || (requested.windowsController && !requested.viewOnly) { updateIfNeeded() }
        guard let applied else { return }
        let elapsedMS = max(1, Int(now - lastReport))
        lastReport = now
        var report: [String: Any] = [
            "type": "telemetry", "target_kbps": rate.bitrate, "actual_kbps": bytesSent * 8 / elapsedMS,
            "rtt_ms": rtt, "codec": applied.hevc ? "HEVC" : "H.264", "encoder": "VideoToolbox",
            "fps": (framesSent * 1000 + elapsedMS / 2) / elapsedMS
        ]
        if timing.encodePeakUS > 0 { report["encode_peak_ms"] = (timing.encodePeakUS + 999) / 1000 }
        if timing.ackPeakUS > 0 { report["video_ack_peak_ms"] = (timing.ackPeakUS + 999) / 1000 }
        server.sendJSON(report)
        timing = HostVideoTiming()
        bytesSent = 0
        framesSent = 0
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.onFailure?(error)
        }
    }

    private func send(_ frame: HostEncodedFrame, epoch: Int, options: HostOptions) {
        if let codec = frame.codec, video.announce(epoch) {
            let size = options.size(width: sourceWidth, height: sourceHeight)
            server.sendJSON([
                "type": "hello", "platform": "macos", "clipboard_enabled": server.clipboardAllowed,
                "video_ack": options.videoAck, "local_cursor": options.localCursor,
                "cursor_in_video": cursorInVideo, "supports_text_input": !options.viewOnly,
                "width": size.width, "height": size.height,
                "src_width": sourceWidth, "src_height": sourceHeight, "fps": options.fps,
                "bitrate_kbps": rate.bitrate, "encoder": "VideoToolbox", "codec": codec,
                "codec_family": options.hevc ? "HEVC" : "H.264", "supports_terminal": false, "supports_privacy_screen": false
            ])
        }
        bytesSent += frame.packet.count
        framesSent += 1
        rate.encoded += 1
        let started = DispatchTime.now().uptimeNanoseconds
        server.sendVideo(frame.packet) { [weak self] in
            guard let self, self.active, self.video.sent(epoch) else { return }
            let elapsed = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            self.rate.sendMS = max(self.rate.sendMS, elapsed)
        }
    }
}

/// One probe per click. Only the video queue touches its previous luma sample.
struct HostCaret {
    private var previous = [UInt8]()
    private var region = CGRect.zero
    private var edge: (rect: CGRect, brighter: Bool, time: Int)?

    mutating func observe(_ image: CVPixelBuffer, area: CGRect, at point: CGPoint, milliseconds: Int) -> Bool {
        guard area.contains(point),
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { return false }
        let width = CVPixelBufferGetWidthOfPlane(image, 0), height = CVPixelBufferGetHeightOfPlane(image, 0)
        let sx = CGFloat(width) / area.width, sy = CGFloat(height) / area.height
        // Empty chat composers place the caret at the start of the line, even for a tap near the right.
        let crop = CGRect(x: (point.x - area.minX - 440) * sx, y: (point.y - area.minY - 76) * sy,
                          width: 508 * sx, height: 120 * sy).integral
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !crop.isEmpty, CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return false }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let w = Int(crop.width), h = Int(crop.height)
        let start = base.assumingMemoryBound(to: UInt8.self) + Int(crop.minY) * stride + Int(crop.minX)
        if region != crop {
            region = crop
            edge = nil
            previous = Array(repeating: 0, count: w * h)
            for y in 0..<h {
                previous.withUnsafeMutableBufferPointer { buffer in
                    (buffer.baseAddress! + y * w).update(from: start + y * stride, count: w)
                }
            }
            return false
        }

        var left = w, right = -1, top = h, bottom = -1, changes = 0, balance = 0
        for y in 0..<h {
            let row = start + y * stride
            for x in 0..<w {
                let i = y * w + x
                let delta = Int(row[x]) - Int(previous[i])
                previous[i] = row[x]
                guard abs(delta) >= 24 else { continue }
                left = min(left, x)
                right = max(right, x)
                top = min(top, y)
                bottom = y
                changes += 1
                balance += delta > 0 ? 1 : -1
            }
        }
        guard changes > 0 else { return false }
        let rect = CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        guard rect.width <= ceil(3 * sx), rect.height >= max(5, 8 * sy), rect.height <= ceil(38 * sy),
              rect.height >= 4 * rect.width, changes * 2 >= Int(rect.width * rect.height),
              abs(balance) * 5 >= changes * 4 else {
            edge = nil
            return false
        }
        let brighter = balance > 0
        if let edge, edge.brighter != brighter, (220...850).contains(milliseconds - edge.time),
           abs(edge.rect.midX - rect.midX) <= 1, abs(edge.rect.midY - rect.midY) <= 2,
           abs(edge.rect.height - rect.height) <= 3 { return true }
        edge = (rect, brighter, milliseconds)
        return false
    }
}

/// ScreenCaptureKit, the compression session and pending pixels all live on
/// one serial queue. Only the main actor reads or advances the delivery epoch.
final class HostVideoOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    typealias Delivery = @MainActor @Sendable (Result<HostEncodedFrame, Error>, Int) -> Void
    let queue = DispatchQueue(label: "SteedDesk.HostVideo", qos: .userInitiated)
    @MainActor private var epoch = 0
    @MainActor private var announcedEpoch: Int?
    // Input belongs to the session. A format change needs a fresh hello
    // without losing key-up or button-up events before that frame arrives.
    @MainActor var readyForInput: Bool { announcedEpoch != nil }

    @MainActor func announce(_ id: Int) -> Bool {
        guard id == epoch, id != announcedEpoch else { return false }
        announcedEpoch = id
        return true
    }

    private var encoder: HostEncoder?
    private var deliver: (@MainActor @Sendable (Result<HostEncodedFrame, Error>) -> Void)?
    private var latest: CVPixelBuffer?
    private var dirty = false
    private var forceKeyframe = true
    private var limit = 1
    private var skipped = 0
    private var inFlight = 0
    private var timestamp: UInt64 = 0
    private var trackProgress = false
    private var outstanding = [UInt64]()
    private var timing = HostVideoTiming()

    @MainActor func configure(width: Int, height: Int, options: HostOptions, bitrate: Int, limit: Int,
                              receive: @escaping Delivery) {
        epoch += 1
        let id = epoch
        let deliver: @MainActor @Sendable (Result<HostEncodedFrame, Error>) -> Void = { [weak self] result in
            guard self?.epoch == id else { return }
            receive(result, id)
        }
        queue.async {
            self.encoder = nil
            self.inFlight = 0
            self.skipped = 0
            self.limit = limit
            self.trackProgress = options.videoAck
            self.outstanding.removeAll()
            self.timing = HostVideoTiming()
            self.deliver = deliver
            self.forceKeyframe = true
            if let image = self.latest, CVPixelBufferGetWidth(image) != width || CVPixelBufferGetHeight(image) != height {
                self.latest = nil
                self.dirty = false
            }
            do {
                self.encoder = try HostEncoder(width: width, height: height, fps: options.fps,
                                               bitrate: bitrate, hevc: options.hevc,
                                               prioritizeSpeed: options.directLAN && options.automatic)
                self.submit()
            } catch {
                DispatchQueue.main.async { deliver(.failure(error)) }
            }
        }
    }

    @MainActor func stop() {
        epoch += 1
        announcedEpoch = nil
        queue.async {
            self.deliver = nil
            self.outstanding.removeAll()
            self.encoder = nil
            self.latest = nil
            self.dirty = false
            self.inFlight = 0
            self.skipped = 0
        }
    }

    @MainActor func takeStats(_ receive: @escaping @MainActor @Sendable (Int, Int, HostVideoTiming) -> Void) {
        let id = epoch
        queue.async {
            let inFlight = self.inFlight
            let skipped = self.skipped
            let timing = self.timing
            self.timing = HostVideoTiming()
            self.skipped = 0
            DispatchQueue.main.async {
                guard self.epoch == id else { return }
                receive(inFlight, skipped, timing)
            }
        }
    }

    @MainActor func update(limit: Int, bitrate: Int? = nil) {
        queue.async {
            self.limit = limit
            if let bitrate { self.encoder?.setBitrate(bitrate) }
            self.submit()
        }
    }

    @MainActor func requestKeyframe() {
        queue.async {
            self.forceKeyframe = true
            self.submit()
        }
    }

    // A local TCP completion only frees an encoding slot. Advance the end-to-end
    // window cumulatively, and only for a timestamp issued by this encoder.
    @MainActor func acknowledge(_ stamp: UInt64) {
        let received = DispatchTime.now().uptimeNanoseconds / 1_000
        queue.async {
            guard stamp <= received, let index = self.outstanding.firstIndex(of: stamp) else { return }
            self.timing.ackPeakUS = max(self.timing.ackPeakUS, received - stamp)
            self.outstanding.removeFirst(index + 1)
            self.submit()
        }
    }

    // A frame occupies its slot through the network send, including time
    // spent waiting for the main actor. Late callbacks belong to the old epoch.
    @discardableResult @MainActor func sent(_ id: Int) -> Bool {
        guard id == epoch else { return false }
        queue.async {
            self.inFlight -= 1
            self.submit()
        }
        return true
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = info.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let image = sample.imageBuffer else { return }
        capture(image)
    }

    func detectCaret(at point: CGPoint, in area: CGRect) async -> Bool {
        let start = DispatchTime.now().uptimeNanoseconds
        var detector = HostCaret()
        // Poll the latest frame because ScreenCaptureKit can idle between blinks.
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return false }
            let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            guard elapsed <= 1480 else { break }
            let result: (HostCaret, Bool) = await withCheckedContinuation { continuation in
                queue.async { [detector] in
                    var next = detector
                    let found = self.latest.map {
                        next.observe($0, area: area, at: point, milliseconds: elapsed)
                    } ?? false
                    continuation.resume(returning: (next, found))
                }
            }
            if result.1 { return true }
            detector = result.0
        }
        return false
    }

    func capture(_ image: CVPixelBuffer) {
        dispatchPrecondition(condition: .onQueue(queue))
        // The display may stop changing while a failed HEVC session is
        // falling back to H.264. Retain its last sample across the handoff.
        guard deliver != nil else { return }
        if let encoder, CVPixelBufferGetWidth(image) != encoder.width || CVPixelBufferGetHeight(image) != encoder.height {
            return
        }
        if dirty { skipped += 1 }
        latest = image
        dirty = true
        submit()
    }

    private func submit() {
        dispatchPrecondition(condition: .onQueue(queue))
        // Budget one additional frame for the network round trip. Stall before
        // encoding so a slow receiver skips stale pixels, never reference frames.
        guard let encoder, let latest, let deliver, dirty || forceKeyframe, inFlight < limit,
              outstanding.count < min(4, limit + 1) else { return }
        inFlight += 1
        dirty = false
        let force = forceKeyframe
        forceKeyframe = false
        let submitted = max(timestamp + 1, DispatchTime.now().uptimeNanoseconds / 1_000)
        timestamp = submitted
        if trackProgress { outstanding.append(submitted) }
        let id = encoder.id
        encoder.encode(latest, timestamp: submitted, force: force) { [weak self] result in
            let completed = DispatchTime.now().uptimeNanoseconds / 1_000
            self?.queue.async { [weak self] in
                guard let self, self.encoder?.id == id else { return }
                if case .success = result, completed >= submitted {
                    self.timing.encodePeakUS = max(self.timing.encodePeakUS, completed - submitted)
                }
                if case .failure = result { self.outstanding.removeAll { $0 == submitted } }
                if case .failure(is HostEncoder.DroppedFrame) = result {
                    self.inFlight -= 1
                    self.skipped += 1
                    if force { self.forceKeyframe = true }
                    if self.timestamp == submitted { self.dirty = true }
                    // A static desktop may never deliver another sample. Let fresh frames
                    // take priority and retry only if nothing else has been submitted.
                    guard self.dirty || self.forceKeyframe else { return }
                    let newest = self.timestamp
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                        guard let self, self.encoder?.id == id, self.timestamp == newest else { return }
                        self.submit()
                    }
                    return
                }
                if case .failure = result { self.encoder = nil }
                DispatchQueue.main.async { deliver(result) }
            }
        }
    }
}
