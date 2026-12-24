import Accelerate
import Foundation
import ImageIO
import OSLog
import VideoToolbox

/// One authenticated viewer. Copy ReplayKit pixels synchronously and keep at
/// most one frame in the encoder / socket, even when the link backs up.
@MainActor
final class BroadcastVideo {
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SteedDesk", category: "BroadcastVideo")
    private struct Format: Equatable {
        let sourceWidth, sourceHeight: Int
        let width, height, fps, bitrate: Int
        let orientation: CGImagePropertyOrientation

        init(_ image: CVPixelBuffer, orientation: CGImagePropertyOrientation, options: HostOptions) {
            sourceWidth = CVPixelBufferGetWidth(image)
            sourceHeight = CVPixelBufferGetHeight(image)
            self.orientation = orientation
            // The viewer's presets describe landscape bounds. Keep those bounds
            // relative to the long edge, including on portrait phones.
            var bounds = options
            let capped = options.width > 0 && options.height > 0
            let long = capped ? min(1920, max(options.width, options.height)) : 1920
            let short = capped ? min(1080, min(options.width, options.height)) : 1080
            (bounds.width, bounds.height) = sourceWidth > sourceHeight ? (long, short) : (short, long)
            (width, height) = bounds.size(width: sourceWidth, height: sourceHeight)
            fps = min(30, options.fps)
            bitrate = min(8_000, options.bitrate)
        }
    }

    var onFailure: ((Error) -> Void)?
    private weak var server: HostServer?
    private var options = HostOptions(["width": "1280", "height": "720"], forceViewOnly: true)
    private var stopped = false
    private var latest: (image: CVPixelBuffer, format: Format, timestamp: UInt64)?
    private var poolSize = CGSize.zero
    private var format: Format?
    private(set) var encoder: HostEncoder?
    private var encoderRetry: Task<Void, Never>?
    private var retryCount = 0
    private var pool: CVPixelBufferPool?
    private var poolFormat: OSType = 0
    private var transfer: ((CVPixelBuffer, CVPixelBuffer) -> OSStatus)?
    private var busy = false
    private var forceKeyframe = true
    private var needsAnnouncement = false
    private var retryLatest = false
    private var lastTimestamp: UInt64 = 0
    private var heartbeat: Task<Void, Never>?
    private var lastPong = DispatchTime.now().uptimeNanoseconds / 1_000_000
    private var rtt: UInt64 = 0
    private var bitrate = 0
    private var bytesSent = 0
    private var congested = false

    func connect(server: HostServer, options: HostOptions) {
        guard !stopped, self.server == nil, options.viewOnly else { return }
        self.server = server
        self.options = options
        lastPong = DispatchTime.now().uptimeNanoseconds / 1_000_000
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self else { return }
                self.tick()
            }
        }
        // A static display may have no further capture callbacks after pairing.
        if let latest {
            push(latest.image, orientation: latest.format.orientation, timestamp: latest.timestamp)
        }
    }

    func stop() {
        stopped = true
        clearFrame()
        heartbeat?.cancel()
        heartbeat = nil
        encoder = nil
        pool = nil
        transfer = nil
    }

    func clearFrame() {
        if let encoderRetry {
            encoderRetry.cancel()
            self.encoderRetry = nil
            busy = false
        }
        retryCount = 0
        retryLatest = false
        latest = nil
        format = nil
        requestKeyframe()
    }

    func requestKeyframe() { forceKeyframe = true }

    func handle(_ command: HostCommand) {
        guard heartbeat != nil else { return }
        switch command.type {
        case "request_keyframe", "fallback_h264": requestKeyframe()
        case "config": options.update(command)
        case "client_stats":
            if (command.decode_queue ?? 0) >= 2 { congested = true }
        case "pong":
            let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
            if let sent = command.ts_ms, sent <= now, now - sent < 15_000 {
                lastPong = now
                rtt = now - sent
            }
        default: break
        }
    }

    private func tick() {
        guard let server else { return stop() }
        let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
        guard now - lastPong < 15_000 else { return server.disconnect() }
        server.sendJSON(["type": "ping", "ts_ms": now])
        if !busy, let latest, forceKeyframe || retryLatest || latest.timestamp > lastTimestamp {
            submit(latest.image, next: latest.format, timestamp: latest.timestamp)
        }
        guard let encoder, let format else { return }
        server.sendJSON(["type": "telemetry", "actual_kbps": bytesSent * 8 / 1000, "rtt_ms": rtt])
        if options.automatic && (congested || bytesSent > 0) {
            let next = min(format.bitrate, options.nextBitrate(bitrate, congested: congested))
            if next != bitrate {
                bitrate = next
                encoder.setBitrate(next)
            }
        }
        bytesSent = 0
        congested = false
    }

    func push(_ image: CVPixelBuffer, orientation: CGImagePropertyOrientation, timestamp: UInt64) {
        guard !stopped, timestamp <= Int64.max else { return }
        let next = Format(image, orientation: orientation, options: options)
        // Keep only the newest owned frame. This also preserves a final still
        // change when the previous frame was in flight or rate limited.
        latest = nil
        do {
            let copy = try copyPixels(image, size: CGSize(width: next.width, height: next.height))
            latest = (copy, next, timestamp)
            guard server != nil else { return }
            let interval = UInt64(1_000_000 / next.fps)
            if next == format, !forceKeyframe, timestamp < lastTimestamp + interval { return }
            guard !busy else { congested = true; return }
            submit(copy, next: next, timestamp: timestamp)
        } catch { fail(error) }
    }

    private func submit(_ copy: CVPixelBuffer, next: Format, timestamp: UInt64) {
        do {
            if next != format {
                try configure(next)
                needsAnnouncement = true
            }
            guard let encoder else { return }
            busy = true
            retryLatest = false
            lastTimestamp = max(lastTimestamp + 1, timestamp)
            let force = forceKeyframe || needsAnnouncement
            forceKeyframe = false
            let id = encoder.id
            encoder.encode(copy, timestamp: lastTimestamp, force: force) { [weak self] result in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.heartbeat != nil, self.encoder?.id == id else { return }
                    // A pause invalidates even a frame already in the encoder.
                    guard self.format != nil else { self.busy = false; return }
                    switch result {
                    case .failure(is HostEncoder.DroppedFrame):
                        // Let the next sample or heartbeat retry the latest pixels.
                        self.busy = false
                        self.congested = true
                        self.retryLatest = true
                        if force { self.forceKeyframe = true }
                    case .failure(let error): self.handleEncoderError(error)
                    case .success(let frame):
                        if self.retryCount > 0 {
                            self.log.notice("Resumed H.264 encoding after \(self.retryCount) attempts")
                            self.retryCount = 0
                        }
                        self.send(frame, announce: self.needsAnnouncement)
                        self.needsAnnouncement = false
                    }
                }
            }
        } catch { handleEncoderError(error) }
    }

    // iOS can retire the foreground compression session while screen capture
    // continues. Keep the viewer and heartbeat alive, and retry the latest
    // owned image even if the Home Screen is already static.
    private func handleEncoderError(_ error: Error) {
        guard let failure = error as? HostEncoder.Failure, failure.canRecreateSession,
              retryCount < 6 else { return fail(error) }
        log.notice("Recreating screen encoder after VideoToolbox status \(failure.status)")
        encoder = nil
        format = nil
        forceKeyframe = true
        busy = true
        let delay = UInt64(50_000_000) << retryCount
        retryCount += 1
        encoderRetry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, !Task.isCancelled, !self.stopped else { return }
            self.encoderRetry = nil
            self.busy = false
            guard let latest = self.latest else { return }
            self.submit(latest.image, next: latest.format, timestamp: latest.timestamp)
        }
    }

    private func fail(_ error: Error) {
        stop()
        onFailure?(error)
    }

    private func configure(_ next: Format) throws {
        bitrate = next.bitrate
        if encoder?.width != next.width || encoder?.height != next.height || format?.fps != next.fps {
            // Release the previous hardware session before opening its replacement.
            encoder = nil
            encoder = try HostEncoder(width: next.width, height: next.height, fps: next.fps,
                                      bitrate: bitrate, hevc: false)
        } else {
            encoder?.setBitrate(bitrate)
        }
        format = next
    }

    private func copyPixels(_ image: CVPixelBuffer, size: CGSize) throws -> CVPixelBuffer {
        let pixelFormat: OSType
        if #available(iOS 16, *) {
            pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        } else {
            pixelFormat = CVPixelBufferGetPixelFormatType(image)
        }
        if poolSize != size || poolFormat != pixelFormat {
            pool = nil
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: Int(size.width), kCVPixelBufferHeightKey: Int(size.height),
                kCVPixelBufferPixelFormatTypeKey: pixelFormat,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess else {
                throw HostError("无法创建屏幕共享视频缓冲区")
            }
            poolSize = size
            poolFormat = pixelFormat
        }
        var buffer: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
            throw HostError("无法创建屏幕共享视频缓冲区")
        }
        if #available(iOS 16, *) {
            if transfer == nil {
                var session: VTPixelTransferSession?
                guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr,
                      let session else { throw HostError("无法创建屏幕共享转换会话") }
                // The closure owns the session until stop() releases it.
                transfer = { VTPixelTransferSessionTransferImage(session, from: $0, to: $1) }
            }
            guard transfer?(image, buffer) == noErr else { throw HostError("无法转换屏幕共享画面") }
        } else {
            try Self.scalePixels(image, to: buffer)
        }
        return buffer
    }

    // iOS 15 has no VTPixelTransferSession. Resize ReplayKit's NV12 planes
    // independently to avoid allocating an intermediate full-screen RGB image.
    nonisolated static func scalePixels(_ source: CVPixelBuffer, to target: CVPixelBuffer) throws {
        let error = HostError("无法转换屏幕共享画面")
        let format = CVPixelBufferGetPixelFormatType(source)
        guard format == CVPixelBufferGetPixelFormatType(target),
              CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { throw error }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(target, []) == kCVReturnSuccess else { throw error }
        defer { CVPixelBufferUnlockBaseAddress(target, []) }

        func buffer(_ image: CVPixelBuffer, plane: Int? = nil) -> vImage_Buffer {
            if let plane {
                return vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(image, plane),
                                     height: vImagePixelCount(CVPixelBufferGetHeightOfPlane(image, plane)),
                                     width: vImagePixelCount(CVPixelBufferGetWidthOfPlane(image, plane)),
                                     rowBytes: CVPixelBufferGetBytesPerRowOfPlane(image, plane))
            }
            return vImage_Buffer(data: CVPixelBufferGetBaseAddress(image),
                                 height: vImagePixelCount(CVPixelBufferGetHeight(image)),
                                 width: vImagePixelCount(CVPixelBufferGetWidth(image)),
                                 rowBytes: CVPixelBufferGetBytesPerRow(image))
        }

        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            var y = buffer(source, plane: 0), scaledY = buffer(target, plane: 0)
            var uv = buffer(source, plane: 1), scaledUV = buffer(target, plane: 1)
            guard vImageScale_Planar8(&y, &scaledY, nil, 0) == kvImageNoError,
                  vImageScale_CbCr8(&uv, &scaledUV, nil, 0) == kvImageNoError else { throw error }
        case kCVPixelFormatType_32BGRA:
            var input = buffer(source), output = buffer(target)
            guard vImageScale_ARGB8888(&input, &output, nil, 0) == kvImageNoError else { throw error }
        default:
            throw HostError("无法转换屏幕共享画面")
        }
    }

    private func send(_ frame: HostEncodedFrame, announce: Bool) {
        guard let server else { return stop() }
        if announce {
            guard let format, let codec = frame.codec else { return fail(HostError("没有收到屏幕共享关键帧")) }
            // EXIF describes how to display the unrotated video. Avoid another
            // full-size rotation buffer in the upload extension.
            server.sendJSON([
                "type": "hello", "platform": "ios", "view_only": true, "orientation": format.orientation.rawValue,
                "src_width": format.sourceWidth, "src_height": format.sourceHeight,
                "width": format.width, "height": format.height, "fps": format.fps,
                "bitrate_kbps": bitrate, "encoder": "VideoToolbox", "codec": codec, "codec_family": "H.264",
                "clipboard_enabled": false, "supports_text_input": false, "supports_terminal": false,
                "supports_privacy_screen": false
            ])
        }
        bytesSent += frame.packet.count
        server.sendVideo(frame.packet) { [weak self] in self?.busy = false }
    }
}
