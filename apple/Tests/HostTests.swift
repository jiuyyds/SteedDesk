import AppKit
import Network
import VideoToolbox

/// Run with apple/Scripts/test.sh. Tests bind only loopback and require no screen or input permissions.
@main
struct HostTests {
    @MainActor static func main() async throws {
        launchPermissions()
        permissionStatus()
        restartPrompts()
        try framing()
        inputQueries()
        editableFocus()
        blinkingCaret()
        try await focusResponses()
        try inputAndOptions()
        try adaptiveQuality()
        textInput()
        try cursorVisibility()
        clipboardShortcuts()
        try encoderDrops()
        try await captureBackpressure()
        try await receiverBackpressure()
        try await encode(hevc: false)
        try await encode(hevc: true)
        try await accountScreenShare()
        try await splitControl()
        try await macLANAddressChanges()
        try await network()
        print("macOS host tests passed")
    }

    @MainActor static func splitControl() async throws {
        let server = try HostServer(address: "127.0.0.1", secret: "account", hostname: "Mac")
        let local = "192.0.2.20"
        let listener = try await lanListener(server, .stream, local: local)
        let other = try await lanListener(server, .stream, source: "192.168.1.56", local: local)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel(); listener.cancel(); other.cancel(); server.stop() }
        func configure(_ addresses: [String]) {
            server.configureLAN(deviceID: "mac", addresses: addresses, pairingTag: nil,
                                discoverable: false, hostname: "Mac")
        }
        configure([local])
        var disconnects = 0
        var inputs = [Data]()
        var commands = [String]()
        server.onConnect = { [weak server] _, _ in server?.sendJSON(["type": "hello"]) }
        server.onDisconnect = { disconnects += 1 }
        server.onInput = { inputs.append($0) }
        server.onCommand = { commands.append($0.type) }
        func socket(_ path: String, fromOther: Bool = false) -> URLSessionWebSocketTask {
            let port = (fromOther ? other : listener).port!.rawValue
            let task = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/\(path)")!)
            task.resume()
            return task
        }
        func read(_ task: URLSessionWebSocketTask, _ type: String) async throws -> String? {
            guard case .string(let text) = try await task.receive(),
                  let json = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  json["type"] as? String == type else { preconditionFailure("Expected \(type)") }
            return json["control_token"] as? String
        }
        func expectClosed(_ task: URLSessionWebSocketTask) async {
            do {
                _ = try await task.receive()
                preconditionFailure("Unexpected access to the control channel")
            } catch {}
        }
        let path = "stream?secret=account&split_control=1"
        for legacy in ["stream?secret=account", path + "&view_only=1"] {
            let token = try await read(socket(legacy), "hello")
            precondition(token == nil)
            server.disconnect()
        }
        let video = socket(path)
        guard let token = try await read(video, "hello"), UUID(uuidString: token) != nil else {
            preconditionFailure("An opted-in controller did not get a session token")
        }
        server.sendJSON(["type": "ping"])
        _ = try await read(video, "ping")
        let bind = "control?secret=account&control_token=" + token
        await expectClosed(socket("control?secret=account"))
        await expectClosed(socket("control?secret=wrong&control_token=" + token))
        await expectClosed(socket(bind, fromOther: true))
        let control = socket(bind)
        _ = try await read(control, "control_ready")
        await expectClosed(socket(bind))

        configure([])
        configure([local])
        try await video.send(.data(Data([0x16, 65])))
        try await video.send(.string(#"{"type":"request_keyframe"}"#))
        let key = Data([0x13, 65, 0, 1, 0])
        try await control.send(.data(key))
        try await control.send(.string(#"{"type":"query_pointer_position","id":1}"#))
        let frame = Data(repeating: 0xaa, count: 256 * 1024)
        server.sendJSON(["type": "hello"])
        server.sendVideo(frame) {}
        server.sendJSON(["type": "error"])
        server.sendJSON(["type": "ping"])
        server.sendJSON(["type": "telemetry"])
        _ = try await read(control, "ping")
        _ = try await read(control, "telemetry")
        let repeated = try await read(video, "hello")
        precondition(repeated == token)
        guard case .data(let bytes) = try await video.receive(), bytes == frame else {
            preconditionFailure("Video was reordered or corrupted")
        }
        _ = try await read(video, "error")
        for _ in 0..<100 where commands.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(inputs == [key] && commands == ["query_pointer_position"])
        control.cancel(with: .normalClosure, reason: nil)
        await expectClosed(video)
        precondition(disconnects == 3, "Control loss must release the session exactly once")

        let next = socket(path)
        guard let fresh = try await read(next, "hello"), token != fresh else {
            preconditionFailure("A later session reused the previous control token")
        }
        await expectClosed(socket(bind))
        let rebound = socket("control?secret=account&control_token=" + fresh)
        _ = try await read(rebound, "control_ready")
        server.disconnect()
        await expectClosed(rebound)
        precondition(disconnects == 4)

        let watching = socket(path + "&view_only=1&local_cursor=1")
        let watchToken = try await read(watching, "hello")
        precondition(watchToken == nil && !server.clipboardAllowed)
        inputs.removeAll()
        commands.removeAll()
        try await watching.send(.data(key))
        try await watching.send(.string(#"{"type":"query_text_focus","id":1}"#))
        try await watching.send(.string(#"{"type":"query_pointer_position","id":2,"follow":true}"#))
        try await watching.send(.string(#"{"type":"request_keyframe"}"#))
        for _ in 0..<100 where commands.last != "request_keyframe" { try await Task.sleep(for: .milliseconds(10)) }
        precondition(inputs.isEmpty && commands == ["query_pointer_position", "request_keyframe"],
                     "A desktop viewer can follow the pointer without gaining input or focus access")
        server.disconnect()
    }

    @MainActor static func macLANAddressChanges() async throws {
        let server = try HostServer(address: "127.0.0.1", secret: "account", hostname: "Mac")
        let local = "192.0.2.20" // Test route only. Never bind a physical interface.
        let listener = try await lanListener(server, .stream, local: local)
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel(); listener.cancel(); server.stop() }
        server.onConnect = { [weak server] _, _ in server?.sendJSON(["type": "hello"]) }
        func configure(_ addresses: [String], tag: String? = nil) {
            server.configureLAN(deviceID: "host", addresses: addresses, pairingTag: tag,
                                discoverable: true, hostname: "Mac")
        }
        func connect(_ secret: String) async throws {
            let url = URL(string: "ws://127.0.0.1:\(listener.port!.rawValue)/stream?secret=\(secret)")!
            let viewer = client.webSocketTask(with: url)
            viewer.resume()
            _ = try await viewer.receive()
            precondition(server.streamIsLAN)
        }

        configure([local])
        try await connect("account")
        configure([])
        precondition(server.streamIsLAN, "A single missing interface snapshot ended an authenticated stream")
        configure([local])
        try await Task.sleep(for: .milliseconds(2200))
        precondition(server.streamIsLAN, "Restoring the address did not cancel the pending disconnect")
        configure([])
        try await Task.sleep(for: .seconds(1))
        configure([])
        try await Task.sleep(for: .milliseconds(1200))
        precondition(!server.streamIsLAN, "Further empty snapshots must not extend the grace period")

        configure([local], tag: "pair")
        try await connect("account")
        configure([], tag: "pair")
        precondition(!server.streamIsLAN, "A temporary pairing must not inherit the account grace period")
        let grant = try await approval(server) { path, body in
            let reply = try server.lan.request(path: path, body: body, source: "192.168.1.55")
            return try JSONSerialization.jsonObject(with: Data(reply.body.utf8)) as! [String: Any]
        }
        try await connect(grant)
        configure([])
        precondition(!server.streamIsLAN, "A one-time LAN grant must end immediately on address loss")
        configure([local])
        try await connect("account")
        configure([])
        server.stop()
        precondition(!server.streamIsLAN, "Stopping sharing must bypass the grace period")
    }

    @MainActor static func permissionStatus() {
        let state = HostPermissionState()
        var trusted = false
        var canPost = false
        var checks: [HostPermission] = []
        func refresh() {
            checks.removeAll()
            state.refresh(isGranted: { permission in
                checks.append(permission)
                return permission == .screen || canPost
            }, isTrusted: { trusted })
        }
        refresh()
        precondition(state.statuses[.input] == .denied && state.statuses[.screen] == .granted)
        trusted = true
        refresh()
        precondition(checks == [.input] && state.statuses[.input] == .pending && state.needsRefresh)
        canPost = true
        refresh()
        precondition(checks == [.input] && state.statuses[.input] == .granted && !state.needsRefresh)
        // Reopening the page in this launch must not query either permission again.
        refresh()
        precondition(checks.isEmpty)

        let nextLaunch = HostPermissionState()
        trusted = false
        nextLaunch.refresh(isGranted: { $0 == .input }, isTrusted: { trusted })
        precondition(nextLaunch.statuses[.input] == .granted && nextLaunch.statuses[.screen] == .denied)
        nextLaunch.refresh(isGranted: { permission in
            precondition(permission == .screen)
            return true
        }, isTrusted: { trusted })
        precondition(!nextLaunch.needsRefresh)
    }

    @MainActor static func restartPrompts() {
        let state = HostPermissionState()
        func refresh(trusted: Bool, canPost: Bool = false) {
            state.refresh(isGranted: { $0 == .screen || canPost }, isTrusted: { trusted })
        }

        refresh(trusted: false)
        precondition(!state.takeRestartPrompt())
        refresh(trusted: true)
        precondition(state.takeRestartPrompt())
        refresh(trusted: true)
        precondition(!state.takeRestartPrompt(), "Polling or a second window must not repeat the alert")
        precondition(state.takeRestartPrompt(manual: true), "Later must leave a manual restart option")
        refresh(trusted: false)
        precondition(!state.takeRestartPrompt(manual: true))
        refresh(trusted: true)
        precondition(state.takeRestartPrompt(), "A new grant can require another restart")
        refresh(trusted: true, canPost: true)
        precondition(!state.takeRestartPrompt(manual: true))

        let transient = HostPermissionState()
        transient.refresh(isGranted: { _ in false }, isTrusted: { true })
        precondition(!transient.takeRestartPrompt(), "Let screen recording handle the combined restart")
        transient.refresh(isGranted: { $0 == .input }, isTrusted: { true })
        precondition(!transient.takeRestartPrompt(), "Skip the alert if input access already took effect")
        precondition(transient.takeRestartPrompt(manual: true), "Screen recording can use the same restart action")
    }

    static func launchPermissions() {
        let suite = "SteedDesk.HostTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        func next(_ build: String, granted: Set<HostPermission> = [], trusted: Bool = false) -> HostPermission? {
            HostPermission.nextLaunchRequest(build: build, defaults: defaults,
                                             isGranted: granted.contains, isTrusted: { trusted })
        }

        // Resuming after a system prompt or relaunch must not repeat the first request.
        precondition(HostPermission.allCases == [.input, .screen])
        precondition(next("1.0-1") == .input)
        precondition(next("1.0-1") == nil, "Do not overlap the two authorization dialogs")
        precondition(next("1.0-1", trusted: true) == .screen, "Pending input must not require an early restart")
        precondition(next("1.0-1") == nil)
        precondition(next("1.0-2", granted: [.input]) == .screen)
        precondition(next("1.0-2") == nil)
        precondition(next("1.1-2", granted: [.screen]) == .input)
        precondition(next("1.1-2", granted: [.screen]) == nil)
        precondition(next("1.2-2", granted: [.screen, .input]) == nil)
        precondition(HostPermission.screen.settingsURL.query == "Privacy_ScreenCapture")
        precondition(HostPermission.input.settingsURL.query == "Privacy_Accessibility")
    }

    static func inputQueries() {
        for type in ["query_text_focus", "query_pointer_position"] {
            let request = Data(#"{"type":"\#(type)","id":4294967295}"#.utf8)
            precondition(HostCommand.decode(request, viewOnly: true) == nil)
            precondition(HostCommand.decode(request, viewOnly: false)?.id == UInt32.max)
            for invalid in [#"{"type":"\#(type)"}"#, #"{"type":"\#(type)","id":-1}"#,
                            #"{"type":"\#(type)","id":4294967296}"#] {
                precondition(HostCommand.decode(Data(invalid.utf8), viewOnly: false) == nil,
                             "An input query needs a valid UInt32 ID")
            }
        }
    }

    static func editableFocus() {
        func accepts(_ role: String, _ subrole: String? = nil, writable: Bool = true,
                     enabled: Bool = true, point: CGPoint = CGPoint(x: 55, y: 40)) -> Bool {
            HostTextFocus.isEditable(role: role, subrole: subrole, enabled: enabled, writable: writable,
                                     frame: CGRect(x: 50, y: 30, width: 180, height: 26), at: point)
        }
        precondition(accepts("AXTextField") && accepts("AXTextArea") && accepts("AXComboBox"))
        precondition(accepts("AXTextField", "AXSearchField"))
        precondition(accepts("AXTextField", "AXSecureTextField", writable: false))
        precondition(!accepts("AXSlider") && !accepts("AXStaticText"))
        precondition(!accepts("AXTextField", enabled: false) && !accepts("AXTextArea", writable: false))
        precondition(!accepts("AXTextField", point: .zero), "An unrelated click left the old field focused")
    }

    static func blinkingCaret() {
        for scale in [1, 2] {
            var buffer: CVPixelBuffer?
            let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            precondition(CVPixelBufferCreate(nil, 640 * scale, 360 * scale, format, nil, &buffer) == noErr)
            let image = buffer!
            let area = CGRect(x: 40, y: 20, width: 640, height: 360)
            let click = CGPoint(x: 340, y: 200)
            var detector = HostCaret()
            func sample(_ ms: Int, x: Int = 80, width: Int = 1, height: Int = 18, visible: Bool) -> Bool {
                CVPixelBufferLockBaseAddress(image, [])
                let plane = CVPixelBufferGetBaseAddressOfPlane(image, 0)!
                let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
                memset(plane, 210, stride * 360 * scale)
                if visible {
                    for y in 170 * scale..<(170 + height) * scale {
                        memset(plane + y * stride + x * scale, 30, width * scale)
                    }
                }
                CVPixelBufferUnlockBaseAddress(image, [])
                return detector.observe(image, area: area, at: click, milliseconds: ms)
            }
            precondition(!sample(0, visible: true) && !sample(200, visible: true))
            precondition(!sample(400, visible: false) && !sample(600, visible: false))
            precondition(sample(900, visible: true), "Caret may be left of the tap in an empty editor")
            for (x, width, height, delay) in [(80, 12, 18, 500), (80, 1, 70, 500),
                                             (500, 1, 18, 500), (80, 1, 18, 80)] {
                detector = HostCaret()
                precondition(!sample(0, visible: false))
                precondition(!sample(300, x: x, width: width, height: height, visible: true))
                precondition(!sample(300 + delay, visible: false))
            }
        }
    }

    @MainActor static func focusResponses() async throws {
        var focus = HostFocusQuery()
        var replies = [[String: Any]]()
        func query(_ id: UInt32) {
            focus.request(id: id, read: { $0.x == 80 }) { replies.append($0) }
        }
        focus.button(.left, down: false, at: .zero)
        query(1)
        focus.button(.left, down: false, at: CGPoint(x: 80, y: 40))
        query(2)
        query(3) // No new click.
        for _ in 0..<50 where replies.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        precondition(replies.count == 1 && replies[0]["type"] as? String == "text_focus")
        precondition(replies[0]["id"] as? UInt32 == 2 && replies[0]["editable"] as? Bool == true)
        focus.button(.left, down: false, at: .zero)
        query(4)
        focus.cancel()
        try await Task.sleep(for: .milliseconds(180))
        precondition(replies.count == 1, "A cancelled request replied after the session ended")

        var probes = 0
        focus.button(.left, down: false, at: CGPoint(x: 80, y: 40))
        focus.request(id: 5, read: { _ in
            probes += 1
            return probes == 1 ? nil : probes >= 3
        }) { replies.append($0) }
        for _ in 0..<50 where replies.count == 1 { try await Task.sleep(for: .milliseconds(20)) }
        precondition(replies.count == 2 && replies.last?["editable"] as? Bool == true,
                     "An editor that gains focus after the first probe should open the keyboard")

        let point = CGPoint(x: 100, y: 50)
        focus.button(.left, down: false, at: point)
        focus.request(id: 6, caret: { $0 == point }, read: { _ in nil }) { replies.append($0) }
        for _ in 0..<60 where replies.count == 2 { try await Task.sleep(for: .milliseconds(20)) }
        precondition(replies.count == 3 && replies.last?["id"] as? UInt32 == 6 &&
                     replies.last?["editable"] as? Bool == true, "A blink can confirm focus without AX")

        focus.button(.left, down: false, at: point)
        focus.request(id: 7, caret: { _ in
            try? await Task.sleep(for: .milliseconds(900))
            return true
        }, read: { _ in false }) { replies.append($0) }
        try await Task.sleep(for: .milliseconds(650))
        focus.button(.left, down: true, at: .zero)
        try await Task.sleep(for: .milliseconds(350))
        precondition(replies.count == 3, "A new click must cancel an outstanding blink probe")
    }

    static func cursorVisibility() throws {
        for lan in [true, false] {
            let touch = HostOptions(["local_cursor": "1"], directLAN: lan)
            precondition(!touch.windowsController && touch.localCursor && !touch.showsCursor(inputAllowed: true, pointerLocked: false),
                         "A touch viewer can render the cursor on either route")
            precondition(touch.showsCursor(inputAllowed: false, pointerLocked: false))
            let desktop = HostOptions(["local_cursor": "1", "view_only": "1"], directLAN: lan)
            precondition(desktop.viewOnly && desktop.localCursor && !desktop.showsCursor(inputAllowed: true, pointerLocked: false))
        }
        let broadcast = HostOptions(["local_cursor": "1"], forceViewOnly: true, directLAN: true)
        precondition(broadcast.viewOnly && !broadcast.localCursor)
        var windows = HostOptions(["controller_os": "Windows", "view_only": "0"])
        precondition(!windows.showsCursor(inputAllowed: true, pointerLocked: false))
        precondition(windows.showsCursor(inputAllowed: false, pointerLocked: false))
        let lock = try JSONDecoder().decode(HostCommand.self, from: Data(#"{"type":"config","pointer_locked":true}"#.utf8))
        precondition(windows.showsCursor(inputAllowed: true, pointerLocked: lock.pointer_locked ?? false))
        let resize = try JSONDecoder().decode(HostCommand.self, from: Data(#"{"type":"config","max_width":1280}"#.utf8))
        windows.update(resize)
        precondition(resize.pointer_locked == nil)
        precondition(!windows.showsCursor(inputAllowed: true, pointerLocked: false))

        let legacy = HostOptions([:], userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64)")
        precondition(!legacy.showsCursor(inputAllowed: true, pointerLocked: false))
        for options in [HostOptions([:]), HostOptions(["controller_os": "macos"], userAgent: "Windows NT"),
                        HostOptions(["controller_os": "windows", "view_only": "1"]),
                        HostOptions(["controller_os": "windows", "view_only": "TRUE"])] {
            precondition(options.showsCursor(inputAllowed: true, pointerLocked: false))
        }
    }

    // Exercise the actual VK decoder and event flags without posting local events.
    static func clipboardShortcuts() {
        var keyboard = HostKeyboard()
        func key(_ vk: UInt8, _ down: Bool, windows: Bool = true) -> CGEventFlags? {
            let packet = Data([0x13, vk, 0, down ? 1 : 0, vk == 0xa3 ? 1 : 0])
            let area = CGRect(x: 0, y: 0, width: 640, height: 360)
            guard case .key(let code, let pressed) = HostInputPacket(packet, area: area) else {
                preconditionFailure("unrecognized key packet")
            }
            return keyboard.update(code, down: pressed, windowsController: windows)
        }
        for ctrl: UInt8 in [0xa2, 0xa3] {
            precondition(key(ctrl, true) == .maskControl)
            for letter: UInt8 in [67, 86, 88] {
                precondition(key(letter, true) == .maskCommand)
                precondition(key(letter, true) == .maskCommand)
                precondition(keyboard.modifiers == .maskControl)
                precondition(key(letter, false) == .maskCommand)
                precondition(key(letter, false) == nil)
            }
            precondition(key(65, true) == .maskControl)
            precondition(key(65, false) == .maskControl)
            precondition(key(ctrl, false) == [])
        }
        precondition(key(0xa2, true) == .maskControl)
        precondition(key(67, true) == .maskCommand)
        precondition(key(0xa2, false) == [])
        precondition(key(67, false) == [])
        precondition(keyboard.modifiers.isEmpty)

        // Mac Ctrl+C must retain terminal interrupt behavior. Command+C passes through.
        for (modifier, expected): (UInt8, CGEventFlags) in [(0xa2, .maskControl), (0x5b, .maskCommand)] {
            precondition(key(modifier, true, windows: false) == expected)
            precondition(key(67, true, windows: false) == expected)
            precondition(key(67, false, windows: false) == expected)
            precondition(key(modifier, false, windows: false) == [])
        }
        precondition(key(0xa2, true) == .maskControl)
        precondition(key(0xa0, true) == [.maskShift, .maskControl])
        precondition(key(86, true) == [.maskShift, .maskControl])
        precondition(key(0xa0, false) == .maskControl)
        precondition(key(86, false) == .maskControl)
        precondition(key(88, true) == .maskCommand)
        precondition(keyboard.releaseAll() == [59, 7])
        precondition(keyboard.modifiers.isEmpty && keyboard.releaseAll().isEmpty)
        precondition(key(88, false) == nil)
        precondition(key(88, true) == [] && key(88, false) == [])
    }

    @MainActor static func textInput() {
        let area = CGRect(x: 0, y: 0, width: 640, height: 360)
        func parse(_ payload: Data) -> HostInputPacket? {
            HostInputPacket(Data([0x16]) + payload, area: area)
        }
        let text = "直接输入 🌏"
        let packet = parse(Data(text.utf8))
        precondition(packet == .text(text), "Unicode text input was dropped")
        precondition(packet?.relativePointer == nil)
        precondition(parse(Data([0xef, 0xbb, 0xbf, 65])) == .text("\u{feff}A"))
        let limit = Data(String(repeating: "🌏", count: 256).utf8)
        precondition(parse(limit) != nil && parse(limit + [65]) == nil)
        for invalid in [Data(), Data([0xff]), Data([0xf0, 0x9f, 0x8c]), Data([65, 0, 66]),
                        Data([9]), Data([10]), Data([13]), Data([31]), Data([127])] {
            precondition(parse(invalid) == nil)
        }

        // Inspect the real events without posting them to the user's desktop.
        let longText = String(repeating: "a", count: 19) + "🌏" + String(repeating: "中文🍎", count: 90)
        var output = ""
        var expectingDown = true
        HostInput().textEvents(longText) { event in
            precondition(event.type == (expectingDown ? .keyDown : .keyUp))
            if expectingDown {
                var units = [UniChar](repeating: 0, count: 20)
                var length = 0
                event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
                precondition((1...20).contains(length))
                output += String(decoding: units.prefix(length), as: UTF16.self)
            }
            expectingDown.toggle()
        }
        precondition(expectingDown && output == longText)
    }

    static func inputAndOptions() throws {
        let area = CGRect(x: -800, y: 0, width: 800, height: 600)
        let move = Data([0x10, 0, 0, 0, 0x3f, 0, 0, 0x80, 0x3e])
        precondition(HostInputPacket(move, area: area) == .move(CGPoint(x: -400, y: 150)))
        precondition(HostInputPacket(move, area: area)?.relativePointer == false)
        precondition(HostInputPacket(Data([0x14, 1, 0, 3, 0]), area: area)?.relativePointer == true)
        precondition(HostInputPacket(Data([0x15, 0, 1]), area: area)?.relativePointer == true)
        let invalid = Data([0x10, 0, 0, 0xc0, 0x7f, 0, 0, 0, 0])
        precondition(HostInputPacket(invalid, area: area) == nil)
        precondition(HostInputPacket(Data(move.dropLast()), area: area) == nil)
        let button = Data([0x11, 2, 1, 0, 0, 0x80, 0x3f, 0, 0, 0x80, 0x3f])
        precondition(HostInputPacket(button, area: area) == .button(.right, true, CGPoint(x: -1, y: 599)))
        precondition(HostInputPacket(button, area: area)?.relativePointer == false)
        let key = Data([0x13, 0x0d, 0, 1, 1])
        precondition(HostInputPacket(key, area: area) == .key(76, true))
        let wheel = Data([0x12, 0x88, 0xff, 0x78, 0])
        precondition(HostInputPacket(wheel, area: area) == .wheel(-120, 120))
        precondition(HostInputPacket(wheel, area: area)?.relativePointer == nil)
        precondition(HostInputPacket(key, area: area)?.relativePointer == nil)
        let lan = HostOptions(["bitrate": "35000", "abr": "1"])
        precondition(lan.nextBitrate(35_000, congested: false) == 41_800)
        precondition(lan.nextBitrate(64_000, congested: false) == 65_000)
        precondition(lan.nextBitrate(9_000, congested: true) == 8_000)
        let manual = HostOptions(["bitrate": "35000", "abr": "0"])
        precondition(manual.nextBitrate(35_000, congested: false) == 35_000)
        let remote = HostOptions(["bitrate": "6000"])
        precondition(remote.nextBitrate(6_000, congested: true) == 4_800, "unexpected WAN congestion response")
        precondition(remote.nextBitrate(6_000, congested: false) == 7_150)
        var options = HostOptions(["width": "1920", "height": "1080", "fps": "60"])
        let change = Data(#"{"type":"config","max_width":1280,"max_height":720,"bitrate_kbps":6000}"#.utf8)
        options.update(try JSONDecoder().decode(HostCommand.self, from: change))
        let portrait = options.size(width: 1080, height: 1920)
        precondition(portrait.width == 404 && portrait.height == 720)
        precondition(options.fps == 60 && options.bitrate == 6_000)
        precondition(!options.hevc && HostOptions(["codecs": "h264,HeVc"]).hevc)
    }

    static func adaptiveQuality() throws {
        var options = HostOptions(["bitrate": "6000", "abr": "1", "res_locked": "0"])
        var control = HostRateControl(options)
        func advance(_ windows: Int, queue: UInt32 = 0, skipped: Int = 0, inFlight: Int = 0,
                     sendMS: Int = 4, frames: Int = 30) {
            for _ in 0..<windows {
                let width = options.size(width: 2560, height: 1440).width
                control.decodeQueue = queue
                control.skipped = skipped
                control.encoded = frames
                control.sendMS = sendMS
                control.step(&options, inFlight: inFlight, encodedWidth: width, sourceWidth: 2560)
            }
        }
        advance(1, queue: 2, skipped: 1, inFlight: 2, sendMS: 35)
        precondition(control.bitrate == 6_000, "minor backpressure must not lower bitrate")
        advance(1, sendMS: 36)
        precondition(control.bitrate == 4_800)
        advance(6, queue: 3)
        precondition(options.width == 0)
        advance(1, skipped: 2)
        precondition(options.width == 1920 && options.height == 1080 && control.bitrate <= 1500)
        advance(8, inFlight: 3)
        precondition(options.width == 1280 && options.height == 720 && control.bitrate == 400)
        advance(12, frames: 0)
        advance(2)
        precondition(control.bitrate == 400, "idle windows cannot count toward recovery")
        advance(1)
        precondition(control.bitrate == 710)
        advance(9)
        precondition(options.width == 1920 && options.height == 1080)
        advance(12)
        precondition(options.width == 0 && options.height == 0 && control.bitrate == 16_000)

        options = HostOptions(["width": "1920", "height": "1080", "bitrate": "3000", "res_locked": "0"])
        control = HostRateControl(options)
        advance(12)
        precondition(options.width == 0, "an automatic low start must recover native resolution")

        options = HostOptions(["width": "1920", "height": "1080", "bitrate": "3000"])
        control = HostRateControl(options)
        advance(12)
        precondition(options.width == 1920, "preserve explicit sizes from legacy viewers")
        func config(_ json: String) throws {
            options.update(try JSONDecoder().decode(HostCommand.self, from: Data(json.utf8)))
            control = HostRateControl(options)
        }
        try config(#"{"type":"config","user_res_locked":false}"#)
        advance(12)
        precondition(options.width == 0)
        try config(#"{"type":"config","user_res_locked":true}"#)
        try config(#"{"type":"config","fps":30}"#)
        advance(20, queue: 3)
        precondition(options.width == 0 && control.bitrate == 400)

        options = HostOptions(["abr": "0", "bitrate": "6000", "res_locked": "0"])
        control = HostRateControl(options)
        advance(20, queue: 3)
        precondition(options.width == 0 && control.bitrate == 6_000)

        options = HostOptions(["abr": "1", "bitrate": "6000", "res_locked": "1"])
        control = HostRateControl(options)
        advance(20, queue: 3)
        precondition(options.width == 0 && control.bitrate == 400, "a resolution lock must still allow ABR")

        options = HostOptions(["bitrate": "6000"])
        control = HostRateControl(options)
        advance(1, sendMS: 100, frames: 1)
        for _ in 0..<12 {
            control.step(&options, inFlight: 0, encodedWidth: 2560, sourceWidth: 2560)
        }
        precondition(control.bitrate == 4_800, "a single slow frame must not repeatedly degrade a static desktop")

        options = HostOptions(["bitrate": "35000"])
        control = HostRateControl(options)
        advance(1, queue: 3, inFlight: 3)
        precondition(control.bitrate == 35_000)
        advance(2)
        precondition(control.bitrate == 41_800)
        advance(20, queue: 4)
        precondition(control.bitrate == 8_000 && options.width == 0)
        control = HostRateControl(options)
        advance(1, queue: 5)
        let reduced = control.bitrate
        control.step(&options, inFlight: 0, encodedWidth: 2560, sourceWidth: 2560)
        precondition(control.bitrate == reduced, "A stale decode report must not repeatedly throttle video")

        options = HostOptions(["bitrate": "35000"], directLAN: true)
        control = HostRateControl(options)
        let initial = control.bitrate
        precondition(initial < options.bitrate)
        advance(4)
        precondition(control.bitrate == initial, "Do not increase LAN bitrate before receiving a pong")
        for _ in 0..<15 {
            control.rttMS = 5
            advance(2)
        }
        precondition(control.bitrate > initial && control.bitrate <= options.bitrate)
        let peak = control.bitrate
        control.rttMS = 120
        advance(1)
        precondition(control.bitrate < peak, "Slow LAN heartbeats must lower bitrate even when sends complete fast")
        let backedOff = control.bitrate
        advance(3)
        precondition(control.bitrate == backedOff, "Apply a heartbeat sample only once")
        control.decodeQueue = 8
        precondition(control.frameLimit(options) == 1, "Keep sending fresh frames when the renderer is behind")
        advance(1, queue: 8)
        precondition(control.frameLimit(options) > 1)

        // With a separate control socket, pongs can be fast while video falls behind.
        options = HostOptions(["bitrate": "35000", "abr": "1", "res_locked": "0"], directLAN: true)
        (options.width, options.height) = (0, 0) // Simulate a stream that recovered to native resolution.
        control = HostRateControl(options)
        let idle = control.bitrate
        advance(5, sendMS: 100, frames: 1)
        precondition(control.bitrate == idle, "An isolated slow frame on a quiet desktop is not sustained overload")
        control.rttMS = 5
        advance(1, skipped: 5, inFlight: 2)
        precondition(options.width == 0, "A single burst must not rebuild the encoder")
        advance(3, skipped: 5, inFlight: 2)
        precondition(options.width == 1920 && options.height == 1080 && control.bitrate < 8000,
                     "A backed-up LAN video stream must leave the native high-bitrate tier")
        advance(5, sendMS: 75)
        precondition(options.width == 1280 && options.height == 720, "Sustained send stalls require a second step")
        let low = control.bitrate
        for _ in 0..<8 {
            control.rttMS = 5
            advance(2, frames: 1)
        }
        precondition(options.width == 1280 && control.bitrate == low, "Sparse screen changes cannot prove spare capacity")
        func healthyLAN(_ seconds: Int, frames: Int = 30) {
            for _ in 0..<seconds {
                advance(1, frames: frames)
                control.rttMS = 5
                advance(1, frames: frames)
            }
        }
        healthyLAN(3)
        precondition(control.bitrate > low && options.width == 1280, "Recover bitrate before resolution")
        healthyLAN(4)
        precondition(options.width == 1920 && options.height == 1080)
        healthyLAN(14, frames: 24)
        precondition(options.width == 1920, "A host delivering only 48 out of 60 fps should not jump to native")
        healthyLAN(10)
        precondition(options.width == 1920, "Native recovery requires a sustained high frame rate")
        healthyLAN(3)
        precondition(options.width == 0 && options.height == 0 && control.bitrate <= options.bitrate)

        options = HostOptions(["bitrate": "35000", "abr": "1", "res_locked": "1"], directLAN: true)
        control = HostRateControl(options)
        advance(12, skipped: 4)
        precondition(options.width == 0 && control.bitrate < 8000, "A resolution lock allows only bitrate changes")
        options = HostOptions(["bitrate": "35000", "abr": "0"], directLAN: true)
        control = HostRateControl(options)
        control.rttMS = 250
        advance(2, queue: 5)
        precondition(control.bitrate == 35_000, "Preserve the manual LAN preset")
    }

    @MainActor static func encode(hevc: Bool) async throws {
        var image: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, nil, &image)
        precondition(status == kCVReturnSuccess)
        CVPixelBufferLockBaseAddress(image!, [])
        memset(CVPixelBufferGetBaseAddress(image!)!, 0, CVPixelBufferGetDataSize(image!))
        CVPixelBufferUnlockBaseAddress(image!, [])
        let encoder = try HostEncoder(width: 640, height: 360, fps: 30, bitrate: 2_000, hevc: hevc)
        var viewer = ViewerVideo(hevc: hevc)
        for time: UInt64 in [1, 33334] {
            let frame: HostEncodedFrame = try await withCheckedThrowingContinuation { continuation in
                encoder.encode(image!, timestamp: time, force: true) { result in
                    continuation.resume(with: result)
                }
            }
            precondition(frame.codec?.hasPrefix(hevc ? "hev1." : "avc1.") == true)
            let packet = frame.packet
            precondition(packet.prefix(6) == Data([1, 1, 0x80, 2, 0x68, 1]))
            precondition(packet[6] == UInt8(truncatingIfNeeded: time) && packet[7] == UInt8(time >> 8))
            precondition(packet[14..<18] == Data([0, 0, 0, 1]))
            if hevc {
                precondition((packet[18] >> 1) & 0x3f == 32)
            } else {
                precondition(packet[18] & 0x1f == 7)
                let pps = packet.range(of: Data([0, 0, 0, 1]), in: 19..<packet.count)!
                precondition(packet[pps.upperBound] & 0x1f == 8)
            }
            let decoded = try viewer.sample(packet)
            precondition(viewer.size == CGSize(width: 640, height: 360))
            precondition(decoded.presentationTimeStamp == CMTime(value: Int64(time), timescale: 1_000_000))
            var decoder: VTDecompressionSession?
            let created = VTDecompressionSessionCreate(allocator: nil, formatDescription: decoded.formatDescription!,
                                                        decoderSpecification: nil, imageBufferAttributes: nil,
                                                        outputCallback: nil, decompressionSessionOut: &decoder)
            precondition(created == noErr)
            defer { VTDecompressionSessionInvalidate(decoder!) }
            let dimensions: CGSize = await withCheckedContinuation { continuation in
                let status = VTDecompressionSessionDecodeFrame(decoder!, sampleBuffer: decoded, flags: [], infoFlagsOut: nil) {
                    status, _, result, _, _ in
                    precondition(status == noErr)
                    continuation.resume(returning: CGSize(width: CVPixelBufferGetWidth(result!),
                                                         height: CVPixelBufferGetHeight(result!)))
                }
                precondition(status == noErr)
            }
            precondition(dimensions == CGSize(width: 640, height: 360))
        }
    }

    static func framing() throws {
        do {
            _ = try HostRequest(Data("POST /lan/request HTTP/1.1\r\nContent-Length: 4097".utf8))
            preconditionFailure("accepted a control request larger than the LAN payload limit")
        } catch {}

        var ws = HostWebSocket()
        let mask: [UInt8] = [1, 2, 3, 4]
        // A fragmented, masked text message with an interleaved ping.
        ws.buffer.append(contentsOf: [0x01, 0x81] + mask + [0x40, 0x89, 0x80] + mask)
        let ping = try ws.next()
        precondition(ping?.opcode == 9 && ping?.payload == Data())
        ws.buffer.append(contentsOf: [0x80, 0x81] + mask)
        let partial = try ws.next()
        precondition(partial == nil)
        ws.buffer.append(0x43)
        let text = try ws.next()
        precondition(text?.opcode == 1 && text?.payload == Data("AB".utf8))
        for malformed: [UInt8] in [[0x81, 0], [0x82, 0xff], [0x09, 0x80], [0x83, 0x80]] {
            var parser = HostWebSocket()
            parser.buffer.append(contentsOf: malformed)
            do {
                _ = try parser.next()
                preconditionFailure("accepted an invalid or oversized client frame")
            } catch {}
        }
        let large = HostWebSocket.encode(opcode: 2, payload: Data(count: 65_536))
        precondition(large.prefix(10) == Data([0x82, 127, 0, 0, 0, 0, 0, 1, 0, 0]))
    }

    // Exercise the HTTP and WebSocket wire formats over real sockets without
    // opening a LAN port. Supply the route at the verified listener boundary.
    @MainActor static func lanListener(_ server: HostServer, _ port: HostServer.Port,
                                       source: String = "192.168.1.55", local: String = "192.168.1.20") async throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let route = LANHost.Route(local: local, remote: source)
        listener.newConnectionHandler = { connection in
            DispatchQueue.main.async { server.lan.onAccept?(connection, port, route) }
        }
        listener.start(queue: .main)
        for _ in 0..<100 where listener.port?.rawValue ?? 0 == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition((listener.port?.rawValue ?? 0) > 0)
        return listener
    }

    @MainActor static func accountScreenShare() async throws {
        let server = try HostServer(address: "127.0.0.1", secret: "account", hostname: "iPad", viewOnly: true)
        // Use a documentation-only address so LANHost won't bind a physical interface.
        let local = "192.0.2.20"
        let listener = try await lanListener(server, .stream, local: local)
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel(); listener.cancel(); server.stop() }
        var connected = false
        server.onConnect = { [weak server] _, options in
            precondition(options.viewOnly)
            connected = true
            server?.sendJSON(["type": "hello"])
        }
        server.onDisconnect = { connected = false }
        let url = URL(string: "ws://127.0.0.1:\(listener.port!.rawValue)/stream?secret=account&view_only=0")!
        let viewer = client.webSocketTask(with: url)
        viewer.resume()
        _ = try await viewer.receive()
        precondition(connected && server.streamIsLAN && !server.clipboardAllowed)
        // A periodic address refresh must keep a same-account viewer connected without a pairing tag.
        server.configureLAN(deviceID: "ipad", addresses: [local], pairingTag: nil,
                            discoverable: true, hostname: "iPad")
        precondition(connected && !server.lan.discoverable, "Account sharing lost its untagged LAN stream")
        server.configureLAN(deviceID: "ipad", addresses: [], pairingTag: nil, discoverable: false, hostname: "iPad")
        precondition(!connected)
    }

    @MainActor static func approval(
        _ server: HostServer, post: (String, Data) async throws -> [String: Any]
    ) async throws -> String {
        for source in ["127.0.0.1", "10.144.1.2", "8.8.8.8"] {
            let allowed: Bool = try Core.local("lan_consent", ["input": ["op": "peer", "ip": source]])
            precondition(!allowed, "accepted a nonphysical peer")
        }
        let lan = server.lan
        var pending: PendingLAN?
        lan.onPending = { pending = $0 }
        defer { lan.onPending = nil }
        let source = "192.168.1.55"
        let body = Data(#"{"controller_name":"桌面 A","controller_device_id":"win","controller_ip":"other"}"#.utf8)
        let path = "/lan/request"
        func configure(discoverable: Bool, tag: String? = nil) {
            server.configureLAN(deviceID: "host", addresses: [], pairingTag: tag,
                                discoverable: discoverable, hostname: "Mac")
        }
        configure(discoverable: false)
        precondition((try? lan.request(path: path, body: body, source: source)) == nil)
        configure(discoverable: true, tag: "pair-tag")
        precondition((try? lan.request(path: path, body: body, source: source)) == nil)
        configure(discoverable: true)
        func submit() async throws -> String {
            let reply = try await post(path, body)
            guard let id = reply["request_id"] as? String, pending?.requestId == id,
                  pending?.controllerName == "桌面 A", pending?.controllerIp == source else {
                preconditionFailure("request did not use the transport address")
            }
            return id
        }
        let cancelled = try await submit()
        let cancel = try JSONSerialization.data(withJSONObject: ["request_id": cancelled])
        _ = try await post(path + "/cancel", cancel)
        precondition(pending == nil)
        let id = try await submit()
        try lan.respond(cancelled, approve: true)
        precondition(pending?.requestId == id, "a stale prompt approved a new request")
        try lan.respond(id, approve: true)
        precondition(pending == nil)
        let query = try JSONSerialization.data(withJSONObject: ["request_id": id])
        let status = try await post(path + "/status", query)
        guard status["status"] as? String == "approved", let key = status["session_secret"] as? String else {
            preconditionFailure("no grant after approval")
        }
        precondition(key.count == 48 && key.allSatisfy(\.isHexDigit))
        precondition(lan.accepts(key, from: source))
        precondition(!lan.accepts(key, from: "192.168.1.54"))
        return key
    }

    @MainActor static func network() async throws {
        let host = MacHost()
        do {
            try await host.start(address: "0.0.0.0", secret: "secret", hostname: "Mac")
            preconditionFailure("accepted wildcard address")
        } catch {}
        host.stop()
        precondition(host.controller == nil && host.gatewayPort == 0 && host.streamPort == 0)
        for (address, secret) in [("0.0.0.0", "abc"), ("8.8.8.8", "abc"), ("10.0.0.1", "abc"), ("127.0.0.1", "")] {
            do {
                _ = try HostServer(address: address, secret: secret, hostname: "Mac")
                preconditionFailure("accepted an unsafe host configuration")
            } catch {}
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("private", forType: .string)
        let server = try HostServer(address: "127.0.0.1", secret: "a+b=", hostname: "Mac", pasteboard: board)
        var disconnected = false
        var receivedInput = Data()
        var receivedCommand: String?
        server.onInput = { receivedInput = $0 }
        server.onCommand = { receivedCommand = $0.type }
        server.onConnect = { [weak server] name, options in
            precondition(name == "桌面 A")
            precondition(options.fps == 120 && options.bitrate == 400)
            let target = options.size(width: 2560, height: 1440)
            precondition(target.width == 1280 && target.height == 720)
            server?.sendJSON(["type": "hello"])
        }
        server.onDisconnect = { disconnected = true }
        try await server.start()
        defer { server.stop() }
        precondition(server.gatewayPort > 0 && server.streamPort > 0 && server.gatewayPort != server.streamPort)
        let other = try HostServer(address: "127.0.0.1", secret: "other", hostname: "Other")
        try await other.start()
        precondition(other.gatewayPort != server.gatewayPort && other.streamPort != server.streamPort)
        other.stop()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        func request(_ path: String, _ status: Int, key: String? = nil, body: Data? = nil,
                     port: UInt16? = nil) async throws -> [String: Any] {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port ?? server.gatewayPort)" + path)!, timeoutInterval: 5)
            req.setValue(key, forHTTPHeaderField: "X-FreeDesk-Secret")
            if let body {
                req.httpMethod = "POST"
                req.httpBody = body
            }
            let (data, response) = try await session.data(for: req)
            precondition((response as? HTTPURLResponse)?.statusCode == status, "unexpected HTTP status for \(path)")
            return try JSONSerialization.jsonObject(with: data) as! [String: Any]
        }
        _ = try await request("/probe/ping", 200)
        let probe = try await request("/probe/burst", 200, body: Data(count: 512 * 1024))
        precondition(probe["bytes"] as? Int == 524288)
        for (query, count) in [("", 2_097_152), ("?bytes=0", 262_144), ("?bytes=bad", 2_097_152),
                               ("?bytes=524291", 524_291), ("?bytes=5000000", 4_194_304)] {
            let url = URL(string: "http://127.0.0.1:\(server.gatewayPort)/probe/download" + query)!
            let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 5))
            precondition((response as? HTTPURLResponse)?.statusCode == 200, "download probe was rejected")
            precondition(response.mimeType == "application/octet-stream")
            precondition(response.expectedContentLength == count && data.count == count)
            precondition(data.first == 0x5a && data.last == 0x5a)
        }
        _ = try await request("/probe/download", 403, body: Data())
        _ = try await request("/host/capabilities", 403)
        _ = try await request("/host/capabilities", 403, key: "wrong")
        // The mesh forward presents a loopback source. It must never access LAN approval.
        _ = try await request("/lan/request", 403, key: "a+b=", body: Data("{}".utf8))
        let caps = try await request("/host/capabilities", 200, key: "a+b=")
        precondition(caps["stream_port"] as? Int == 48191 && caps["hostname"] as? String == "Mac")
        server.configureLAN(deviceID: "host", addresses: [], pairingTag: "pair-tag",
                            discoverable: true, hostname: "Mac")
        let tagged = try await request("/host/capabilities", 200, key: "a+b=")
        precondition(tagged["pairing_code_tag"] as? String == "pair-tag" && tagged["device_id"] as? String == "host")
        let gateway = try await lanListener(server, .gateway)
        let video = try await lanListener(server, .stream)
        let otherPeer = try await lanListener(server, .stream, source: "192.168.1.54")
        defer { gateway.cancel(); video.cancel(); otherPeer.cancel() }
        let gatewayPort = gateway.port!.rawValue, videoPort = video.port!.rawValue
        let grant = try await approval(server) { path, body in
            try await request(path, 200, body: body, port: gatewayPort)
        }
        _ = try await request("/host/capabilities", 403, key: grant)
        _ = try await request("/host/capabilities", 200, key: grant, port: gatewayPort)
        // Run the shared Rust gateway client against the Swift host's real responses.
        let plan: StreamPlan = try await Core.call("prepare", [
            "port": gatewayPort, "secret": grant, "quality": "lan", "direct": true
        ])
        precondition(plan.streamPort == 48191 && plan.tier.bitrateKbps == 35_000)
        func socket(_ path: String, port: UInt16? = nil) -> URLSessionWebSocketTask {
            let url = URL(string: "ws://127.0.0.1:\(port ?? server.streamPort)/" + path)!
            let task = session.webSocketTask(with: url)
            task.resume()
            return task
        }
        func reject(_ path: String, port: UInt16? = nil) async {
            let task = socket(path, port: port)
            do {
                _ = try await task.receive()
                preconditionFailure("accepted a forbidden WebSocket connection")
            } catch {}
        }
        let path = "stream?secret=a%2Bb%3D&controller=%E6%A1%8C%E9%9D%A2+A&width=1280&height=720&fps=999&bitrate=1"
        let clipPath = "clipboard?secret=a%2Bb%3D"
        let key = Data([0x13, 65, 0, 1, 0])
        await reject("stream?secret=" + grant)
        let lanPath = "stream?secret=\(grant)&controller=changed&width=1280&height=720&fps=999&bitrate=1"
        await reject(lanPath, port: otherPeer.port!.rawValue)
        let lanStream = socket(lanPath, port: videoPort)
        _ = try await lanStream.receive()
        _ = try await request("/lan/request", 409, body: Data("{}".utf8), port: gatewayPort)
        await reject(clipPath, port: videoPort)
        let lanClip = "clipboard?secret=" + grant
        await reject(lanClip, port: otherPeer.port!.rawValue)
        let channel = socket(lanClip, port: videoPort)
        _ = try await channel.receive()
        _ = try await request("/host/disconnect", 403, key: "a+b=", body: Data())
        precondition(!disconnected)
        _ = try await request("/host/disconnect", 200, key: grant, body: Data(), port: gatewayPort)
        precondition(disconnected)
        disconnected = false
        await reject(lanPath, port: videoPort)
        _ = try await request("/host/capabilities", 403, key: grant, port: gatewayPort)
        precondition(!server.clipboardAllowed)
        await reject(clipPath)
        for flag in ["1", "TRUE"] {
            let viewer = socket(path + "&view_only=" + flag)
            _ = try await viewer.receive()
            precondition(!server.lan.accepts(grant, from: "192.168.1.55"), "previous approval survived another stream")
            try await viewer.send(.data(key))
            try await viewer.send(.data(Data([0x16]) + Data("中文".utf8)))
            // The following command confirms the preceding binary frame was processed.
            try await viewer.send(.string(#"{"type":"request_keyframe"}"#))
            for _ in 0..<50 where receivedCommand == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            precondition(receivedCommand == "request_keyframe")
            precondition(receivedInput.isEmpty, "view-only session forwarded keyboard input")
            await reject(clipPath)
            precondition(!server.clipboardAllowed)
            server.disconnect()
            receivedCommand = nil
            disconnected = false
        }
        await reject("stream?secret=wrong")
        await reject("terminal?secret=a%2Bb%3D")
        let stream = socket(path)
        guard case .string(let message) = try await stream.receive() else {
            preconditionFailure("missing hello")
        }
        precondition(message.contains("hello"))
        try await stream.send(.data(key))
        try await stream.send(.string(#"{"type":"fallback_h264"}"#))
        for _ in 0..<50 where receivedCommand == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(receivedInput == key && receivedCommand == "fallback_h264")
        await reject(path)
        precondition(server.clipboardAllowed)
        await reject("clipboard?secret=wrong")
        let clip = socket(clipPath)
        try await clipboard(clip, board: board)
        await reject(clipPath)
        _ = try await request("/host/disconnect", 403, key: "wrong", body: Data())
        precondition(!disconnected)
        _ = try await request("/host/disconnect", 200, key: "a+b=", body: Data())
        precondition(disconnected)
        do {
            _ = try await clip.receive()
            preconditionFailure("clipboard stayed connected after stream disconnect")
        } catch {}
        stream.cancel(with: .normalClosure, reason: nil)
        await reject(clipPath)
        disconnected = false
        let another = socket(path)
        _ = try await another.receive()
        server.stop()
        precondition(disconnected && server.gatewayPort == 0 && server.streamPort == 0)
        do {
            _ = try await another.receive()
            preconditionFailure("stream stayed connected after local stop")
        } catch {}
        try await server.start()
        _ = try await request("/probe/ping", 200)
    }

    @MainActor static func clipboard(_ socket: URLSessionWebSocketTask, board: NSPasteboard) async throws {
        guard case .string(let hello) = try await socket.receive(), hello.contains("host") else {
            preconditionFailure("host clipboard hello missing")
        }
        try await socket.send(.string(#"{"type":"hello","role":"controller","machine_id":"test-controller"}"#))
        try await socket.send(.string(#"{"type":"text","text":"spoofed","hash":"bad"}"#))
        try await Task.sleep(for: .milliseconds(450))
        precondition(board.string(forType: .string) == "private")

        let text = String(repeating: "a", count: 70_000)
        let hash = ClipboardChannel.hash("text", Data(text.utf8))
        try await socket.send(.string(#"{"type":"text","text":"\#(text)","hash":"\#(hash)"}"#))
        for _ in 0..<50 where board.string(forType: .string) != text {
            try await Task.sleep(for: .milliseconds(40))
        }
        precondition(board.string(forType: .string) == text)
        try await Task.sleep(for: .milliseconds(450))
        board.clearContents()
        board.setString("local change", forType: .string)
        guard case .string(let change) = try await socket.receive(), change.contains("local change") else {
            preconditionFailure("clipboard echoed a remote copy or exposed an earlier copy")
        }
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        let tag = ClipboardChannel.hash("img", png)
        try await socket.send(.string(#"{"type":"image_meta","id":"p","width":1,"height":1,"size":\#(png.count),"hash":"\#(tag)"}"#))
        try await socket.send(.data(Data([0x30, 1, 112]) + png))
        for _ in 0..<50 where board.data(forType: .png) == nil {
            try await Task.sleep(for: .milliseconds(40))
        }
        precondition(board.data(forType: .png) == png)
    }

    static func encoderDrops() throws {
        for flags: VTEncodeInfoFlags in [.frameDropped, [.asynchronous, .frameDropped]] {
            do {
                _ = try HostEncoder.output(status: noErr, flags: flags, sample: nil, timestamp: 1)
                preconditionFailure("A dropped frame cannot produce video")
            } catch is HostEncoder.DroppedFrame {}
        }
        // A malformed success and a real session error still need the existing recovery path.
        for (status, flags) in [(noErr, VTEncodeInfoFlags()), (kVTInvalidSessionErr, .frameDropped)] {
            do {
                _ = try HostEncoder.output(status: status, flags: flags, sample: nil, timestamp: 2)
                preconditionFailure("Missing samples cannot produce video")
            } catch let error as HostEncoder.Failure {
                precondition(error.status == status)
            }
        }
    }

    @MainActor static func receiverBackpressure() async throws {
        let output = HostVideoOutput()
        defer { output.stop() }
        let query = ["video_ack": "1", "abr": "1", "bitrate": "35000"]
        let options = HostOptions(query, directLAN: true)
        precondition(options.videoAck && !options.resolutionLocked && options.size(width: 3840, height: 2160) == (1920, 1080))
        precondition(HostRateControl(options).frameLimit(options) == 3)
        precondition(!HostOptions(query).videoAck && !HostOptions(query, forceViewOnly: true, directLAN: true).videoAck)
        precondition(!HostOptions([:], directLAN: true).videoAck)
        let oldViewer = HostOptions(["bitrate": "35000"], directLAN: true)
        precondition(!oldViewer.videoAck && oldViewer.size(width: 3840, height: 2160) == (1920, 1080))
        for lock in [["res_locked": "1"], ["abr": "0"]] {
            let fixed = HostOptions(query.merging(lock) { _, value in value }, directLAN: true)
            precondition(fixed.size(width: 3840, height: 2160) == (3840, 2160))
        }
        var stamps = [UInt64]()
        output.configure(width: 640, height: 360, options: options, bitrate: 2000, limit: 2) { result, epoch in
            let frame = try! result.get()
            stamps.append(frame.packet.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 6, as: UInt64.self)) })
            // Local TCP writes complete immediately even while the receiver is far behind.
            output.sent(epoch)
        }
        func capture(_ count: Int) {
            output.queue.async {
                var image: CVPixelBuffer?
                precondition(CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, nil, &image) == noErr)
                for _ in 0..<count { output.capture(image!) }
            }
        }
        func wait(_ count: Int) async throws {
            for _ in 0..<100 where stamps.count < count { try await Task.sleep(for: .milliseconds(10)) }
            precondition(stamps.count == count)
        }
        for count in 1...3 {
            capture(1)
            try await wait(count)
        }
        capture(18)
        output.acknowledge(UInt64.max)
        try await Task.sleep(for: .milliseconds(300))
        precondition(stamps.count == 3, "Local send completion must not permit a growing queue at a stalled receiver")
        // A cumulative ack releases two slots; the 18 arrivals collapse to just the latest image.
        output.acknowledge(stamps[1])
        try await wait(4)
        capture(1)
        try await wait(5)
        output.acknowledge(stamps[0])
        output.acknowledge(stamps[1])
        output.requestKeyframe()
        try await Task.sleep(for: .milliseconds(80))
        precondition(stamps.count == 5, "Duplicate and stale feedback cannot create more send slots")
        output.acknowledge(stamps[4])
        try await wait(6)
        let peaks: HostVideoTiming = await withCheckedContinuation { reply in
            output.takeStats { _, _, timing in reply.resume(returning: timing) }
        }
        precondition(peaks.encodePeakUS > 0 && peaks.ackPeakUS >= 300_000, "A later quick frame must not hide a long wait")
        let reset: HostVideoTiming = await withCheckedContinuation { reply in
            output.takeStats { _, _, timing in reply.resume(returning: timing) }
        }
        precondition(reset.encodePeakUS == 0 && reset.ackPeakUS == 0)
    }

    @MainActor static func captureBackpressure() async throws {
        let output = HostVideoOutput()
        defer { output.stop() }
        var delivered = [(HostEncodedFrame, Int)]()
        var failure: Error?
        func configure(hevc: Bool) {
            let options = HostOptions(["codecs": hevc ? "hevc" : "h264"])
            output.configure(width: 640, height: 360, options: options, bitrate: 2000, limit: 1) { result, epoch in
                do { delivered.append((try result.get(), epoch)) }
                catch { failure = error }
            }
        }
        func waitForFrames(_ count: Int) async throws {
            for _ in 0..<200 where delivered.count < count {
                if let failure { throw failure }
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(delivered.count == count)
        }
        func metrics() async -> (Int, Int) {
            await withCheckedContinuation { reply in
                output.takeStats { inFlight, skipped, _ in reply.resume(returning: (inFlight, skipped)) }
            }
        }
        configure(hevc: false)
        precondition(!output.readyForInput, "Input must wait for the initial hello")
        output.queue.async {
            dispatchPrecondition(condition: .notOnQueue(.main))
            var image: CVPixelBuffer?
            precondition(CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, nil, &image) == noErr)
            for _ in 0..<8 { output.capture(image!) }
        }
        try await waitForFrames(1)
        let blocked = await metrics()
        precondition(blocked == (1, 6), "Hold the send slot and keep only the newest pending sample")
        precondition(delivered[0].0.codec?.hasPrefix("avc1.") == true)
        precondition(output.announce(delivered[0].1) && output.readyForInput)
        precondition(!output.announce(delivered[0].1), "One hello per encoder")
        output.sent(delivered[0].1)
        try await waitForFrames(2)

        // An outstanding send on the old codec must not release the new encoder's slot.
        configure(hevc: true)
        precondition(output.readyForInput, "A key or mouse release must still pass during reconfiguration")
        try await waitForFrames(3)
        precondition(delivered[2].0.codec?.hasPrefix("hev1.") == true)
        precondition(!output.announce(delivered[1].1) && output.announce(delivered[2].1))
        output.sent(delivered[1].1)
        let switched = await metrics()
        precondition(switched == (1, 0))
        output.sent(delivered[2].1)
        let idle = await metrics()
        precondition(idle == (0, 0))
        output.requestKeyframe()
        output.stop()
        precondition(!output.readyForInput && !output.announce(delivered[2].1))
        let stopped = await metrics()
        precondition(stopped == (0, 0) && delivered.count == 3 && failure == nil)
    }
}
