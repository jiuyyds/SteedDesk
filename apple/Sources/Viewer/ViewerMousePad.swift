#if os(iOS)
import UIKit

/// UIPanGestureRecognizer omits the distance traveled before the pan is recognized.
final class ViewerPointerPan: UIPanGestureRecognizer {
    private var start: CGPoint?
    var isSingleTouch: Bool { start != nil }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        // A previous tap can still be awaiting its double-tap timeout. Count only fingers down now.
        start = numberOfTouches == 1 ? touches.first?.location(in: view) : nil
    }

    var finished: Bool { state == .ended || state == .cancelled || state == .failed }

    func takeDelta() -> CGPoint {
        defer { setTranslation(.zero, in: view) }
        guard state == .began, let start else { return translation(in: view) }
        let point = location(in: view)
        return CGPoint(x: point.x - start.x, y: point.y - start.y)
    }
}

/// A separate touch surface, so moving the panel or its pointer never pans the video.
final class ViewerMousePad: UIVisualEffectView {
    enum Action: Equatable {
        case click(UInt8, count: Int = 1)
        case move(CGPoint, finished: Bool)
        case drag(Bool)
        case wheel(Int)
    }

    var onAction: ((Action) -> Void)?
    var onTrackpadChanged: ((Bool) -> Void)?
    private var origin: CGPoint?
    private let left = UIButton(type: .system)
    private let right = UIButton(type: .system)
    private let trackpad = UIButton(type: .system)
    private let hold = UIButton(type: .system)
    private lazy var leftTaps = UITapGestureRecognizer.primaryClicks(target: self, action: #selector(primaryClick))
    var trackpadEnabled: Bool { trackpad.isSelected }
    var holdingLeft: Bool { hold.isSelected }

    init(delegate: UIGestureRecognizerDelegate) {
        super.init(effect: UIBlurEffect(style: .systemChromeMaterialDark))
        layer.cornerRadius = 22
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        clipsToBounds = true
        overrideUserInterfaceStyle = .dark

        let handle = UIView()
        let grip = UIView()
        grip.backgroundColor = .tertiaryLabel
        grip.layer.cornerRadius = 2.5
        grip.translatesAutoresizingMaskIntoConstraints = false
        handle.addSubview(grip)
        handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(reposition)))

        func control(_ button: UIButton, title: String, icon: String? = nil) {
            var style = UIButton.Configuration.filled()
            style.baseForegroundColor = .white
            style.cornerStyle = .medium
            style.title = title
            style.buttonSize = .small
            style.image = icon.flatMap { UIImage(systemName: $0) }
            style.imagePadding = 5
            button.configuration = style
            button.configurationUpdateHandler = { button in
                button.configuration?.baseBackgroundColor = button.isSelected ? .systemBlue : .white.withAlphaComponent(0.14)
            }
            button.accessibilityLabel = title
        }

        control(left, title: "左键")
        control(right, title: "右键")
        right.addAction(UIAction { [weak self] _ in self?.onAction?(.click(2)) }, for: .touchUpInside)
        control(hold, title: "长按")
        updateHoldHints()
        hold.addTarget(self, action: #selector(toggleHold), for: .touchUpInside)

        func step(_ up: Bool) -> UIButton {
            let button = UIButton(type: .system)
            button.tintColor = .white
            button.accessibilityLabel = up ? "向上滚动" : "向下滚动"
            let icon = UIImage(systemName: up ? "chevron.up" : "chevron.down",
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
            button.setImage(icon, for: .normal)
            button.addAction(UIAction { [weak self] _ in self?.onAction?(.wheel(up ? 120 : -120)) },
                             for: .touchUpInside)
            return button
        }
        let label = UILabel()
        label.text = "滚动"
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textAlignment = .center
        label.textColor = .secondaryLabel
        label.accessibilityLabel = "上下滑动滚轮"
        let up = step(true), down = step(false)
        let wheel = UIStackView(arrangedSubviews: [up, label, down])
        wheel.axis = .vertical
        up.heightAnchor.constraint(equalTo: down.heightAnchor).isActive = true
        wheel.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(scroll)))

        let buttons = UIStackView(arrangedSubviews: [left, wheel, right])
        control(trackpad, title: "移动指针", icon: "cursorarrow.motionlines")
        trackpad.accessibilityHint = "开启触控板，在画面任意位置滑动来移动指针"
        trackpad.addTarget(self, action: #selector(toggleTrackpad), for: .touchUpInside)
        trackpad.addGestureRecognizer(ViewerPointerPan(target: self, action: #selector(movePointer)))

        let drag = ViewerPointerPan(target: self, action: #selector(movePointer))
        left.addGestureRecognizer(drag)
        for tap in leftTaps {
            tap.delegate = delegate
            tap.require(toFail: drag)
            left.addGestureRecognizer(tap)
        }
        left.addTarget(self, action: #selector(activate), for: .touchUpInside)

        let bottom = UIStackView(arrangedSubviews: [trackpad, hold])
        bottom.spacing = 6
        let stack = UIStackView(arrangedSubviews: [handle, buttons, bottom])
        stack.axis = .vertical
        stack.setCustomSpacing(6, after: buttons)
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 9),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -9),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -9),
            grip.centerXAnchor.constraint(equalTo: handle.centerXAnchor),
            grip.centerYAnchor.constraint(equalTo: handle.centerYAnchor),
            grip.widthAnchor.constraint(equalToConstant: 38),
            grip.heightAnchor.constraint(equalToConstant: 5),
            handle.heightAnchor.constraint(equalToConstant: 30),
            hold.widthAnchor.constraint(equalTo: right.widthAnchor),
            left.widthAnchor.constraint(equalTo: right.widthAnchor),
            wheel.widthAnchor.constraint(equalToConstant: 54),
            buttons.heightAnchor.constraint(equalToConstant: 76)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func place(in bounds: CGRect) {
        let area = bounds.insetBy(dx: 10, dy: 10)
        let width = min(222, area.width)
        let height = min(185, area.height)
        let x = area.maxX - width, y = area.maxY - height
        frame = CGRect(x: min(x, max(area.minX, origin?.x ?? x)),
                       y: min(y, max(area.minY, origin?.y ?? y)), width: width, height: height)
    }

    @objc private func reposition(_ gesture: UIPanGestureRecognizer) {
        guard let parent = superview else { return }
        let delta = gesture.translation(in: parent)
        gesture.setTranslation(.zero, in: parent)
        origin = frame.offsetBy(dx: delta.x, dy: delta.y).origin
        place(in: parent.bounds)
    }

    @objc private func primaryClick(_ gesture: UITapGestureRecognizer) {
        clickLeft(count: gesture.numberOfTapsRequired)
    }

    private func clickLeft(count: Int = 1) {
        if holdingLeft { setHoldingLeft(false) }
        else { onAction?(.click(0, count: count)) }
    }

    private func updateHoldHints() {
        hold.accessibilityHint = holdingLeft ? "松开左键" : "按住左键，直到再次轻点长按或左键"
        left.accessibilityHint = holdingLeft ? "轻点松开左键" : "轻点单击，连点两次双击，按住滑动可拖拽"
    }

    @objc private func toggleHold() {
        setHoldingLeft(!holdingLeft)
    }

    func setHoldingLeft(_ held: Bool) {
        guard holdingLeft != held else { return }
        hold.isSelected = held
        left.isSelected = held
        // Cancel pending clicks and release on the first tap without waiting for a double tap.
        for tap in leftTaps {
            tap.isEnabled = false
            tap.isEnabled = !held || tap.numberOfTapsRequired == 1
        }
        updateHoldHints()
        onAction?(.drag(held))
    }

    @objc private func toggleTrackpad() {
        setTrackpadEnabled(!trackpadEnabled)
    }

    func setTrackpadEnabled(_ enabled: Bool) {
        guard enabled != trackpadEnabled else { return }
        trackpad.isSelected = enabled
        trackpad.accessibilityHint = trackpadEnabled ? "恢复单指拖动平移画面" : "开启触控板，在画面任意位置滑动来移动指针"
        onTrackpadChanged?(trackpadEnabled)
    }

    @objc private func activate(_ sender: UIButton, event: UIEvent?) {
        // Touches are handled by the recognizers. Keep non-touch button activation accessible.
        if event?.type != .touches { clickLeft() }
    }

    @objc private func movePointer(_ gesture: ViewerPointerPan) {
        let dragging = gesture.view === left && !holdingLeft
        if dragging && gesture.state == .began { onAction?(.drag(true)) }
        onAction?(.move(gesture.takeDelta(), finished: gesture.finished))
        if dragging && gesture.finished { onAction?(.drag(false)) }
    }

    @objc private func scroll(_ gesture: UIPanGestureRecognizer) {
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        let ticks = Int(delta.y * 6)
        if ticks != 0 { onAction?(.wheel(ticks)) }
    }
}
#endif
