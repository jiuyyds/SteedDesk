import ReplayKit
import SwiftUI

struct ScreenSharingView: View {
    @ObservedObject var session: ScreenSharingSession
    @Environment(\.dismiss) private var dismiss
    @State private var stopFailed = false

    var body: some View {
        DeskNavigation {
            ScrollView {
                VStack(spacing: 22) {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 42)).foregroundStyle(.tint).accessibilityHidden(true)
                    switch session.state {
                    case nil:
                        if session.accountDeviceID != nil {
                            Text("共享给同账号设备").font(.title2.bold())
                            Text("在系统中确认共享后，登录同一账号的设备就能直接连接。一次仅允许一台设备观看。")
                        } else {
                            Text("邀请一台设备观看").font(.title2.bold())
                            Text("在系统中确认共享后，会生成六位配对码。请对方在「临时协助」输入此码。")
                        }
                        Text("对方只能看屏幕，无法控制本机。切换到其他 App 后仍会共享，请留意通知和敏感信息。")
                            .foregroundStyle(.secondary)
                        captureButton
                        Text("优先局域网直连，跨网只用 P2P。局域网画面为明文，请使用可信网络。")
                            .font(.footnote).foregroundStyle(.secondary)
                    case .starting:
                        ProgressView("正在准备屏幕共享…")
                        endButton
                    case let .available(lanOnly):
                        Text("等待同账号设备连接").font(.title2.bold())
                        Text("在另一台设备上打开「我的设备」，找到本机并点「连接」即可观看。")
                        if lanOnly { Text("当前仅可在同一局域网连接").foregroundStyle(.orange) }
                        endButton
                    case let .waiting(code, until, lanOnly):
                        Text("等待对方输入配对码").font(.headline)
                        Text(code).font(.system(size: 44, weight: .bold, design: .monospaced))
                            .tracking(4).minimumScaleFactor(0.6).lineLimit(1).textSelection(.enabled)
                        Text("请只把配对码告诉信任的人，连接后对方即可观看。")
                        if lanOnly { Text("当前仅可在同一局域网连接").foregroundStyle(.orange) }
                        remaining(until)
                        endButton
                    case let .sharing(viewer, until, lan):
                        Text("正在与 \(viewer) 共享屏幕").font(.title2.bold())
                        Label(lan ? "局域网直连 · 仅观看" : "P2P 直连 · 仅观看", systemImage: "eye")
                            .foregroundStyle(.green)
                        Text("切换到其他 App 后仍会共享。你可以在这里或控制中心停止共享。")
                            .foregroundStyle(.secondary)
                        if let until { remaining(until) }
                        endButton
                    case let .ended(message):
                        Text(message).font(.headline)
                        Button("完成", action: close).buttonStyle(.borderedProminent)
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460).padding(24).frame(maxWidth: .infinity)
            }
            .navigationTitle("共享本机屏幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if session.state == nil {
                        Button("取消") { close() }
                    }
                }
            }
        }
        .interactiveDismissDisabled(session.state != nil)
        .alert("未能停止屏幕共享", isPresented: $stopFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请重试，或在控制中心停止录屏。")
        }
    }

    private func remaining(_ until: Date) -> some View {
        HStack {
            Label("剩余时间", systemImage: "clock")
            DeskCountdown(until: until)
        }
    }

    private var endButton: some View {
        Button(role: .destructive, action: close) {
            Label("停止共享", systemImage: "stop.circle.fill").frame(maxWidth: .infinity)
        }.buttonStyle(.bordered).controlSize(.large)
    }

    private func close() {
        if session.stop() { dismiss() }
        else { stopFailed = true }
    }

    @ViewBuilder private var captureButton: some View {
        #if canImport(ScreenCaptureKit) && compiler(>=6.4)
        if #available(iOS 27, *) {
            Button("选择共享屏幕", action: session.presentPicker)
                .buttonStyle(.borderedProminent).controlSize(.large)
        } else {
            replayPicker
        }
        #else
        replayPicker
        #endif
    }

    private var replayPicker: some View {
        VStack {
            BroadcastPicker().frame(width: 56, height: 56)
            Text("轻点上方按钮，选择「开始直播」").font(.callout)
        }
    }
}

private struct BroadcastPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 56, height: 56))
        picker.preferredExtension = Bundle.main.bundleIdentifier.map { $0 + ".broadcast" }
        picker.showsMicrophoneButton = false
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
