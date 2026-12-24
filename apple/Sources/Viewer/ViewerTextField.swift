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
        accessibilityLabel = "远程键盘输入"
        textAlignment = .center
        textColor = .white
        layer.cornerRadius = 8
        tintColor = .clear
        addTarget(self, action: #selector(commit), for: .editingChanged)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // The field only displays unfinished composition. Taps still target the desktop behind it.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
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
