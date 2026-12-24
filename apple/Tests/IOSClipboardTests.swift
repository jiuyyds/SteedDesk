import UIKit
import UniformTypeIdentifiers

/// Run in a foreground iOS test app. Never touch the device's general pasteboard.
@MainActor
enum IOSClipboardTests {
    static func run() async throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        board.string = "连接前"
        var sent = [(UInt8, Data)]()
        var remote: ClipboardChannel.Item?
        let channel = ClipboardChannel(role: .controller) { sent.append(($0, $1)) }
        channel.onItem = { remote = $0 }
        channel.start()
        defer { channel.stop() }
        let host = ClipboardChannel(role: .host) { channel.receive($0, $1) }
        host.start()
        defer { host.stop() }
        host.receive(sent[0].0, sent[0].1)
        precondition(channel.active && sent.count == 1, "Shared a pre-existing copy")

        board.string = "来自手机 🪁"
        try await Task.sleep(nanoseconds: 300_000_000)
        precondition(sent.count == 1, "iOS must wait for an explicit send")
        precondition(channel.publish(from: board) && sent.count == 2)
        let message = try JSONSerialization.jsonObject(with: sent[1].1) as? [String: String]
        precondition(message?["text"] == "来自手机 🪁")
        precondition(host.publish(.text("来自电脑")))
        precondition(board.string == "来自手机 🪁", "A remote item must not overwrite the local pasteboard")
        guard let text = remote else { preconditionFailure() }
        ClipboardChannel.write(text, to: board)
        precondition(board.string == "来自电脑" && sent.count == 2)
        precondition(channel.publish(from: board) && sent.count == 3)

        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        board.setData(png, forPasteboardType: UTType.png.identifier)
        precondition(channel.publish(from: board) && sent.count == 5)
        var size: (Int, Int)?
        host.onItem = { item in
            if case .png(let bytes) = item { size = ClipboardChannel.dimensions(bytes) }
        }
        for (opcode, bytes) in sent[3...] { host.receive(opcode, bytes) }
        precondition(size?.0 == 1 && size?.1 == 1)
        board.string = "替换图片"
        precondition(host.publish(.png(png)))
        precondition(board.string == "替换图片")
        guard let image = remote else { preconditionFailure() }
        ClipboardChannel.write(image, to: board)
        precondition(board.data(forPasteboardType: UTType.png.identifier) == png)
        precondition(sent.count == 5, "Echoed remote image")

        channel.stop()
        remote = nil
        board.string = "已断开"
        precondition(!channel.publish(from: board))
        precondition(host.publish(.text("迟到的消息")))
        precondition(remote == nil && sent.count == 5 && board.string == "已断开")
    }
}
