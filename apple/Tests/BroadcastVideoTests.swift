import ImageIO
import VideoToolbox

/// Exercise the broadcast encoder through the real WebSocket and Annex B decoder.
@main
struct BroadcastVideoTests {
    // Exercise the iOS 15 scaler even when this suite runs on a newer Mac.
    static func checkScaling(_ format: OSType) throws {
        func makeBuffer(_ width: Int, _ height: Int) -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            let result = CVPixelBufferCreate(nil, width, height, format, nil, &buffer)
            guard result == noErr, let buffer else { preconditionFailure() }
            return buffer
        }
        let source = makeBuffer(120, 78)
        let target = makeBuffer(60, 38)
        let planar = CVPixelBufferIsPlanar(source)
        func check(_ buffer: CVPixelBuffer, fill: Bool) {
            precondition(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            for plane in 0..<(planar ? 2 : 1) {
                let data = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, plane) : CVPixelBufferGetBaseAddress(buffer)
                let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) : CVPixelBufferGetBytesPerRow(buffer)
                let rows = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
                let width = CVPixelBufferGetWidth(buffer) * (planar ? 1 : 4)
                let value = UInt8(64 + 96 * plane)
                if fill {
                    memset(data!, Int32(value), stride * rows)
                } else {
                    let lastPixel = data!.load(fromByteOffset: (rows - 1) * stride + width - 1, as: UInt8.self)
                    precondition(abs(Int(lastPixel) - Int(value)) <= 1)
                }
            }
        }
        check(source, fill: true)
        try BroadcastVideo.scalePixels(source, to: target)
        check(target, fill: false)
    }

    @MainActor static func main() async throws {
        try checkScaling(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        try checkScaling(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        try checkScaling(kCVPixelFormatType_32BGRA)
        let server = try HostServer(address: "127.0.0.1", secret: "test", hostname: "iPad")
        try await server.start()
        defer { server.stop() }
        let url = URL(string: "ws://127.0.0.1:\(server.streamPort)/stream?secret=test&codecs=hevc&view_only=1")!
        let socket = ViewerSocket(ViewerEndpoint(url)!, .stream)!
        defer { socket.close() }
        let video = BroadcastVideo()
        var connected = false
        var failure: Error?
        video.onFailure = { failure = $0 }
        var buffer: CVPixelBuffer?
        let result = CVPixelBufferCreate(nil, 720, 1280, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard result == noErr, let image = buffer else { preconditionFailure() }
        // The screen can be static when the user enters the six-digit code.
        video.push(image, orientation: .left, timestamp: 50_000)
        video.clearFrame()
        video.push(image, orientation: .up, timestamp: 100_000)
        server.onConnect = { [weak server] _, options in
            guard let server else { return }
            video.connect(server: server, options: options)
            connected = true
        }

        var headers = [[String: Any]]()
        var frames = [Data]()
        socket.open { message in
            switch message {
            case .string(let text):
                let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                if let json, json["type"] as? String == "hello" { headers.append(json) }
            case .data(let frame):
                precondition(!headers.isEmpty, "hello must precede the first frame")
                frames.append(frame)
            @unknown default: break
            }
        } disconnected: {}

        func wait(_ ready: () -> Bool) async throws {
            for _ in 0..<200 where !ready() {
                if let failure { throw failure }
                try await Task.sleep(for: .milliseconds(20))
            }
            precondition(ready(), "Timed out waiting for broadcast")
        }
        var decoder = ViewerVideo(hevc: false)
        try await wait { connected && frames.count == 1 }
        let hello = headers[0]
        precondition(hello["platform"] as? String == "ios" && hello["orientation"] as? Int == 1)
        precondition(hello["view_only"] as? Bool == true && hello["codec_family"] as? String == "H.264")
        for flag in ["clipboard_enabled", "supports_terminal", "supports_privacy_screen", "supports_text_input"] {
            precondition(hello[flag] as? Bool == false)
        }
        _ = try decoder.sample(frames[0])
        precondition(decoder.size == CGSize(width: 720, height: 1280))

        // Some devices rotate only the metadata while continuing to deliver portrait buffers.
        video.push(image, orientation: .right, timestamp: 200_000)
        try await wait { frames.count == 2 }
        precondition(headers.last?["orientation"] as? Int == 6 && frames[1][1] & 1 == 1)
        _ = try decoder.sample(frames[1])

        let config = #"{"type":"config","max_width":640,"max_height":360,"fps":20,"bitrate_kbps":1200}"#
        video.handle(try JSONDecoder().decode(HostCommand.self, from: Data(config.utf8)))
        video.push(image, orientation: .right, timestamp: 300_000)
        try await wait { frames.count == 3 }
        precondition(headers.last?["fps"] as? Int == 20 && headers.last?["bitrate_kbps"] as? Int == 1200)
        _ = try decoder.sample(frames[2])
        precondition(decoder.size == CGSize(width: 360, height: 640))

        video.push(image, orientation: .right, timestamp: 300_001)
        let refresh = #"{"type":"request_keyframe"}"#
        video.handle(try JSONDecoder().decode(HostCommand.self, from: Data(refresh.utf8)))
        video.push(image, orientation: .right, timestamp: 400_000)
        try await wait { frames.count == 4 }
        let sample = try decoder.sample(frames[3])
        precondition(frames[3][1] & 1 == 1 && sample.presentationTimeStamp.value == 400_000)

        video.requestKeyframe()
        try await wait { frames.count == 5 }
        precondition(frames[4][1] & 1 == 1)
        video.clearFrame()
        video.requestKeyframe()
        try await Task.sleep(for: .milliseconds(1100))
        precondition(frames.count == 5, "Resent a frame after capture was paused")

        // The first frame after the system resumes capture must be decodable
        // on the same connection, even if the device rotated while paused.
        video.push(image, orientation: .left, timestamp: 500_000)
        try await wait { frames.count == 6 }
        precondition(headers.last?["orientation"] as? Int == 8 && frames[5][1] & 1 == 1)
        var resumed = ViewerVideo(hevc: false)
        let first = try resumed.sample(frames[5])
        precondition(first.presentationTimeStamp.value == 500_000)

        // iOS can invalidate the hardware encoder on the way to the Home Screen
        // while ScreenCaptureKit and the viewer's socket both remain active.
        let headerCount = headers.count
        guard let foreground = video.encoder else { preconditionFailure("Missing foreground encoder") }
        foreground.invalidate()
        video.push(image, orientation: .left, timestamp: 600_000)
        try await wait { frames.count == 7 }
        precondition(video.encoder !== foreground && headers.count == headerCount + 1)
        precondition(frames[6][1] & 1 == 1 && headers.last?["orientation"] as? Int == 8)
        var background = ViewerVideo(hevc: false)
        let keyframe = try background.sample(frames[6])
        precondition(keyframe.presentationTimeStamp.value >= 600_000)
        video.push(image, orientation: .left, timestamp: 700_000)
        try await wait { frames.count == 8 }
        _ = try background.sample(frames[7])

        // Stopping while VideoToolbox is being reacquired must cancel the
        // queued retry, including its copy of the most recent screen image.
        video.encoder?.invalidate()
        video.push(image, orientation: .left, timestamp: 800_000)
        try await wait { video.encoder == nil }
        video.stop()
        video.push(image, orientation: .left, timestamp: 900_000)
        try await Task.sleep(for: .milliseconds(150))
        precondition(frames.count == 8 && video.encoder == nil && failure == nil)
        print("Broadcast video tests passed")
    }
}
