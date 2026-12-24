import SwiftUI

struct AboutView: View {
    @ObservedObject var updates: DeskUpdates
    @State private var copied: String?
    private let repository = "https://github.com/jiuyyds/SteedDesk"
    private let email = "921jiu5217@2925.com"

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    DeskLogo()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SteedDesk").font(.title2.bold())
                        Text("v\(updates.version) · Build \(String(updates.build))")
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 6)
            }
            Section("软件更新") {
                DeskLabeledContent("实时推送") {
                    HStack(spacing: 6) {
                        Circle().fill(updates.pushConnected ? .green : .gray).frame(width: 7, height: 7)
                        Text(updates.pushConnected ? "已连接" : "未连接")
                    }
                }
                if let release = updates.available {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("发现新版本 \(release.version) · Build \(String(release.build))").font(.headline)
                        if !release.notes.isEmpty {
                            Text(release.notes).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
                if let result = updates.checkResult, !updates.checking {
                    Text(result).foregroundStyle(.secondary)
                }
                Button {
                    Task { await updates.check() }
                } label: {
                    Label(updates.checking ? "正在检查…" : "检查更新", systemImage: "arrow.clockwise")
                }.disabled(updates.checking)
            }
            Section("开源项目") {
                DeskLabeledContent("作者", value: "玖")
                DeskLabeledContent("许可证", value: "GPL-3.0")
                contact("项目仓库", value: repository, link: repository)
            }
            Section("问题反馈") {
                contact("反馈邮箱", value: email, link: "mailto:" + email)
            }
        }
        .deskFormStyle()
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            copied = nil
        }
    }

    private func contact(_ title: String, value: String, link: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title)
                Spacer()
                Button {
                    #if os(macOS)
                    let board = NSPasteboard.general
                    board.clearContents()
                    guard board.setString(value, forType: .string) else { return }
                    #else
                    UIPasteboard.general.string = value
                    #endif
                    copied = value
                } label: {
                    Label(copied == value ? "已复制" : "复制", systemImage: copied == value ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(copied == value ? "已复制\(title)" : "复制\(title)")
            }
            if let url = URL(string: link) {
                Link(value, destination: url).font(.callout).buttonStyle(.borderless)
            }
        }
    }
}
