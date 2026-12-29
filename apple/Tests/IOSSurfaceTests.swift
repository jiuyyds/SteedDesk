import UIKit

/// Exercise the same controls used by the viewer in a foreground simulator window.
@MainActor
enum IOSSurfaceTests {
    static func latencyUpdates() {
        for route in ["lan", "p2p", "relay"] {
            let host = route == "lan" ? "192.168.1.2" : "127.0.0.1"
            let url = URL(string: "ws://\(host):48191/stream?secret=x&route=\(route)&rtt_ms=1.25")!
            let session = ViewerSession(url: url)
            defer { session.stop() }
            precondition(session.rtt == 1.25)
            session.receiveControl(#"{"type":"telemetry","rtt_ms":12}"#)
            precondition(session.rtt == 12)
            session.receiveControl(#"{"type":"telemetry","rtt_ms":0}"#)
            precondition(session.rtt == 0)
        }
    }

    static func cursorNegotiation() {
        for route in ["lan", "p2p", "relay"] {
            let host = route == "lan" ? "192.168.1.2" : "127.0.0.1"
            let url = "ws://\(host):48191/stream?secret=x&route=\(route)&local_cursor=0"
            for suffix in ["", "&view_only=1"] {
                let request = ViewerEndpoint(URL(string: url + suffix)!)!.streamRequestURL
                let items = URLComponents(url: request, resolvingAgainstBaseURL: false)!.queryItems!
                let values = items.filter { $0.name == "local_cursor" }.compactMap(\.value)
                precondition(values == ["1"], "Request a cursor on \(route)\(suffix)")
                if !suffix.isEmpty {
                    precondition(!items.contains { $0.name == "split_control" || $0.name == "video_ack" })
                }
            }
        }

        let session = ViewerSession(url: URL(string: "ws://127.0.0.1:48191/stream?secret=x&route=p2p")!)
        defer { session.stop() }
        session.receiveControl(#"{"type":"hello","local_cursor":true,"cursor_in_video":false}"#)
        session.receiveControl(#"{"type":"pointer_position","id":1,"follow":true,"x":240,"y":90,"width":320,"height":180}"#)
        precondition(session.showsLocalPointer && session.position == CGPoint(x: 0.75, y: 0.5))
        session.receiveControl(#"{"type":"cursor_state","cursor_in_video":true}"#)
        session.click(0, at: CGPoint(x: 0.3, y: 0.5))
        precondition(!session.showsLocalPointer, "Do not duplicate the captured cursor on click")
    }

    static func legacyCursor() {
        let session = ViewerSession(url: URL(string: "ws://127.0.0.1:48191/stream?secret=x&route=relay")!)
        defer { session.stop() }
        session.receiveControl(#"{"type":"hello","encoder":"Media Foundation"}"#)
        precondition(session.showsLocalPointer && session.position == CGPoint(x: 0.5, y: 0.5),
                     "Older Windows hosts can omit both the cursor and its position")
        var redraws = 0
        session.onPointerChanged = { redraws += 1 }
        session.move(CGPoint(x: 0.2, y: 0.6))
        precondition(redraws == 1 && session.showsLocalPointer && session.position == CGPoint(x: 0.2, y: 0.6))
        session.receiveControl(#"{"type":"hello","platform":"windows","cursor_in_video":true}"#)
        precondition(!session.showsLocalPointer)
        session.receiveControl(#"{"type":"hello","encoder":"VideoToolbox"}"#)
        session.click(0, at: .zero)
        precondition(!session.showsLocalPointer, "Older Mac hosts already capture the cursor")
        session.receiveControl(#"{"type":"hello"}"#)
        session.click(0, at: .zero)
        precondition(!session.showsLocalPointer, "An unidentified host may already include its cursor")
    }

    static func localPointer() {
        let pointer = ViewerPointerOverlay(idiom: .phone)
        let tablet = ViewerPointerOverlay(idiom: .pad)
        precondition(abs(pointer.layer.frame.width - 7.5) < 0.01 && tablet.layer.frame.width == 15)
        precondition(pointer.layer.anchorPoint == .zero && tablet.layer.anchorPoint == .zero)
        let parent = CALayer()
        parent.addSublayer(pointer.layer)
        var viewport = ViewerViewport()
        let point = CGPoint(x: 0.25, y: 0.75)
        pointer.update(visible: true, point: point, viewport: viewport)
        precondition(pointer.layer.isHidden, "Wait for an actual video rect")

        let landscape = CGRect(x: 0, y: 0, width: 400, height: 300)
        let video = CGSize(width: 800, height: 400)
        viewport.layout(in: landscape, video: video)
        pointer.update(visible: true, point: point, viewport: viewport)
        precondition(!pointer.layer.isHidden && pointer.layer.position == CGPoint(x: 100, y: 200))
        let size = pointer.layer.bounds.size
        precondition(size.width > 0 && size.height > 0 && pointer.layer.anchorPoint == .zero)
        viewport.pinch(by: 2, at: CGPoint(x: 200, y: 150))
        viewport.pan(by: CGPoint(x: 60, y: -20))
        pointer.update(visible: true, point: point, viewport: viewport)
        precondition(pointer.layer.position == CGPoint(x: 60, y: 230) && pointer.layer.bounds.size == size)
        viewport.layout(in: landscape, video: video, focus: point, visibleBottom: 160)
        pointer.update(visible: true, point: point, viewport: viewport)
        precondition(pointer.layer.position == CGPoint(x: 60, y: 144), "Apply the same keyboard offset as the video")
        viewport.layout(in: CGRect(x: 0, y: 0, width: 300, height: 400), video: video, focus: point)
        let moved = viewport.movePointer(from: point, by: CGPoint(x: 200, y: -30))
        pointer.update(visible: true, point: moved, viewport: viewport)
        precondition(pointer.layer.position == CGPoint(x: 272, y: 195), "Follow a trackpad pan after rotation")
        pointer.update(visible: false, point: moved, viewport: viewport)
        precondition(pointer.layer.isHidden && pointer.layer.animationKeys()?.isEmpty != false)
    }

    static func run(in view: UIView) {
        latencyUpdates()
        cursorNegotiation()
        legacyCursor()
        localPointer()
        let session = ViewerSession(url: URL(string: "ws://127.0.0.1:48191/stream?secret=x")!)
        session.receiveControl(#"{"type":"hello","supports_text_input":true}"#)
        let canvas = ViewerSurface.Canvas(frame: view.bounds)
        canvas.session = session
        view.addSubview(canvas)
        defer { canvas.removeFromSuperview(); session.stop() }
        canvas.update(mouse: false, fitRequest: 0)
        precondition(canvas.trackpadEnabled, "Control starts in pointer mode before the panel opens")
        canvas.update(mouse: true, fitRequest: 0)
        canvas.layoutIfNeeded()
        let pad = canvas.subviews.compactMap { $0 as? ViewerMousePad }.first!
        precondition(canvas.bounds.contains(pad.frame))
        var actions: [ViewerMousePad.Action] = []
        pad.onAction = { actions.append($0) }
        func buttons(in node: UIView) -> [UIButton] {
            node.subviews.compactMap { $0 as? UIButton } + node.subviews.flatMap(buttons)
        }
        let controls = buttons(in: pad)
        let trackpad = controls.first { $0.accessibilityLabel == "移动指针" }!
        precondition(trackpad.isSelected && canvas.trackpadEnabled)
        session.receiveControl(#"{"type":"pointer_position","id":2,"x":160,"y":180,"width":640,"height":360}"#)
        precondition(session.position == CGPoint(x: 0.25, y: 0.5))
        trackpad.sendActions(for: .touchUpInside)
        canvas.update(mouse: true, fitRequest: 0)
        precondition(!canvas.trackpadEnabled)
        trackpad.sendActions(for: .touchUpInside)
        precondition(actions.isEmpty && pad.trackpadEnabled, "Entering trackpad mode must not click the remote desktop")
        session.receiveControl(#"{"type":"pointer_position","id":3,"x":320,"y":90,"width":640,"height":360}"#)
        precondition(session.position == CGPoint(x: 0.5, y: 0.25), "Recheck the host cursor on activation")
        canvas.update(mouse: true, fitRequest: 0)
        precondition(trackpad.isSelected && trackpad.configuration?.title == "移动指针")
        trackpad.sendActions(for: .touchUpInside)
        precondition(actions.isEmpty && !pad.trackpadEnabled && trackpad.accessibilityLabel == "移动指针")
        let left = controls.first { $0.accessibilityLabel == "左键" }!
        left.sendActions(for: .touchUpInside)
        controls.first { $0.accessibilityLabel == "右键" }!.sendActions(for: .touchUpInside)
        controls.first { $0.accessibilityLabel == "向上滚动" }?.sendActions(for: .touchUpInside)
        controls.first { $0.accessibilityLabel == "向下滚动" }?.sendActions(for: .touchUpInside)
        precondition(actions == [.click(0), .click(2), .wheel(120), .wheel(-120)])

        let hold = controls.first { $0.accessibilityLabel == "长按" }!
        actions.removeAll()
        precondition(!hold.isSelected && !left.isSelected)
        hold.sendActions(for: .touchUpInside)
        precondition(hold.isSelected && left.isSelected && actions == [.drag(true)])
        trackpad.sendActions(for: .touchUpInside)
        canvas.update(mouse: true, fitRequest: 0)
        precondition(trackpad.isSelected && left.isSelected && hold.isSelected)
        left.sendActions(for: .touchUpInside)
        precondition(!hold.isSelected && !left.isSelected && trackpad.isSelected)
        precondition(actions == [.drag(true), .drag(false)], "Tapping left must release without another click")

        actions.removeAll()
        hold.sendActions(for: .touchUpInside)
        hold.sendActions(for: .touchUpInside)
        precondition(!hold.isSelected && !left.isSelected && actions == [.drag(true), .drag(false)])
        left.sendActions(for: .touchUpInside)
        precondition(actions.last == .click(0), "Exiting long press must restore ordinary clicks")

        hold.sendActions(for: .touchUpInside)
        session.releaseInput()
        precondition(!left.isSelected && !hold.isSelected, "A session reset must clear the held button")
        hold.sendActions(for: .touchUpInside)
        session.click(0, at: .zero)
        session.receiveControl(#"{"type":"text_focus","id":1,"editable":true}"#)
        canvas.update(mouse: false, fitRequest: 0)
        precondition(pad.superview == nil)
        precondition(canvas.trackpadEnabled, "Opening the keyboard preserves pointer mode")
        precondition(!left.isSelected && !hold.isSelected && actions.last == .drag(false))
        let field = canvas.subviews.compactMap { $0 as? ViewerTextField }.first!
        precondition(field.isFirstResponder)
        canvas.layoutIfNeeded()
        precondition(!buttons(in: canvas).contains { $0.accessibilityLabel == "收起键盘" })
        session.click(0, at: .zero)
        if UIDevice.current.userInterfaceIdiom == .phone {
            let accessory = field.inputAccessoryView as! UIInputView
            precondition(accessory.inputViewStyle == .keyboard)
            accessory.layoutIfNeeded()
            let dismiss = buttons(in: accessory).first { $0.accessibilityLabel == "收起键盘" }!
            precondition(dismiss.currentImage != nil && dismiss.bounds.width >= 44 && dismiss.bounds.height >= 44)
            dismiss.sendActions(for: .touchUpInside)
        } else {
            let toolbar = field.inputAccessoryView as! UIToolbar
            let dismiss = toolbar.items!.last!
            precondition(toolbar.bounds.height >= 44 && dismiss.title == "收起键盘")
            precondition(UIApplication.shared.sendAction(dismiss.action!, to: dismiss.target, from: dismiss, for: nil))
        }
        precondition(!field.isFirstResponder)
        session.receiveControl(#"{"type":"text_focus","id":2,"editable":true}"#)
        precondition(!session.keyboardVisible, "A late focus reply must not reopen the keyboard")
        canvas.update(mouse: false, fitRequest: 0)
        precondition(field.superview == nil && canvas.isFirstResponder)
        canvas.update(mouse: true, fitRequest: 0)
        let restored = canvas.subviews.compactMap { $0 as? ViewerMousePad }.first!
        precondition(restored.trackpadEnabled && trackpad.isSelected, "Reopening the panel must enable trackpad mode")
        precondition(canvas.trackpadEnabled)
        let terminal = UITextField(frame: CGRect(x: 20, y: 64, width: 200, height: 32))
        view.addSubview(terminal)
        precondition(terminal.becomeFirstResponder())
        canvas.update(mouse: false, fitRequest: 0)
        precondition(canvas.trackpadEnabled, "Closing the mouse panel preserves pointer mode")
        precondition(terminal.isFirstResponder, "Telemetry must not steal keyboard focus from a sheet")
        terminal.removeFromSuperview()
        session.receiveControl(#"{"type":"hello","view_only":true}"#)
        canvas.update(mouse: true, fitRequest: 0)
        precondition(!canvas.trackpadEnabled)
        precondition(!canvas.isFirstResponder && !canvas.subviews.contains { $0 is ViewerMousePad })
    }
}
