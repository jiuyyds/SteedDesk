import UIKit

@MainActor
enum IOSKeyboardTests {
    static func run(in view: UIView) async throws {
        var commits = [String]()
        var deletes = 0
        var dismissals = 0
        let field = ViewerTextField(onText: { commits.append($0) }, onDelete: { deletes += 1 })
        field.onDismiss = { dismissals += 1 }
        field.frame = CGRect(x: 12, y: 80, width: 300, height: 36)
        view.addSubview(field)
        defer { field.removeFromSuperview() }
        precondition(field.isFirstResponder && field.keyboardType == .default)
        precondition(field.autocorrectionType == .no && field.autocapitalizationType == .none)

        field.setMarkedText("nih", selectedRange: NSRange(location: 3, length: 0))
        field.deleteBackward()
        precondition(commits.isEmpty && deletes == 0, "Editing pinyin must stay local")
        field.setMarkedText("你好", selectedRange: NSRange(location: 2, length: 0))
        field.unmarkText()
        field.sendActions(for: .editingChanged)
        precondition(commits == ["你好"] && !field.hasText, "Commit each candidate once")

        field.insertText("a")
        field.insertText("🪁")
        field.deleteBackward()
        precondition(field.delegate?.textFieldShouldReturn?(field) == false)
        precondition(commits == ["你好", "a", "🪁", "\n"] && deletes == 1)

        field.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        field.resignFirstResponder()
        precondition(commits.count == 4 && !field.hasText, "Closing the keyboard must discard unfinished composition")
        precondition(dismissals == 1)

        precondition(field.becomeFirstResponder())
        field.setMarkedText("hao", selectedRange: NSRange(location: 3, length: 0))
        field.insertText("好")
        field.deleteBackward()
        field.deleteBackward()
        precondition(commits == ["你好", "a", "🪁", "\n", "好"] && !field.hasText)
        precondition(deletes == 3, "Every backspace outside composition must reach the remote host")
    }
}
