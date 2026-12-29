#if os(iOS)
import UIKit

/// Keep composition in UIKit and forward only committed text to the remote host.
final class ViewerTextField: UITextField, UITextFieldDelegate {
    private let onText: (String) -> Void
    private let onDelete: () -> Void
    var onDismiss: (() -> Void)?

    init(onText: @escaping (String) -> Void, onDelete: @escaping () -> Void) {
        self.onText = onText
        self.onDelete = onDelete
        super.init(frame: .zero)
        delegate = self
        keyboardType = .default
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        if #available(iOS 17, *) { inlinePredictionType = .no }
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        inputAccessoryView = makeKeyboardAccessory()
        accessibilityLabel = "远程键盘输入"
        textAlignment = .center
        textColor = .white
        layer.cornerRadius = 8
        tintColor = .clear
        addTarget(self, action: #selector(commit), for: .editingChanged)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func makeKeyboardAccessory() -> UIView {
        let frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            let toolbar = UIToolbar(frame: frame)
            toolbar.autoresizingMask = [.flexibleWidth]
            let dismiss = UIBarButtonItem(title: "收起键盘", style: .plain, target: self,
                                          action: #selector(resignFirstResponder))
            toolbar.items = [.flexibleSpace(), dismiss]
            return toolbar
        }

        let accessory = UIInputView(frame: frame, inputViewStyle: .keyboard)
        accessory.autoresizingMask = [.flexibleWidth]
        let dismiss = UIButton(type: .system)
        dismiss.accessibilityLabel = "收起键盘"
        dismiss.tintColor = .label
        let symbol = UIImage(systemName: "keyboard.chevron.compact.down") ?? UIImage(systemName: "chevron.down")
        dismiss.setImage(symbol, for: .normal)
        dismiss.addTarget(self, action: #selector(resignFirstResponder), for: .touchUpInside)
        dismiss.translatesAutoresizingMaskIntoConstraints = false
        accessory.addSubview(dismiss)
        NSLayoutConstraint.activate([
            dismiss.trailingAnchor.constraint(equalTo: accessory.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            dismiss.centerYAnchor.constraint(equalTo: accessory.centerYAnchor),
            dismiss.widthAnchor.constraint(equalToConstant: 44),
            dismiss.heightAnchor.constraint(equalToConstant: 44)
        ])
        return accessory
    }

    // The field only displays unfinished composition. Taps still target the desktop behind it.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !becomeFirstResponder() else { return }
        // A SwiftUI update can attach the field during a responder transition.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, !self.isFirstResponder else { return }
            self.becomeFirstResponder()
        }
    }

    @objc private func commit() {
        backgroundColor = markedTextRange == nil ? .clear : UIColor.black.withAlphaComponent(0.8)
        guard markedTextRange == nil, let value = text, !value.isEmpty else { return }
        text = nil
        onText(value)
    }

    override func unmarkText() {
        super.unmarkText()
        commit()
    }

    override func deleteBackward() {
        if markedTextRange != nil || hasText { super.deleteBackward() }
        else { onDelete() }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        onText("\n")
        return false
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        // UIKit can unmark pending input when the keyboard closes.
        text = nil
        return super.resignFirstResponder()
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        onDismiss?()
    }
}
#endif
