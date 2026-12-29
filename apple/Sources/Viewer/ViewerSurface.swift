import AVFoundation
import SwiftUI

#if os(macOS)
struct ViewerSurface: NSViewRepresentable {
    let session: ViewerSession

    func makeNSView(context: Context) -> Canvas {
        let view = Canvas(frame: .zero)
        view.session = session
        view.wantsLayer = true
        view.layer?.addSublayer(session.layer)
        return view
    }

    func updateNSView(_ view: Canvas, context: Context) {}

    final class Canvas: NSView {
        weak var session: ViewerSession?
        private var tracking: NSTrackingArea?
        override var acceptsFirstResponder: Bool { session?.viewOnly == false }
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if acceptsFirstResponder { window?.makeFirstResponder(self) }
        }

        override func layout() {
            super.layout()
            session?.layoutVideo(in: bounds)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking {
                removeTrackingArea(tracking)
                self.tracking = nil
            }
            guard session?.viewOnly == false else { return }
            let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        private func point(_ event: NSEvent, clamp: Bool = false) -> CGPoint? {
            ViewerInput.normalized(convert(event.locationInWindow, from: nil), in: bounds,
                                   video: session?.videoSize ?? .zero, clamp: clamp)
        }

        private func button(_ event: NSEvent, down: Bool) {
            guard session?.canControl == true else { return }
            if down { window?.makeFirstResponder(self) }
            guard let point = point(event, clamp: !down), (0...4).contains(event.buttonNumber) else { return }
            let buttons: [UInt8] = [0, 2, 1, 3, 4]
            session?.button(buttons[event.buttonNumber], down: down, at: point)
        }

        override func mouseDown(with event: NSEvent) { button(event, down: true) }
        override func mouseUp(with event: NSEvent) { button(event, down: false) }
        override func rightMouseDown(with event: NSEvent) { button(event, down: true) }
        override func rightMouseUp(with event: NSEvent) { button(event, down: false) }
        override func otherMouseDown(with event: NSEvent) { button(event, down: true) }
        override func otherMouseUp(with event: NSEvent) { button(event, down: false) }
        override func mouseMoved(with event: NSEvent) {
            if let point = point(event) { session?.move(point) }
        }
        override func mouseDragged(with event: NSEvent) {
            if let point = point(event, clamp: true) { session?.move(point) }
        }
        override func rightMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
        override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }

        override func scrollWheel(with event: NSEvent) {
            guard let point = point(event) else { return }
            session?.move(point)
            let factor: CGFloat = event.hasPreciseScrollingDeltas ? 6 : 120
            session?.scroll(x: Int(-event.scrollingDeltaX * factor), y: Int(event.scrollingDeltaY * factor))
        }

        private func send(_ event: NSEvent, down: Bool) {
            guard let vk = ViewerKey.macKeyCodes[event.keyCode] else { return }
            let key = ViewerKey(vk: vk, extended: event.keyCode == 76 ? true : nil)
            if down { session?.macDown(key, flags: event.modifierFlags, equivalent: false) }
            else { session?.key(key, down: false) }
        }

        override func keyDown(with event: NSEvent) { send(event, down: true) }
        override func keyUp(with event: NSEvent) { send(event, down: false) }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            // Send familiar editing shortcuts while the desktop is focused. Keep system/window commands local.
            guard let session, session.canControl, window?.firstResponder === self,
                  event.modifierFlags.contains(.command), [0, 6, 7, 8, 9, 1, 3].contains(event.keyCode),
                  let vk = ViewerKey.macKeyCodes[event.keyCode] else { return super.performKeyEquivalent(with: event) }
            session.macDown(ViewerKey(vk: vk), flags: event.modifierFlags, equivalent: true)
            return true
        }
        override func flagsChanged(with event: NSEvent) {
            guard let session, let vk = ViewerKey.macKeyCodes[event.keyCode] else { return }
            let flag: NSEvent.ModifierFlags
            switch event.keyCode {
            case 54, 55:
                session.commandChanged(vk, active: event.modifierFlags.contains(.command))
                return
            case 56, 60: flag = .shift
            case 58, 61: flag = .option
            case 59, 62: flag = .control
            case 57:
                session.chord([0x14])
                return
            default: return
            }
            let key = ViewerKey(vk: vk)
            session.key(key, down: event.modifierFlags.contains(flag) && !session.isDown(key))
        }

        override func resignFirstResponder() -> Bool {
            session?.releaseInput()
            return super.resignFirstResponder()
        }
    }
}
#else
/// A sibling of the video layer keeps the hotspot in viewport coordinates
/// while the arrow itself stays the same size in UIKit points.
@MainActor
final class ViewerPointerOverlay {
    let layer = CAShapeLayer()

    init(idiom: UIUserInterfaceIdiom) {
        let arrow = CGMutablePath()
        arrow.addLines(between: [
            .zero, CGPoint(x: 0, y: 17), CGPoint(x: 4.5, y: 13),
            CGPoint(x: 8, y: 20.5), CGPoint(x: 11.5, y: 19),
            CGPoint(x: 8, y: 11.5), CGPoint(x: 14, y: 11.5)
        ])
        arrow.closeSubpath()
        layer.bounds = CGRect(x: 0, y: 0, width: 15, height: 22)
        layer.anchorPoint = .zero
        if idiom == .phone {
            // Scale around the arrow tip so the click stays on the same remote pixel.
            layer.setAffineTransform(CGAffineTransform(scaleX: 0.5, y: 0.5))
        }
        layer.path = arrow
        layer.fillColor = UIColor.white.cgColor
        layer.strokeColor = UIColor.black.cgColor
        layer.lineWidth = 1.4
        layer.lineJoin = .round
        layer.isHidden = true
    }

    func update(visible: Bool, point: CGPoint, viewport: ViewerViewport) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = !visible || viewport.frame.isEmpty
        if !layer.isHidden { layer.position = viewport.location(of: point) }
        CATransaction.commit()
    }
}

extension UITapGestureRecognizer {
    /// Let UIKit decide timing and movement tolerance. A double tap reports the first tap's location.
    static func primaryClicks(target: Any, action: Selector) -> [UITapGestureRecognizer] {
        let single = UITapGestureRecognizer(target: target, action: action)
        let double = UITapGestureRecognizer(target: target, action: action)
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        for tap in [single, double] {
            tap.allowedTouchTypes = [UITouch.TouchType.direct, .pencil, .indirectPointer].map { NSNumber(value: $0.rawValue) }
            tap.buttonMaskRequired = .primary
        }
        return [single, double]
    }
}

struct ViewerSurface: UIViewRepresentable {
    @ObservedObject var session: ViewerSession
    let mouse: Bool
    let fitRequest: Int

    func makeUIView(context: Context) -> Canvas {
        let view = Canvas(frame: .zero)
        view.session = session
        return view
    }

    func updateUIView(_ view: Canvas, context: Context) {
        if view.session !== session { view.session = session }
        view.update(mouse: mouse, fitRequest: fitRequest)
    }

    final class Canvas: UIView, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
        weak var session: ViewerSession? {
            didSet {
                if oldValue?.layer.superlayer === video.layer {
                    oldValue?.onPointerChanged = nil
                    oldValue?.onInputReleased = nil
                    oldValue?.layer.removeFromSuperlayer()
                }
                if let session { video.layer.insertSublayer(session.layer, below: pointer.layer) }
                session?.onPointerChanged = { [weak self] in self?.updatePointer() }
                session?.onInputReleased = { [weak self] in
                    self?.dragging = false
                    self?.pad?.setHoldingLeft(false)
                }
                updatePointer()
            }
        }
        private let video = UIView()
        private let pointer = ViewerPointerOverlay(idiom: UIDevice.current.userInterfaceIdiom)
        private lazy var systemPointer = UIPointerInteraction(delegate: self)
        private var hiddenPointerRect = CGRect.zero
        private var viewport = ViewerViewport()
        private var fitRequest = 0
        private var wasControllable = false
        private var field: ViewerTextField?
        private var pad: ViewerMousePad?
        var trackpadEnabled: Bool { session?.canControl == true && (pad?.trackpadEnabled ?? true) }
        private var dragging = false
        private var holdPoint: CGPoint?
        private let pan = ViewerPointerPan()
        private let pinch = UIPinchGestureRecognizer()

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            video.isMultipleTouchEnabled = true
            video.layer.addSublayer(pointer.layer)
            video.addInteraction(systemPointer)
            addSubview(video)
            installGestures()
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var canBecomeFirstResponder: Bool { session?.canControl == true && field == nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { pointer.layer.contentsScale = window.screen.scale }
            if window != nil && canBecomeFirstResponder { becomeFirstResponder() }
        }

        func update(mouse: Bool, fitRequest: Int) {
            guard let session else { return }
            let restoreFocus = !wasControllable || field != nil
            if !wasControllable && session.canControl && !mouse { session.requestPointerPosition() }
            wasControllable = session.canControl
            if self.fitRequest != fitRequest {
                self.fitRequest = fitRequest
                viewport.reset()
            }
            if session.canControl && mouse && !session.keyboardVisible {
                if pad?.superview == nil {
                    let panel = pad ?? ViewerMousePad(delegate: self)
                    panel.onAction = { [weak self] in self?.mouseAction($0) }
                    panel.onTrackpadChanged = { [weak self] enabled in
                        self?.updatePointer()
                        if enabled { self?.session?.requestPointerPosition() }
                    }
                    pad = panel
                    addSubview(panel)
                    if panel.trackpadEnabled { session.requestPointerPosition() }
                    else { panel.setTrackpadEnabled(true) }
                }
            } else if let pad {
                pad.setHoldingLeft(false)
                if dragging && pad.superview != nil { endDrag() }
                pad.removeFromSuperview()
                if !session.canControl { self.pad = nil }
            }
            if session.canControl && session.keyboardVisible {
                if field == nil {
                    let input = ViewerTextField(onText: { [weak session] in session?.typeText($0) },
                                                onDelete: { [weak session] in session?.chord([8]) })
                    input.onDismiss = { [weak session] in session?.setKeyboard(false) }
                    field = input
                    input.translatesAutoresizingMaskIntoConstraints = false
                    addSubview(input)
                    // Keep unfinished IME composition above the keyboard without resizing the video.
                    let width = input.widthAnchor.constraint(equalToConstant: 320)
                    width.priority = .defaultHigh
                    NSLayoutConstraint.activate([
                        input.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor, constant: -6),
                        input.centerXAnchor.constraint(equalTo: safeAreaLayoutGuide.centerXAnchor),
                        input.heightAnchor.constraint(equalToConstant: 34),
                        input.widthAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.widthAnchor, constant: -16),
                        width
                    ])
                }
            } else {
                if let field {
                    field.onDismiss = nil
                    field.resignFirstResponder()
                    field.removeFromSuperview()
                    self.field = nil
                }
                if !session.canControl && isFirstResponder { _ = resignFirstResponder() }
                if restoreFocus && window != nil && canBecomeFirstResponder && !isFirstResponder {
                    becomeFirstResponder()
                }
            }
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let session else { return }
            video.frame = bounds
            let typing = field != nil && keyboardLayoutGuide.layoutFrame.minY < bounds.maxY
            viewport.layout(in: bounds, video: session.displaySize, focus: typing ? session.position : nil,
                            visibleBottom: typing ? field?.frame.minY : nil)
            session.layoutVideo(in: viewport.frame)
            updatePointer()
            pad?.place(in: bounds)
        }

        private func updatePointer() {
            pointer.update(visible: session?.showsLocalPointer == true,
                           point: session?.position ?? .zero, viewport: viewport)
            let hide = !pointer.layer.isHidden && session?.canControl == true && !trackpadEnabled
            let rect = hide ? viewport.frame.intersection(video.bounds) : .zero
            if hiddenPointerRect != rect {
                hiddenPointerRect = rect
                systemPointer.invalidate()
            }
        }

        func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest,
                                defaultRegion: UIPointerRegion) -> UIPointerRegion? {
            guard hiddenPointerRect.contains(request.location) else { return nil }
            return UIPointerRegion(rect: hiddenPointerRect, identifier: nil)
        }

        func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
            hiddenPointerRect.isEmpty ? nil : .hidden()
        }

        private func hardware(_ presses: Set<UIPress>, down: Bool) {
            for press in presses {
                if let usage = press.key?.keyCode.rawValue, let key = ViewerKey.hid(usage) {
                    session?.key(key, down: down)
                }
            }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) { hardware(presses, down: true) }
        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) { hardware(presses, down: false) }
        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { hardware(presses, down: false) }
        override func resignFirstResponder() -> Bool {
            session?.releaseInput()
            return super.resignFirstResponder()
        }

        // Touch and pointer clicks share UIKit's tap rules.
        private func installGestures() {
            let touches = [UITouch.TouchType.direct, .pencil].map { NSNumber(value: $0.rawValue) }
            let pointer = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
            pan.allowedTouchTypes = touches
            pan.maximumNumberOfTouches = 2
            pan.addTarget(self, action: #selector(panVideo))
            pinch.allowedTouchTypes = touches
            pinch.addTarget(self, action: #selector(pinchVideo))
            let primary = UITapGestureRecognizer.primaryClicks(target: self, action: #selector(click(_:)))
            let right = UITapGestureRecognizer(target: self, action: #selector(contextClick))
            right.allowedTouchTypes = touches
            right.numberOfTouchesRequired = 2
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(hold))
            hold.allowedTouchTypes = touches
            let secondary = UITapGestureRecognizer(target: self, action: #selector(contextClick))
            secondary.allowedTouchTypes = pointer
            secondary.buttonMaskRequired = .secondary
            let drag = ViewerPointerPan(target: self, action: #selector(pointerDrag))
            drag.allowedTouchTypes = pointer
            for tap in primary {
                tap.require(toFail: hold)
                tap.require(toFail: right)
                tap.require(toFail: drag)
            }
            for tap in primary + [right] { tap.require(toFail: pinch) }
            let wheel = UIPanGestureRecognizer(target: self, action: #selector(pointerWheel))
            wheel.allowedScrollTypesMask = .all
            wheel.allowedTouchTypes = []
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(hover))
            hover.allowedTouchTypes = pointer
            for gesture in [pan, pinch, right, hold, secondary, drag, wheel, hover] + primary {
                gesture.delegate = self
                video.addGestureRecognizer(gesture)
            }
        }

        override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            gesture === pan || gesture === pinch || session?.canControl == true
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let tap = gesture as? UITapGestureRecognizer else { return true }
            if tap.view === video, pad?.holdingLeft == true,
               tap.numberOfTouchesRequired == 1, tap.buttonMaskRequired == .primary {
                return false
            }
            guard tap.numberOfTapsRequired == 2 else { return true }
            // Forward modified clicks immediately, before the remote key-up can overtake them.
            return session?.hasHeldKeys != true
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // A delayed single tap must not keep the pan recognizer failed or cancel a new swipe.
            if gesture === pan && other is UITapGestureRecognizer || other === pan && gesture is UITapGestureRecognizer {
                return true
            }
            return (gesture === pan || gesture === pinch)
                && (other === pan || other === pinch || other is UILongPressGestureRecognizer)
        }

        @objc private func panVideo(_ gesture: ViewerPointerPan) {
            holdPoint = nil
            // Once a second finger joins, keep the rest of this gesture local to the viewport.
            if trackpadEnabled && gesture.isSingleTouch {
                mouseAction(.move(gesture.takeDelta(), finished: gesture.finished))
            } else {
                viewport.pan(by: gesture.translation(in: self))
                gesture.setTranslation(.zero, in: self)
                setNeedsLayout()
            }
        }

        @objc private func pinchVideo(_ gesture: UIPinchGestureRecognizer) {
            guard gesture.numberOfTouches == 2 else { return }
            holdPoint = nil
            viewport.pinch(by: gesture.scale, at: gesture.location(in: self))
            gesture.scale = 1
            setNeedsLayout()
        }

        private func inputPoint(at location: CGPoint) -> CGPoint? {
            trackpadEnabled ? session?.position : viewport.normalized(location)
        }

        private func click(_ button: UInt8, at location: CGPoint, count: Int = 1) {
            guard let session else { return }
            if canBecomeFirstResponder && !isFirstResponder { becomeFirstResponder() }
            let point = viewport.clickPoint(at: location, cursor: session.position)
            if point != session.position { session.move(point, force: true) }
            session.click(button, at: point, count: count)
        }

        @objc private func click(_ gesture: UITapGestureRecognizer) {
            guard pad?.holdingLeft != true else { return }
            click(0, at: gesture.location(in: self), count: gesture.numberOfTapsRequired)
        }

        @objc private func contextClick(_ gesture: UITapGestureRecognizer) {
            click(2, at: gesture.location(in: self))
        }

        @objc private func hold(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { holdPoint = gesture.location(in: self) }
            if gesture.state == .ended, let holdPoint { click(2, at: holdPoint) }
        }

        @objc private func hover(_ gesture: UIHoverGestureRecognizer) {
            guard !trackpadEnabled, let point = viewport.normalized(gesture.location(in: self)) else { return }
            session?.move(point)
        }

        @objc private func pointerWheel(_ gesture: UIPanGestureRecognizer) {
            let change = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            guard let point = inputPoint(at: gesture.location(in: self)) else { return }
            if gesture.state == .began { session?.move(point, force: true) }
            session?.scroll(x: Int(-change.x * 6), y: Int(change.y * 6))
        }

        @objc private func pointerDrag(_ gesture: ViewerPointerPan) {
            let location = gesture.location(in: self)
            if gesture.state == .began && !dragging {
                let delta = gesture.translation(in: self)
                guard let start = inputPoint(at: CGPoint(x: location.x - delta.x, y: location.y - delta.y)) else { return }
                dragging = true
                session?.button(0, down: true, at: start)
            }
            guard dragging else { return }
            if trackpadEnabled {
                mouseAction(.move(gesture.takeDelta(), finished: gesture.finished))
            } else if let point = viewport.normalized(location, clamp: true) {
                session?.move(point)
            }
            if gesture.finished && pad?.holdingLeft != true { endDrag() }
        }

        private func endDrag() {
            guard dragging, let session else { return }
            dragging = false
            session.button(0, down: false, at: session.position)
        }

        private func mouseAction(_ action: ViewerMousePad.Action) {
            guard let session, session.canControl else { return }
            let point = session.position
            switch action {
            case .click(let button, let count): session.click(button, at: point, count: count)
            case .drag(true):
                guard !dragging else { return }
                dragging = true
                session.button(0, down: true, at: point)
            case .drag(false): endDrag()
            case .move(let delta, let finished):
                guard !viewport.frame.isEmpty else { return }
                let previous = viewport.frame
                let target = viewport.movePointer(from: point, by: delta)
                if viewport.frame != previous {
                    session.layoutVideo(in: viewport.frame)
                    // A cropped edge can move even if the remote point is already clamped.
                    if target == point { updatePointer() }
                }
                session.move(target, force: finished)
            case .wheel(let ticks):
                session.move(point, force: true)
                session.scroll(x: 0, y: ticks)
            }
        }
    }
}
#endif
