import VideoToolbox
import AVFoundation
import Foundation
import AppKit

// xcrun swiftc apple/Sources/Viewer/*.swift apple/Tests/ViewerTests.swift -o /tmp/ViewerTests && /tmp/ViewerTests
@main
struct ViewerTests {
    @MainActor
    static func main() async throws {
        try await video()
        decodeFailures()
        renderPressure()
        try await recognition()
        input()
        viewport()
        mouseViewport()
        pointerPosition()
        localCursor()
        viewOnlyCursor()
        hostPointerMotion()
        keyboardViewport()
        modifiedClicks()
        textFocus()
        textInput()
        commandShortcuts()
        channels()
        lanChannels()
        lanQuality()
        viewOnly()
        mobileSharing()
        print("Viewer tests passed")
    }

    static func renderPressure() {
        var pressure = ViewerRenderPressure()
        for _ in 0..<12 {
            precondition(pressure.canEnqueue(ready: false))
            precondition(pressure.canEnqueue(ready: true), "Separated stalls must not accumulate")
        }
        precondition(pressure.report(ready: true) == 0, "Do not report a recovered renderer as backed up")
        for _ in 0..<3 { precondition(pressure.canEnqueue(ready: false)) }
        precondition(pressure.report(ready: false) > 0)
        precondition(!pressure.canEnqueue(ready: false), "The reporting timer must not hide sustained backpressure")
        pressure.flushed()
        precondition(pressure.canEnqueue(ready: false), "A flush must start a fresh streak")
        precondition(pressure.report(ready: true) == 4, "Report a burst even if the renderer recovered before sampling")
        precondition(pressure.report(ready: true) == 0)
    }

    @MainActor
    static func decodeFailures() {
        let stream = URL(string: "ws://127.0.0.1:48191/stream?secret=x")!
        let viewer = ViewerSession(url: stream)
        let other = ViewerSession(url: stream)
        var count = 0
        let subscription = viewer.decodeFailures.sink { _ in count += 1 }
        defer { subscription.cancel() }
        let name = AVSampleBufferVideoRenderer.didFailToDecodeNotification
        NotificationCenter.default.post(name: name, object: other.layer.sampleBufferRenderer)
        precondition(count == 0, "A decode failure in another viewer must not reset this stream")
        NotificationCenter.default.post(name: name, object: viewer.layer.sampleBufferRenderer)
        precondition(count == 1, "Decode failure must reach the active viewer")
    }

    @MainActor
    static func video() async throws {
        var pixels: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 32, 16, kCVPixelFormatType_32BGRA, nil, &pixels) == noErr)
        let rotated = await ViewerSnapshot.capture(pixels!, orientation: .right)
        precondition(rotated?.image.width == 16 && rotated?.image.height == 32)

        // Single 64 × 64 blue IDR frames encoded with libx264 / libx265, no SEI.
        let vectors = [
            "AAAAAWdkAAqs2UQmwEQAAAMABAAAAwAIPEiWWAAAAAFo6+PLIsAAAAFliIQAFf/+7M9+BTcgPIv1lAh0tW5145jTpoV06HSGEhWxQC3qkkzD",
            "AAAAAUABDAH//wFgAAADAJAAAAMAAAMAHpWYCQAAAAFCAQEBYAAAAwCQAAADAAADAB6gIIEFllZpJMrwFoCAAAADAIAAAAMAhAAAAAFEAcFytCJAAAABKAGvE4DlMlH/+Myiv+K7V/BR0AIX4A=="
        ]
        let header = Data([1, 1, 64, 0, 64, 0, 2, 0, 0, 0, 1, 0, 0, 0])
        for (index, vector) in vectors.enumerated() {
            var decoder = ViewerVideo(hevc: index == 1)
            let wire = header + Data(base64Encoded: vector)!
            var delta = wire
            delta[1] = 0
            precondition((try? decoder.sample(delta)) == nil, "Delta before sync")
            precondition((try? decoder.sample(header)) == nil, "Missing payload")
            precondition((try? decoder.sample(header + [0, 0, 1])) == nil, "Truncated NAL")
            precondition((try? decoder.sample(header + [66] + Data(base64Encoded: vector)!)) == nil, "Garbage prefix")
            // Exercise the same background preparation and codec state used by the socket reader.
            let layer = AVSampleBufferDisplayLayer()
            let processor = ViewerVideoProcessor(hevc: index == 1, layer: layer)
            let frame = try await processor.prepare(wire)
            precondition(frame.size == CGSize(width: 64, height: 64))
            let sample = frame.sample
            let next = try await processor.prepare(delta)
            precondition(next.sample.sampleAttachments[0][.notSync] as? Bool == true)
            processor.flush(resetTo: index == 1, removeImage: true)
            let stale = try? await processor.prepare(delta)
            precondition(stale == nil, "A new stream must not reuse the previous stream's parameter sets")
            precondition(sample.presentationTimeStamp == CMTime(value: 4_294_967_298, timescale: 1_000_000))
            precondition(sample.formatDescription?.mediaSubType == (index == 0 ? .h264 : .hevc))
            precondition(sample.sampleAttachments[0][.displayImmediately] as? Bool == true)
            let snapshot = await ViewerSnapshot.decode(sample)
            precondition(snapshot?.image.width == 64 && snapshot?.image.height == 64)
            var session: VTDecompressionSession?
            let created = VTDecompressionSessionCreate(allocator: nil, formatDescription: sample.formatDescription!,
                                                       decoderSpecification: nil, imageBufferAttributes: nil,
                                                       outputCallback: nil, decompressionSessionOut: &session)
            precondition(created == noErr)
            defer { VTDecompressionSessionInvalidate(session!) }
            let dimensions: CGSize = await withCheckedContinuation { completion in
                let status = VTDecompressionSessionDecodeFrame(session!, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
                    status, _, frame, _, _ in
                    precondition(status == noErr && frame != nil)
                    completion.resume(returning: CGSize(width: CVPixelBufferGetWidth(frame!),
                                                       height: CVPixelBufferGetHeight(frame!)))
                }
                precondition(status == noErr)
            }
            precondition(dimensions == CGSize(width: 64, height: 64))
        }
    }

    @MainActor
    static func recognition() async throws {
        let image = NSImage(size: NSSize(width: 720, height: 320))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 62), .foregroundColor: NSColor.black]
        ("HELLO 12345" as NSString).draw(at: CGPoint(x: 32, y: 207), withAttributes: style)
        ("WORLD 67890" as NSString).draw(at: CGPoint(x: 32, y: 30), withAttributes: style)
        image.unlockFocus()
        let snapshot = ViewerSnapshot(image: image.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
        let all = try await snapshot.recognize(.null)
        let top = try await snapshot.recognize(CGRect(x: 0, y: 0, width: 1, height: 0.5))
        precondition(all.contains("HELLO") && all.contains("WORLD"))
        precondition(top.contains("HELLO") && !top.contains("WORLD"))
    }

    static func input() {
        let screen = CGSize(width: 1920, height: 1080)
        let canvas = CGRect(x: 0, y: 0, width: 320, height: 360)
        precondition(ViewerInput.normalized(.init(x: 160, y: 45), in: canvas, video: screen) == nil)
        let point = ViewerInput.normalized(.init(x: 160, y: 135), in: canvas, video: screen)!
        precondition(ViewerInput.button(2, down: true, at: point) == Data([0x11,2,1,0,0,0,63,0,0,128,62]))
        let cropped = ViewerInput.normalized(.init(x: 500, y: 0), in: canvas, video: screen, clamp: true)
        precondition(cropped == CGPoint(x: 1, y: 0))
        precondition(ViewerInput.wheel(x: 120, y: -120) == Data([0x12,120,0,136,255]))
        precondition(ViewerKey(vk: 0x25).packet(down: true) == Data([0x13,37,0,1,1]))
        precondition(ViewerKey.ascii("?")?.vk == 0xbf && ViewerKey.ascii("?")?.shift == true)
        precondition(ViewerKey.ascii("a")?.vk == 65 && ViewerKey.ascii("a")?.shift == false)
        for code in 32...126 { precondition(ViewerKey.ascii(Character(UnicodeScalar(code)!)) != nil) }
        #if os(macOS)
        precondition(ViewerKey.macKeyCode(vk: 0x0d, extended: true) == 76)
        precondition(ViewerKey.macKeyCode(vk: 0x11, extended: false) == 59)
        precondition(ViewerKey.macKeyCodes[0] == 65 && ViewerKey.macKeyCodes[124] == 39)
        #endif
    }

    static func viewport() {
        let video = CGSize(width: 1920, height: 1080)
        let screen = CGRect(x: 0, y: 0, width: 320, height: 600)
        var view = ViewerViewport()
        precondition(view.normalized(.zero) == nil)
        view.layout(in: screen, video: video)
        precondition(view.frame == CGRect(x: 0, y: 210, width: 320, height: 180))
        precondition(view.normalized(CGPoint(x: 80, y: 200)) == nil)
        let cursor = CGPoint(x: 0.75, y: 0.5)
        precondition(view.clickPoint(at: CGPoint(x: 80, y: 200), cursor: cursor) == cursor)
        precondition(view.clickPoint(at: CGPoint(x: 80, y: 255), cursor: cursor) == CGPoint(x: 0.25, y: 0.25))
        view.pan(by: CGPoint(x: 10, y: -90))
        let anchor = CGPoint(x: 80, y: 165)
        let quarter = CGPoint(x: 0.25, y: 0.25)
        precondition(view.normalized(anchor) == quarter)
        view.pinch(by: 2, at: anchor)
        precondition(view.frame == CGRect(x: -80, y: 75, width: 640, height: 360))
        precondition(view.normalized(anchor) == quarter && view.location(of: quarter) == anchor)
        let moved = view.movePointer(from: quarter, by: CGPoint(x: 30, y: -20))
        precondition(view.location(of: moved) == CGPoint(x: 110, y: 145))
        let edge = view.movePointer(from: quarter, by: CGPoint(x: -500, y: 900))
        precondition(view.location(of: edge) == CGPoint(x: 0, y: 435))
        view.pan(by: CGPoint(x: -1000, y: 1000))
        precondition(view.frame == CGRect(x: -320, y: 240, width: 640, height: 360))
        precondition(view.normalized(.zero, clamp: true) == CGPoint(x: 0.5, y: 0))
        let corner = CGPoint(x: 0.9, y: 0.9)
        view.layout(in: CGRect(x: 0, y: 0, width: 320, height: 220), video: video, focus: corner)
        precondition(CGRect(x: 0, y: 0, width: 320, height: 220).contains(view.location(of: corner)))
        view.pinch(by: 100, at: .zero)
        precondition(view.frame.size == CGSize(width: 1600, height: 900))
        view.pinch(by: 0.001, at: .zero)
        precondition(view.frame.size == CGSize(width: 320, height: 180))
        view.reset()
        precondition(view.frame == CGRect(x: 0, y: 20, width: 320, height: 180))
        view.layout(in: CGRect(x: 0, y: 0, width: 800, height: 360), video: video)
        view.pinch(by: 0.8, at: CGPoint(x: 400, y: 180))
        precondition(view.frame == CGRect(x: 80, y: 0, width: 640, height: 360))
        view.layout(in: screen, video: .zero)
        precondition(view.normalized(.zero, clamp: true) == nil)
    }

    static func mouseViewport() {
        let screen = CGRect(x: 0, y: 0, width: 320, height: 180)
        let center = CGPoint(x: 0.5, y: 0.5)
        var view = ViewerViewport()
        view.layout(in: screen, video: CGSize(width: 1920, height: 1080))
        let delta = CGPoint(x: 40, y: -22.5)
        let normal = view.movePointer(from: center, by: delta)
        precondition(view.location(of: normal) == CGPoint(x: 200, y: 67.5))
        view.pinch(by: 2, at: CGPoint(x: 160, y: 90))
        let zoomed = view.frame
        let moved = view.movePointer(from: center, by: delta)
        precondition(view.location(of: moved) == CGPoint(x: 200, y: 67.5) && view.frame == zoomed,
                     "Swipes must stay 1:1 at 2x zoom")
        let fine = view.movePointer(from: moved, by: CGPoint(x: -1, y: 1))
        precondition(view.location(of: fine) == CGPoint(x: 199, y: 68.5), "Continue from the last pointer position")

        let nearEdge = view.normalized(CGPoint(x: 310, y: 170))!
        precondition(view.movePointer(from: nearEdge, by: .zero) == nearEdge)
        precondition(view.frame == zoomed, "A stationary pointer must not undo a manual pan")
        let target = view.movePointer(from: nearEdge, by: CGPoint(x: 1, y: 1))
        let cursor = view.location(of: target)
        precondition(cursor.x == 310 && cursor.y == 170, "Edge following must not push the pointer backwards")
        precondition(view.frame.size == zoomed.size && view.frame.contains(screen))
        precondition(target == CGPoint(x: 471.0 / 640, y: 261.0 / 360),
                     "Panning must preserve the remote pointer position")
        let lower = view.movePointer(from: center, by: CGPoint(x: 1000, y: 1000))
        precondition(lower == CGPoint(x: 1, y: 1) && view.frame.contains(screen))
        let upper = view.movePointer(from: center, by: CGPoint(x: -1000, y: -1000))
        precondition(upper == .zero && view.frame.contains(screen))
    }

    @MainActor static func pointerPosition() {
        let viewer = ViewerSession(url: URL(string: "ws://127.0.0.1:48191/stream?secret=x")!)
        viewer.receiveControl(#"{"type":"hello","clipboard_enabled":false}"#)
        defer { viewer.stop() }
        viewer.requestPointerPosition()
        viewer.receiveControl(#"{"type":"pointer_position","id":1,"x":1440,"y":270,"width":1920,"height":1080}"#)
        precondition(viewer.position == CGPoint(x: 0.75, y: 0.25), "Start at the host cursor")
        viewer.requestPointerPosition()
        viewer.receiveControl(#"{"type":"pointer_position","id":2,"x":6,"y":0,"width":0,"height":720}"#)
        precondition(viewer.position == CGPoint(x: 0.75, y: 0.25))
        viewer.move(CGPoint(x: 0.8, y: 0.3))
        viewer.receiveControl(#"{"type":"pointer_position","id":2,"x":0,"y":0,"width":1280,"height":720}"#)
        precondition(viewer.position == CGPoint(x: 0.8, y: 0.3), "Ignore replies overtaken by local input")
    }

    @MainActor static func localCursor() {
        let viewer = ViewerSession(url: URL(string: "ws://127.0.0.1:48191/stream?secret=x")!)
        viewer.receiveControl(#"{"type":"hello","platform":"macos","clipboard_enabled":false,"local_cursor":true,"cursor_in_video":false}"#)
        precondition(!viewer.showsLocalPointer, "Wait for a real cursor position")
        var redraws = 0
        viewer.onPointerChanged = { redraws += 1 }
        viewer.receiveControl(#"{"type":"pointer_position","id":1,"x":250,"y":100,"width":1000,"height":500}"#)
        precondition(viewer.showsLocalPointer && viewer.position == CGPoint(x: 0.25, y: 0.2))
        viewer.move(.zero)
        viewer.move(CGPoint(x: 0.4, y: 0.7))
        precondition(redraws == 3 && viewer.position == CGPoint(x: 0.4, y: 0.7), "Draw each local move, even if sends coalesce")
        viewer.receiveControl(#"{"type":"cursor_state","cursor_in_video":true}"#)
        precondition(!viewer.showsLocalPointer, "Never paint a second cursor")
        viewer.receiveControl(#"{"type":"telemetry","fps":60,"target_kbps":16000,"actual_kbps":4000,"encode_peak_ms":8,"video_ack_peak_ms":110,"rtt_ms":4}"#)
        precondition(viewer.hostFPS == 60 && viewer.targetKbps == 16000 && viewer.kbps == 4000 && viewer.incomingKbps == 0)
        precondition(viewer.encodePeakMS == 8 && viewer.videoAckPeakMS == 110 && viewer.rtt == 4)
        viewer.receiveControl(#"{"type":"telemetry","fps":0,"actual_kbps":0}"#)
        precondition(viewer.videoAckPeakMS == nil && viewer.encodePeakMS == nil, "Idle intervals have no latency sample")
        viewer.stop()
        precondition(!viewer.showsLocalPointer && viewer.hostFPS == nil && viewer.targetKbps == nil)
    }

    @MainActor static func viewOnlyCursor() {
        let stream = URL(string: "ws://127.0.0.1:48191/stream?secret=x&view_only=1&route=relay")!
        let viewer = ViewerSession(url: stream)
        defer { viewer.stop() }
        viewer.receiveControl(#"{"type":"hello","local_cursor":true,"cursor_in_video":false}"#)
        precondition(!viewer.canControl && !viewer.showsLocalPointer)
        viewer.receiveControl(#"{"type":"pointer_position","id":1,"follow":true,"x":30,"y":10,"width":100,"height":50}"#)
        precondition(viewer.showsLocalPointer && viewer.position == CGPoint(x: 0.3, y: 0.2),
                     "A read-only desktop must show the host cursor")
        viewer.move(.zero)
        viewer.click(0, at: .zero)
        precondition(viewer.position == CGPoint(x: 0.3, y: 0.2) && !viewer.canControl)
        viewer.receiveControl(#"{"type":"pointer_position","id":1,"follow":true,"x":80,"y":20,"width":100,"height":50}"#)
        precondition(viewer.position == CGPoint(x: 0.8, y: 0.4))
        viewer.receiveControl(#"{"type":"cursor_state","cursor_in_video":true}"#)
        precondition(!viewer.showsLocalPointer)
        viewer.receiveControl(#"{"type":"hello","platform":"ios","local_cursor":true,"cursor_in_video":false}"#)
        viewer.receiveControl(#"{"type":"pointer_position","id":2,"follow":true,"x":10,"y":5,"width":100,"height":50}"#)
        precondition(!viewer.showsLocalPointer && viewer.position == CGPoint(x: 0.8, y: 0.4),
                     "Phone broadcasts never have a mouse cursor")
    }

    @MainActor static func hostPointerMotion() {
        let viewer = ViewerSession(url: URL(string: "ws://192.168.1.2:48191/stream?route=lan&secret=x")!)
        defer { viewer.stop() }
        viewer.receiveControl(#"{"type":"hello","platform":"macos","local_cursor":true,"cursor_in_video":false}"#)
        func sample(_ id: Int, _ x: Int) {
            viewer.receiveControl(#"{"type":"pointer_position","id":\#(id),"follow":true,"x":\#(x),"y":50,"width":100,"height":100}"#)
        }
        sample(1, 10)
        sample(1, 20)
        sample(1, 30)
        precondition(viewer.showsLocalPointer && viewer.position.x == 0.3,
                     "Follow successive Mac mouse moves without another query or video frame")
        viewer.move(.zero, force: true)
        sample(1, 40)
        precondition(viewer.position == .zero, "A delayed Mac sample must not undo local input")
        viewer.requestPointerPosition()
        sample(2, 50)
        sample(1, 60)
        precondition(viewer.position.x == 0.5, "Only the latest subscription can advance the pointer")
        viewer.releaseInput()
        sample(2, 65)
        precondition(viewer.position.x == 0.65, "Keyboard focus changes must not interrupt active tracking")
        viewer.receiveControl(#"{"type":"cursor_state","cursor_in_video":true}"#)
        sample(2, 70)
        precondition(!viewer.showsLocalPointer && viewer.position.x == 0.65)
    }

    static func keyboardViewport() {
        let screen = CGRect(x: 0, y: 0, width: 800, height: 360)
        let video = CGSize(width: 1920, height: 1080)
        var view = ViewerViewport()
        view.layout(in: screen, video: video)
        let original = view.frame
        let field = CGPoint(x: 0.75, y: 0.875)
        view.layout(in: screen, video: video, focus: field, visibleBottom: 140)
        precondition(view.frame.size == original.size && view.frame.minX == original.minX)
        let target = view.location(of: field)
        precondition(target.y > 0 && target.y < 140 && view.normalized(target) == field)
        view.layout(in: screen, video: video)
        precondition(view.frame == original, "Dismissing the keyboard must undo its automatic pan")

        view.pinch(by: 2, at: CGPoint(x: 400, y: 180))
        view.pan(by: CGPoint(x: 90, y: -30))
        let zoomed = view.frame
        let upper = CGPoint(x: 0.5, y: 0.375)
        view.layout(in: screen, video: video, focus: upper, visibleBottom: 140)
        precondition(view.frame == zoomed, "A visible field must not move when the keyboard appears")
        view.pan(by: CGPoint(x: 0, y: -1000))
        precondition(view.frame.maxY <= 140, "The bottom of the desktop must be reachable while typing")
        view.layout(in: screen, video: video, focus: upper, visibleBottom: 140)
        precondition(view.frame.maxY <= 140, "Layout updates must not undo a manual pan")
        view.layout(in: screen, video: video)
        precondition(view.frame.size == zoomed.size && view.frame.maxY == screen.maxY)

        let portrait = CGRect(x: 0, y: 0, width: 320, height: 600)
        view.layout(in: portrait, video: video)
        view.reset()
        let centered = view.frame
        view.layout(in: portrait, video: video, focus: upper, visibleBottom: 340)
        precondition(view.frame == centered, "Keep a visible field still even when the keyboard covers the letterbox")
    }

    @MainActor static func modifiedClicks() {
        let viewer = ViewerSession(url: URL(string: "ws://127.0.0.1:48191/stream?secret=x")!)
        viewer.receiveControl(#"{"type":"hello","clipboard_enabled":false}"#)
        defer { viewer.stop() }
        let shift = ViewerKey(vk: 0xa0)
        let control = ViewerKey(vk: 0xa3)
        precondition(!viewer.hasHeldKeys)
        viewer.key(shift, down: true)
        viewer.key(control, down: true)
        viewer.key(shift, down: false)
        precondition(viewer.hasHeldKeys, "Modified clicks must not wait past a pending key release")
        viewer.releaseInput()
        precondition(!viewer.hasHeldKeys)
    }

    @MainActor static func textFocus() {
        let viewer = ViewerSession(url: URL(string: "ws://127.0.0.1:48191/stream?secret=x")!)
        viewer.receiveControl(#"{"type":"hello","supports_text_input":true,"clipboard_enabled":false}"#)
        defer { viewer.stop() }
        viewer.receiveControl(#"{"type":"text_focus","id":1,"editable":true}"#)
        precondition(!viewer.keyboardVisible, "Unsolicited focus must not open the keyboard")
        viewer.click(0, at: .zero)
        viewer.click(0, at: .zero)
        viewer.receiveControl(#"{"type":"text_focus","id":1,"editable":true}"#)
        precondition(!viewer.keyboardVisible, "The last tap wins")
        viewer.receiveControl(#"{"type":"text_focus","id":2,"editable":true}"#)
        precondition(viewer.keyboardVisible)
        viewer.click(0, at: .zero)
        viewer.setKeyboard(false)
        viewer.receiveControl(#"{"type":"text_focus","id":3,"editable":true}"#)
        precondition(!viewer.keyboardVisible, "Manual dismissal cancels an outstanding request")
        viewer.click(0, at: .zero)
        viewer.click(2, at: .zero)
        viewer.receiveControl(#"{"type":"text_focus","id":4,"editable":true}"#)
        precondition(!viewer.keyboardVisible)
        viewer.setKeyboard(true)
        precondition(viewer.keyboardVisible)
        viewer.receiveControl(#"{"type":"hello","view_only":true}"#)
        viewer.setKeyboard(true)
        precondition(!viewer.keyboardVisible, "View-only sessions must never show the keyboard")
    }

    static func textInput() {
        let keyboard = ViewerKeyboard()
        let prefix = String(repeating: "中", count: 341)
        precondition(keyboard.textPackets(prefix + "🪁\t好") == [
            Data([0x16]) + Data(prefix.utf8), Data([0x16]) + Data("🪁".utf8),
            Data([0x13, 9, 0, 1, 0]), Data([0x13, 9, 0, 0, 0]),
            Data([0x16]) + Data("好".utf8)
        ])
        precondition(keyboard.textPackets("a\u{0}b") == nil)
        precondition(keyboard.textPackets("a\u{7f}") == nil)
        precondition(keyboard.textPackets("") == [])
        precondition(!ViewerFeatures([:]).textInput)
        precondition(ViewerFeatures(["supports_text_input": true]).textInput)
        precondition(!ViewerFeatures(["supports_text_input": true], viewOnly: true).textInput)
    }

    static func commandShortcuts() {
        let windows = ViewerFeatures(["encoder": "Media Foundation"])
        let mac = ViewerFeatures(["platform": "macos"])
        precondition(windows.windowsHost && ViewerFeatures([:]).windowsHost)
        precondition(!mac.windowsHost && !ViewerFeatures(["encoder": "VideoToolbox"]).windowsHost)
        precondition(ViewerFeatures(["platform": "windows", "encoder": "VideoToolbox"]).windowsHost)

        let controlDown = Data([0x13, 0xa2, 0, 1, 0]), controlUp = Data([0x13, 0xa2, 0, 0, 0])
        let leftDown = Data([0x13, 0x5b, 0, 1, 1]), leftUp = Data([0x13, 0x5b, 0, 0, 1])
        let rightDown = Data([0x13, 0x5c, 0, 1, 1]), rightUp = Data([0x13, 0x5c, 0, 0, 1])
        let copyDown = Data([0x13, 67, 0, 1, 0]), copyUp = Data([0x13, 67, 0, 0, 0])
        let c = ViewerKey(vk: 67)
        var keys = ViewerKeyboard()
        for command: UInt16 in [0x5b, 0x5c] {
            precondition(keys.command(command, active: true, windows: true).isEmpty)
            for (code, letter) in [(8, 67), (7, 88), (9, 86), (8, 67)] {
                let key = ViewerKey(vk: ViewerKey.macKeyCodes[UInt16(code)]!)
                let packets = keys.macDown(key, flags: .command, equivalent: code != 7, windows: true)
                precondition(packets == [controlDown, Data([0x13, UInt8(letter), 0, 1, 0]),
                                         Data([0x13, UInt8(letter), 0, 0, 0]), controlUp])
                precondition(keys.key(key, down: false).isEmpty)
            }
            precondition(keys.command(command, active: false, windows: true).isEmpty)
            precondition(keys.releaseAll().isEmpty)
        }
        // Preserve native Mac shortcuts, standalone Win, modified shortcuts and Win+R.
        precondition(keys.command(0x5c, active: true, windows: false) == [rightDown])
        precondition(keys.macDown(c, flags: .command, equivalent: true, windows: false) == [copyDown, copyUp])
        precondition(keys.command(0x5c, active: false, windows: false) == [rightUp])
        precondition(keys.command(0x5b, active: true, windows: true).isEmpty)
        precondition(keys.command(0x5b, active: false, windows: true) == [leftDown, leftUp])
        precondition(keys.command(0x5b, active: true, windows: true).isEmpty)
        let shifted = keys.macDown(c, flags: [.command, .shift], equivalent: true, windows: true)
        precondition(shifted == [leftDown, copyDown, copyUp])
        precondition(keys.command(0x5b, active: false, windows: true) == [leftUp])
        precondition(keys.command(0x5c, active: true, windows: true).isEmpty)
        let r = ViewerKey(vk: 82)
        precondition(keys.macDown(r, flags: .command, equivalent: false, windows: true) == [rightDown, Data([19,82,0,1,0])])
        precondition(keys.key(r, down: false) == [Data([19,82,0,0,0])])
        precondition(keys.releaseAll() == [rightUp])
        precondition(keys.command(0x5b, active: true, windows: true).isEmpty)
        precondition(keys.releaseAll().isEmpty)
        precondition(keys.command(0x5b, active: false, windows: true).isEmpty)
    }

    static func channels() {
        let url = URL(string: "ws://127.0.0.1:10912/stream?secret=a%2Bb%26x&controller=user&fps=45&bitrate=8000")!
        let endpoint = ViewerEndpoint(url)!
        let token = UUID()
        precondition(endpoint.url(.control(token)).absoluteString ==
                     "ws://127.0.0.1:10912/control?secret=a%2Bb%26x&control_token=\(token.uuidString)")
        precondition(endpoint.streamRequestURL.absoluteString == url.absoluteString + "&split_control=1&video_ack=1")
        let duplicate = URL(string: url.absoluteString + "&video_ack=0&split_control=1&video_ack=1")!
        precondition(ViewerEndpoint(duplicate)?.streamRequestURL == endpoint.streamRequestURL)
        precondition(endpoint.url(.clipboard).absoluteString == "ws://127.0.0.1:10912/clipboard?secret=a%2Bb%26x")
        precondition(endpoint.url(.terminal).absoluteString == "ws://127.0.0.1:10912/terminal?secret=a%2Bb%26x")
        precondition(ViewerEndpoint(URL(string: "ws://127.0.0.1:1/stream?controller=foo")!) == nil)
        precondition(ViewerEndpoint(URL(string: "ws://foo@127.0.0.1:1/stream?secret=1")!) == nil)
        precondition(ViewerEndpoint(URL(string: "https://127.0.0.1:1/stream?secret=1")!) == nil)
        precondition(ViewerEndpoint(URL(string: "ws://192.0.2.11:1/stream?secret=1")!) == nil)
        precondition(ViewerEndpoint(URL(string: "ws://127.0.0.1:1/stream?secret=1&secret=2")!) == nil)
        let legacy = ViewerFeatures([:])
        precondition(legacy.terminal && legacy.privacyScreen)
        let limited = ViewerFeatures(["supports_terminal": false, "supports_privacy_screen": false])
        precondition(!limited.terminal && !limited.privacyScreen)
        var config = ViewerConfig(url)
        let auto = config.message
        precondition(auto["user_res_locked"] as? Bool == false && auto["fps"] as? Int == 45)
        config.resolution = .init(width: 1280, height: 720)
        config.quality = .smooth
        let manual = config.message
        precondition(manual["max_width"] as? Int == 1280 && manual["max_height"] as? Int == 720)
        precondition(manual["auto_abr"] as? Bool == false && manual["user_res_locked"] as? Bool == true)
        precondition(manual["fps"] as? Int == 30 && manual["bitrate_kbps"] as? Int == 1200)
        precondition(ClipboardChannel.hash("text", Data("abc".utf8)) ==
            "4ca8ae4f353a7a779caa4e3f1e0b0c86d1c79fda8d9ef05999e6f7dc071e76d7")
    }

    static func lanChannels() {
        for host in ["192.168.1.3", "10.0.0.7", "172.16.0.1", "172.31.255.1"] {
            let base = "ws://\(host):48191"
            let stream = URL(string: base + "/stream?secret=a%2Bb%26x&route=lan&rtt_ms=1.25&controller=Desktop")!
            guard let endpoint = ViewerEndpoint(stream) else { preconditionFailure("Rejected LAN peer \(host)") }
            precondition(endpoint.isLAN && endpoint.measuredRTT == 1.25)
            precondition(endpoint.url(.stream) == stream)
            precondition(endpoint.url(.clipboard).absoluteString == base + "/clipboard?secret=a%2Bb%26x")
            precondition(endpoint.url(.terminal).absoluteString == base + "/terminal?secret=a%2Bb%26x")
        }
        for host in ["10.144.1.2", "172.15.1.3", "172.32.1.3", "169.254.0.1", "100.64.1.2", "8.8.8.8",
                     "127.0.0.2", "192.168.1.3.example.com", "192.168.01.3", "192.168.1.256", "10.2",
                     "192%2E168.1.3", "[::ffff:192.168.1.3]", "somebody@192.168.0.1"] {
            precondition(ViewerEndpoint(URL(string: "ws://\(host):48191/stream?secret=x&route=lan")!) == nil, host)
        }
        for query in ["secret=x", "secret=x&route=p2p", "secret=x&route=relay", "secret=x&route=lan&route=relay",
                      "route=lan", "route=lan&secret=", "route=lan&secret=x&%73ecret=y", "secret=x&route=lan#test"] {
            precondition(ViewerEndpoint(URL(string: "ws://192.168.0.2:48191/stream?\(query)")!) == nil, query)
        }
        for route in ["p2p", "relay"] {
            let peer = ViewerEndpoint(URL(string: "ws://127.0.0.1:1111/stream?secret=x&route=\(route)&rtt_ms=NaN")!)
            precondition(peer?.isLAN == false && peer?.measuredRTT == nil)
        }
    }

    static func lanQuality() {
        let base = "ws://192.168.2.3:48191/stream?secret=x&route=lan"
        var config = ViewerConfig(URL(string: base)!)
        precondition(config.message["auto_abr"] as? Bool == true && config.message["fps"] as? Int == 60)
        precondition(config.message["bitrate_kbps"] as? Int == 35_000)
        let manual = ViewerConfig(URL(string: base + "&bitrate=35000&fps=60&abr=0")!)
        precondition(manual.message["bitrate_kbps"] as? Int == 35_000)
        precondition(manual.message["auto_abr"] as? Bool == false)
        config = ViewerConfig(URL(string: base + "&bitrate=6000&abr=1")!)
        config.resolution = CGSize(width: 1280, height: 720)
        config.quality = manual.quality
        precondition(config.message["max_width"] as? Int == 0 && config.message["max_height"] as? Int == 0)
        precondition(config.message["fps"] as? Int == 60 && config.message["bitrate_kbps"] as? Int == 35_000)
        config.quality = .automatic
        precondition(config.message["auto_abr"] as? Bool == true && config.message["bitrate_kbps"] as? Int == 6000)
    }

    @MainActor
    static func mobileSharing() {
        let stream = URL(string: "ws://127.0.0.1:48191/stream?secret=x&route=p2p")!
        let viewer = ViewerSession(url: stream)
        viewer.layoutVideo(in: CGRect(x: 10, y: 30, width: 640, height: 360))
        viewer.receiveControl(#"{"type":"hello","platform":"ios","orientation":6,"clipboard_enabled":true}"#)
        precondition(viewer.layer.bounds.size == CGSize(width: 360, height: 640))
        precondition(viewer.layer.position == CGPoint(x: 330, y: 210))
        precondition(viewer.layer.affineTransform().b == 1)
        precondition(viewer.connected && viewer.viewOnly && !viewer.canControl, "iOS must be read-only")
        precondition(!viewer.clipboard.waiting && !viewer.clipboard.active)
        precondition(ViewerSocket(viewer.endpoint!, .clipboard) == nil)
        viewer.receiveControl(#"{"type":"hello","view_only":false,"supports_terminal":true,"supports_text_input":true}"#)
        precondition(!viewer.canControl && !viewer.features.terminal && !viewer.features.textInput)
        viewer.stop()
        let generic = ViewerSession(url: stream)
        generic.receiveControl(#"{"type":"hello","view_only":true}"#)
        precondition(generic.viewOnly && !generic.canControl)
        generic.stop()
    }

    @MainActor
    static func viewOnly() {
        let stream = URL(string: "ws://192.168.2.3:48191/stream?secret=x&route=lan&view_only=1&rtt_ms=1.25")!
        let viewer = ViewerSession(url: stream)
        precondition(viewer.endpoint?.viewOnly == true)
        precondition(viewer.endpoint?.streamRequestURL == stream)
        let overridden = URL(string: stream.absoluteString + "&split_control=1&video_ack=1")!
        precondition(ViewerEndpoint(overridden)?.streamRequestURL == stream)
        precondition(ViewerSocket(viewer.endpoint!, .control(UUID())) == nil)
        precondition(!viewer.features.terminal && !viewer.features.privacyScreen)
        precondition(viewer.rtt == 1.25)
        viewer.receiveControl(#"{"type":"hello","supports_terminal":true,"supports_privacy_screen":true,"clipboard_enabled":true}"#)
        precondition(viewer.connected && !viewer.features.terminal && !viewer.features.privacyScreen)
        precondition(!viewer.clipboard.waiting && !viewer.clipboard.active)
        precondition(ViewerSocket(viewer.endpoint!, .terminal) == nil && ViewerSocket(viewer.endpoint!, .clipboard) == nil)
        let key = ViewerKey(vk: 67)
        viewer.key(key, down: true)
        precondition(!viewer.isDown(key))
        viewer.macDown(key, flags: [], equivalent: false)
        precondition(!viewer.isDown(key))
        viewer.typeText("文字")
        viewer.receiveControl(#"{"type":"privacy_screen_state","active":true}"#)
        precondition(!viewer.privacy)
        precondition(viewer.notice == nil)
        viewer.receiveControl(#"{"type":"telemetry","rtt_ms":2}"#)
        precondition(viewer.rtt == 2)
        viewer.stop()
        precondition(viewer.rtt == 1.25)
    }
}
