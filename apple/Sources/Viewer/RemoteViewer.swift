import SwiftUI

extension View {
    @ViewBuilder
    func onValueChange<Value: Equatable>(of value: Value, perform action: @escaping (Value) -> Void) -> some View {
        if #available(iOS 17, macOS 14, *) {
            onChange(of: value) { _, newValue in action(newValue) }
        } else {
            onChange(of: value, perform: action)
        }
    }
}

@MainActor
struct RemoteViewer: View {
    private let targetName: String
    private let requiresApproval: Bool
    private let onDisconnect: () -> Void
    @StateObject private var session: ViewerSession
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var mouse = false
    @State private var fitRequest = 0
    #endif
    @State private var terminal = false
    @State private var stats = false
    @State private var showHelp = false
    @Environment(\.scenePhase) private var scenePhase

    init(url: URL, targetName: String, requiresApproval: Bool = false,
         refreshEndpoint: ViewerSession.RefreshEndpoint? = nil, onDisconnect: @escaping () -> Void) {
        self.targetName = targetName
        self.requiresApproval = requiresApproval
        self.onDisconnect = onDisconnect
        _session = StateObject(wrappedValue: ViewerSession(url: url, refreshEndpoint: refreshEndpoint))
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            ZStack {
                #if os(iOS)
                ViewerSurface(session: session, mouse: mouse, fitRequest: fitRequest)
                #else
                ViewerSurface(session: session)
                #endif
                if let error = session.failure {
                    VStack(spacing: 16) {
                        Image(systemName: "display.trianglebadge.exclamationmark").font(.largeTitle)
                        Text(error).multilineTextAlignment(.center)
                        if requiresApproval {
                            Button("返回重新申请", action: onDisconnect).buttonStyle(.borderedProminent)
                        } else {
                            Button("重新连接") { session.reconnect() }.buttonStyle(.borderedProminent)
                        }
                    }
                    .padding()
                } else if session.videoSize == .zero {
                    ProgressView(session.connected ? "正在等待画面…" : "正在连接…")
                }
                if stats && session.connected {
                    streamStats
                        .padding(10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .allowsHitTesting(false)
                }
                if let notice = session.notice {
                    Text(notice)
                        .font(.callout)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .padding()
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .allowsHitTesting(false)
                        .task(id: notice) {
                            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                            session.notice = nil
                        }
                }
                #if os(iOS)
                if scenePhase != .active { Color.black.ignoresSafeArea() }
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(iOS)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        #endif
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .onAppear { session.connect() }
        .onDisappear { session.stop() }
        .onValueChange(of: scenePhase) { phase in
            if phase != .active { session.releaseInput() }
            #if os(iOS)
            if phase == .background { session.stop("切换到后台后，远程连接已关闭") }
            #endif
        }
        .onValueChange(of: session.canControl) { canControl in
            if !canControl {
                terminal = false
                #if os(iOS)
                mouse = false
                #endif
            }
        }
        #if os(iOS)
        .onValueChange(of: session.keyboardVisible) { visible in
            if visible { mouse = false }
        }
        #endif
        .onReceive(session.decodeFailures) { _ in
            session.recover(decodeError: true)
        }
        .onReceive(session.clipboard.$notice.compactMap { $0 }) { session.notice = $0 }
        .sheet(isPresented: $terminal) {
            if session.canControl, session.features.terminal, let endpoint = session.endpoint {
                ViewerTerminal(endpoint: endpoint)
            }
        }
        .sheet(item: $session.snapshot) { ViewerOCR(snapshot: $0) }
        .alert("触控操作", isPresented: $showHelp) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("默认单指滑动移动指针，双指拖动平移画面，双指捏合缩放。轻点远端画面，指针会先移到轻点位置再单击。轻点黑边时在当前指针位置单击。连点两次为双击，长按或双指轻点为右击。\n\n打开模拟鼠标会自动点亮「移动指针」。点一下关闭后，单指拖动可平移画面。收起面板会保留当前模式。\n\n按住左键滑动可拖拽。点「长按」可按住左键，两键同时高亮。再点「长按」或「左键」即可松开。滑动滚轮或点箭头可滚动。\n\n点击输入框后若未弹出键盘，请点工具栏的键盘按钮。")
        }
    }

    private var streamStats: some View {
        let size = session.videoSize
        let resolution = size == .zero ? "" : "\(Int(size.width)) × \(Int(size.height))"
        let format = [resolution, session.codec, session.encoder].filter { !$0.isEmpty }.joined(separator: "  ·  ")
        // Older hosts may omit telemetry entirely. A known idle stream can still report zero.
        let hasReport = session.hostFPS != nil || session.targetKbps != nil || session.kbps > 0
        let sent = hasReport ? session.kbps : nil
        func rate(_ value: Int?, _ unit: String) -> String {
            value.map { "\($0) \(unit)" } ?? "—"
        }
        return VStack(alignment: .leading, spacing: 3) {
            if !format.isEmpty { Text(format).fontWeight(.semibold) }
            Text("主机发送  \(rate(session.hostFPS, "fps"))  ·  \(rate(sent, "kbps"))")
            Text("本机接收  \(rate(session.incomingFPS, "fps"))  ·  \(rate(session.incomingKbps, "kbps"))")
            Text("提交显示  \(rate(session.fps, "fps"))")
            if session.encodePeakMS != nil || session.videoAckPeakMS != nil {
                Text("峰值  编码 \(rate(session.encodePeakMS, "ms"))  ·  编码至确认 \(rate(session.videoAckPeakMS, "ms"))")
            }
            Text("目标码率  \(rate(session.targetKbps, "kbps"))  ·  心跳 \(latency)")
                .foregroundStyle(.white.opacity(0.8))
        }
        .font(.caption.monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .padding(8)
        .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 8))
    }

    private var latency: String {
        guard let ms = session.rtt else { return "— ms" }
        return ms.formatted(.number.precision(.fractionLength(0...2))) + " ms"
    }

    private var title: some View {
        Text(targetName).font(.headline).lineLimit(1).truncationMode(.middle)
    }

    private var badges: some View {
        HStack(spacing: 6) {
            Text(latency)
                .foregroundStyle(session.endpoint?.isLAN == true ? Color.green : Color.white)
                .accessibilityLabel("时延 \(latency)")
                .layoutPriority(1)
            if session.endpoint?.isLAN == true {
                Text("LAN 直连").foregroundStyle(.green)
            }
            if session.viewOnly { Text("仅观看").foregroundStyle(.yellow) }
        }
        .font(.caption.weight(.medium).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            if session.privacy { Image(systemName: "eye.slash.fill").foregroundStyle(.yellow).accessibilityLabel("隐私屏已开启") }
            #if os(iOS)
            VStack(alignment: .leading, spacing: 1) {
                title
                badges
            }
            #else
            title
            badges.layoutPriority(1)
            #endif
            Spacer(minLength: 0)
            Group {
                if !session.viewOnly {
                    #if os(iOS)
                    Button {
                        session.setKeyboard(false)
                        mouse.toggle()
                    } label: {
                        icon(mouse ? "收起模拟鼠标" : "显示模拟鼠标", mouse ? "computermouse.fill" : "computermouse")
                            .foregroundStyle(mouse ? Color.accentColor : .white)
                    }
                    .disabled(session.videoSize == .zero)
                    Button {
                        session.setKeyboard(!session.keyboardVisible)
                    } label: {
                        icon(session.keyboardVisible ? "收起键盘" : "显示键盘",
                             session.keyboardVisible ? "keyboard.fill" : "keyboard")
                            .foregroundStyle(session.keyboardVisible ? Color.accentColor : .white)
                    }
                    if sizeClass != .compact { shortcutMenu }
                    #else
                    shortcutMenu
                    #endif
                }
                Menu {
                    settings
                } label: {
                    icon("串流设置", "slider.horizontal.3")
                }
                Menu {
                    #if os(iOS)
                    if !session.viewOnly && sizeClass == .compact {
                        Menu { shortcuts } label: { Label("快捷键", systemImage: "command") }
                    }
                    Button { fitRequest &+= 1 } label: {
                        Label("画面适应屏幕", systemImage: "arrow.down.right.and.arrow.up.left")
                    }
                    #endif
                    Button {
                        session.setKeyboard(false)
                        session.captureText()
                    } label: { Label("识别画面文字", systemImage: "text.viewfinder") }
                    .disabled(session.videoSize == .zero || session.captureID != nil)
                    #if os(iOS)
                    if let endpoint = session.endpoint, !endpoint.viewOnly {
                        ViewerClipboardMenu(clipboard: session.clipboard, endpoint: endpoint)
                    }
                    #endif
                    if session.features.terminal {
                        Button {
                            session.setKeyboard(false)
                            session.releaseInput()
                            terminal = true
                        } label: { Label("远程终端", systemImage: "terminal") }
                    }
                    if session.features.privacyScreen {
                        Button(action: session.togglePrivacy) {
                            Label(session.privacy ? "关闭隐私屏" : "开启隐私屏", systemImage: "eye.slash")
                        }
                    }
                    #if os(iOS)
                    if !session.viewOnly {
                        Button { showHelp = true } label: { Label("触控操作", systemImage: "hand.tap") }
                    }
                    #endif
                } label: {
                    icon("更多操作", "ellipsis.circle")
                }
            }
            .disabled(!session.connected)
            Button {
                session.stop()
                onDisconnect()
            } label: {
                icon("断开连接", "phone.down.fill").foregroundStyle(.red)
            }
        }
        .buttonStyle(.plain)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color(white: 0.1))
    }

    private var shortcutMenu: some View {
        Menu { shortcuts } label: { icon("快捷键", "command") }
    }

    private func icon(_ label: String, _ system: String) -> some View {
        Image(systemName: system)
            #if os(iOS)
            .frame(width: 40, height: 40)
            #else
            .frame(width: 32, height: 30)
            #endif
            .contentShape(Rectangle())
            .accessibilityLabel(label)
            .help(label)
    }

    @ViewBuilder private var settings: some View {
        Picker("画质", selection: $session.config.quality) {
            ForEach(ViewerConfig.Quality.allCases, id: \.self) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        Menu("分辨率") {
            resolution("原生", .zero)
            availableResolutions
        }
        Toggle("显示串流数据", isOn: $stats)
        Button("刷新画面", action: session.requestKeyframe)
    }

    private var availableResolutions: some View {
        ForEach([2560, 1920, 1280], id: \.self) { width in
            let height = width * 9 / 16
            if session.sourceSize.width > CGFloat(width) || session.sourceSize.height > CGFloat(height) {
                resolution("\(width) × \(height)", CGSize(width: width, height: height))
            }
        }
    }

    private func resolution(_ label: String, _ size: CGSize) -> some View {
        Button { session.config.resolution = size } label: {
            if session.config.resolution == size { Label(label, systemImage: "checkmark") }
            else { Text(label) }
        }
    }

    @ViewBuilder private var shortcuts: some View {
        Button("Esc") { session.chord([27]) }
        Button("Tab") { session.chord([9]) }
        Button("Enter") { session.chord([13]) }
        Button("Delete") { session.chord([46]) }
        Menu("方向键") {
            Button("↑") { session.chord([38]) }
            Button("↓") { session.chord([40]) }
            Button("←") { session.chord([37]) }
            Button("→") { session.chord([39]) }
        }
        Divider()
        if session.features.windowsHost {
            Button("Ctrl + C") { session.chord([0xa2, 67]) }
            Button("Ctrl + X") { session.chord([0xa2, 88]) }
            Button("Ctrl + V") { session.chord([0xa2, 86]) }
        } else {
            Button("⌘ + C") { session.chord([0x5b, 67]) }
            Button("⌘ + X") { session.chord([0x5b, 88]) }
            Button("⌘ + V") { session.chord([0x5b, 86]) }
            Button("Ctrl + C") { session.chord([0xa2, 67]) }
        }
        Button("Ctrl + A") { session.chord([0xa2, 65]) }
        Button("Ctrl + Z") { session.chord([0xa2, 90]) }
        Button("Alt + Tab") { session.chord([0xa4, 9]) }
        Button("Ctrl + Shift + Esc") { session.chord([0xa2, 0xa0, 27]) }
        Button("Win / ⌘") { session.chord([0x5b]) }
    }
}

#if os(iOS)
private struct ViewerClipboardMenu: View {
    @ObservedObject var clipboard: ViewerClipboard
    let endpoint: ViewerEndpoint

    var body: some View {
        Menu {
            if clipboard.active {
                Button("发送本机文字或图片", action: clipboard.sendLocal)
                if let remote = clipboard.remote {
                    Button("拷贝远端" + remote.title, action: clipboard.copyRemote)
                }
                Button("关闭剪贴板共享", action: clipboard.close)
            } else if clipboard.waiting {
                Text(clipboard.hostAllowed == false ? "等待对方开启剪贴板共享" : "正在连接剪贴板…")
                Button("取消连接", action: clipboard.close)
            } else {
                Button("连接剪贴板") { clipboard.open(endpoint) }
            }
        } label: {
            Label("剪贴板", systemImage: "doc.on.clipboard")
        }
    }
}
#endif
