import SwiftUI
import UniformTypeIdentifiers

private struct DeviceDrag: Codable {
    // Only accept drops created by this app, even if another app offers JSON.
    private static let process = UUID()
    private var origin = process
    let id: String
    var localID: String? { origin == Self.process ? id : nil }

    var provider: NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.json.identifier, visibility: .ownProcess) { load in
            do { load(try JSONEncoder().encode(self), nil) }
            catch { load(nil, error) }
            return nil
        }
        return provider
    }
}

@available(iOS 16, macOS 13, *)
extension DeviceDrag: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json)
            .visibility(.ownProcess)
    }
}

struct DevicesView: View {
    @EnvironmentObject private var store: DeskStore
    @State private var removing: Device?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Label(store.name, systemImage: "person.crop.circle").font(.headline)
                        Text(store.localIP.isEmpty ? "正在加入虚拟网络" : "本机 · \(store.localIP)")
                            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { store.perform("刷新设备") { try await store.refresh() } } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }.buttonStyle(.bordered)
                }
                #if os(macOS)
                if !store.restoringLogin { SharingControl() }
                #else
                Button {
                    store.perform("正在准备屏幕共享") { try await store.shareAccountScreen() }
                } label: {
                    Label("共享本机屏幕", systemImage: "rectangle.on.rectangle").frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).controlSize(.large)
                #endif
                Divider()
                HStack {
                    Text("账号设备").font(.title3.bold())
                    Spacer()
                    QualityMenu()
                }
                if store.devices.isEmpty {
                    if !store.restoringLogin { emptyState }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 265), spacing: 16)], spacing: 16) {
                        ForEach(Array(store.devices.enumerated()), id: \.element.id) { slot, device in
                            DeviceCard(slot: slot, device: device) { removing = device }
                        }
                    }
                }
                Divider()
                if !store.restoringLogin { LANPanel() }
            }
            .padding(22)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
        .refreshable {
            do { try await store.refresh() }
            catch { store.error = error.localizedDescription }
        }
        .confirmationDialog("从账号移除设备？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { device in
            Button("移除 \(device.deviceName)", role: .destructive) {
                store.perform("正在移除设备") { try await store.remove(device) }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("设备重新登录后可以再次加入。") }
    }

    @ViewBuilder private var emptyState: some View {
        let label = Label("暂无其他设备", systemImage: "desktopcomputer")
        let description = Text("在另一台设备上登录同一账号并开启共享，即可在这里连接。")
        #if os(iOS)
        if #available(iOS 17, *) {
            ContentUnavailableView { label } description: { description }
        } else {
            VStack(spacing: 12) {
                label.font(.headline)
                description.foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        #else
        ContentUnavailableView { label } description: { description }
        #endif
    }
}

private struct DeviceCard: View {
    @EnvironmentObject private var store: DeskStore
    let slot: Int
    let device: Device
    let remove: () -> Void
    @State private var targeted = false
    @State private var renaming = false
    @State private var draft = ""

    private var isLocal: Bool { device.id == store.deviceID }

    private var icon: String {
        switch device.os {
        case "ios": return "iphone"
        case "macos": return "laptopcomputer"
        default: return "desktopcomputer"
        }
    }

    var body: some View {
        #if os(iOS)
        if #available(iOS 16, *) {
            managedCard
        } else {
            card.onDrop(of: [.json], isTargeted: $targeted) { providers in
                guard let provider = providers.first else { return false }
                provider.loadDataRepresentation(forTypeIdentifier: UTType.json.identifier) { data, _ in
                    guard let data, let drag = try? JSONDecoder().decode(DeviceDrag.self, from: data),
                          let source = drag.localID, source != device.id else { return }
                    Task { @MainActor in move(source, to: device.id) }
                }
                return true
            }
            .sheet(isPresented: $renaming) {
                NavigationView {
                    Form { TextField("设备名称", text: $draft) }
                        .navigationTitle("重命名设备")
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("取消") { renaming = false } }
                            ToolbarItem(placement: .confirmationAction) { saveButton }
                        }
                }
                .navigationViewStyle(.stack)
            }
        }
        #else
        managedCard
        #endif
    }

    @available(iOS 16, *)
    private var managedCard: some View {
        card.dropDestination(for: DeviceDrag.self) { items, _ in
            guard let source = items.first?.localID, source != device.id,
                  store.deviceOrder.sameGroup(source, device.id) else { return false }
            move(source, to: device.id)
            return true
        } isTargeted: { targeted = $0 }
        .alert("重命名设备", isPresented: $renaming) {
            TextField("设备名称", text: $draft)
            saveButton
            Button("取消", role: .cancel) {}
        }
    }

    private var card: some View {
        TimelineView(.periodic(from: .now, by: 10)) { clock in
            let now = clock.date.timeIntervalSince1970
            let lan = store.directRoutes?.target(for: device)
            let online = store.deviceOrder.onlineIDs.contains(device.id)
            let enabled = !store.controlled && device.canConnect(myID: store.deviceID, now: now, lan: lan)
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    reorderHandle
                        .accessibilityLabel("设备 \(slot + 1)，拖动以排序")
                        .help("拖到在线状态相同的设备上调整顺序")
                    Image(systemName: icon).font(.title2)
                        .frame(width: 38, height: 38).foregroundStyle(.blue)
                        .background(.blue.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 5) {
                        Text(device.deviceName).font(.headline).lineLimit(1).onTapGesture(count: 2, perform: rename)
                        HStack(spacing: 5) {
                            Circle().fill(online ? .green : .gray).frame(width: 7, height: 7)
                            if isLocal { Text("本机") }
                            else if !online {
                                Text(Date(timeIntervalSince1970: device.lastSeenAt), style: .relative) + Text("前在线")
                            } else if let peer = lan?.peer {
                                Text(peer.busy ? "局域网 · 忙碌" : "局域网在线")
                            } else { Text("在线") }
                            #if os(macOS)
                            if let label = store.hotkeys.label(for: slot) {
                                Text(label).fontWeight(.medium).foregroundStyle(.blue)
                            }
                            #endif
                        }.font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    managementMenu
                }
                if let result = store.probes[device.id], online {
                    let route = result.route == "lan" ? "局域网" : result.route == "p2p" ? "P2P" : "中继"
                    Label("\(route) · \(result.rttMs, specifier: "%.0f") ms · \(result.throughputMbps, specifier: "%.1f") Mbps",
                          systemImage: "speedometer")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                } else {
                    HStack {
                        Text(device.os == "macos" ? "macOS" : device.isIOS ? "iOS" : device.os.capitalized)
                        Spacer()
                        Text(lan?.peer?.lanIp ?? device.virtualIp ?? lan?.ips.first ?? "等待分配地址").monospacedDigit()
                    }
                    .font(.callout).foregroundStyle(.secondary)
                }
                actions(online: online, enabled: enabled, peer: lan?.peer)
            }
            .padding(16)
            .background(.background, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16)
                .stroke(targeted ? Color.accentColor : Color.secondary.opacity(0.18), lineWidth: targeted ? 2 : 1))
        }
    }

    @ViewBuilder private var reorderHandle: some View {
        let handle = VStack(spacing: 4) {
            Text("#\(slot + 1)").font(.caption.bold().monospacedDigit())
            Image(systemName: "line.3.horizontal").font(.caption2)
        }
        .frame(width: 34, height: 44)
        .foregroundStyle(.secondary)
        .contentShape(Rectangle())
        let preview = Label(device.deviceName, systemImage: icon).padding(10)
        let drag = DeviceDrag(id: device.id)
        if #available(iOS 16, macOS 13, *) {
            handle.draggable(drag) { preview }
        } else {
            handle.onDrag { drag.provider } preview: { preview }
        }
    }

    private var saveButton: some View {
        Button("保存") {
            let name = draft
            renaming = false
            store.perform("正在保存") { try await store.rename(device, to: name) }
        }.disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var managementMenu: some View {
        Menu {
            Button("重命名", action: rename)
            if store.devices.indices.contains(slot - 1), store.deviceOrder.sameGroup(device.id, store.devices[slot - 1].id) {
                let previous = store.devices[slot - 1].id
                Button("向前移动") { move(device.id, to: previous) }
            }
            if store.devices.indices.contains(slot + 1), store.deviceOrder.sameGroup(device.id, store.devices[slot + 1].id) {
                let next = store.devices[slot + 1].id
                Button("向后移动") { move(device.id, to: next) }
            }
            if !isLocal { Button("移除设备", role: .destructive, action: remove) }
        } label: { Image(systemName: "ellipsis").frame(width: 24, height: 28) }
            .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("管理设备")
    }

    private func rename() {
        draft = device.deviceName
        renaming = true
    }

    private func move(_ source: String, to target: String) {
        store.perform("正在保存顺序") { try await store.move(source, to: target) }
    }

    @ViewBuilder private func actions(online: Bool, enabled: Bool, peer: LANPeer?) -> some View {
        let allowed = peer?.allowRemote ?? device.allowRemote
        if isLocal {
            Button { store.page = .settings } label: {
                Label("本机设置", systemImage: "gearshape").frame(maxWidth: .infinity)
            }.buttonStyle(.bordered).controlSize(.large)
        } else if device.isIOS {
            let title = if !online { "已离线" }
                else if peer?.busy == true { "忙碌" }
                else if !allowed { "未开启共享" }
                else { "连接" }
            Button {
                store.perform("正在连接 \(device.deviceName)") { try await store.connect(device, viewOnly: true) }
            } label: {
                Label(title, systemImage: "eye").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!enabled)
                .accessibilityHint("仅观看对方屏幕")
        } else {
            HStack(spacing: 8) {
                Button {
                    store.perform("正在连接 \(device.deviceName)") { try await store.connect(device) }
                } label: {
                    Text(!online ? "已离线" : allowed ? "控制桌面" : "未开启远控")
                        .lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(!enabled)
                Button {
                    store.perform("正在测速") { try await store.probe(device) }
                } label: { Text("测速").fixedSize() }
                    .disabled(!online || store.controlled)
                Button {
                    store.perform("正在连接 \(device.deviceName)") { try await store.connect(device, viewOnly: true) }
                } label: { Label("仅观看", systemImage: "eye").labelStyle(.iconOnly) }
                    .disabled(!enabled).help("仅观看")
            }.buttonStyle(.bordered).controlSize(.large)
        }
    }
}

struct QualityMenu: View {
    @EnvironmentObject private var store: DeskStore
    var body: some View {
        Picker("画质", selection: $store.quality) {
            ForEach(Quality.allCases, id: \.self) { value in Text(value.title).tag(value) }
        }.pickerStyle(.menu).fixedSize()
    }
}

struct SettingsView: View {
    @EnvironmentObject private var store: DeskStore
    @State private var name = ""
    @State private var confirm = false

    var body: some View {
        Form {
            Section("账号与设备") {
                DeskLabeledContent("账号", value: store.account?.user.email ?? "")
                TextField("本机名称", text: $name)
                Button("保存名称") {
                    store.perform("正在保存") { try await store.update(name: name); name = store.name }
                }.disabled(name == store.name || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                DeskLabeledContent("虚拟地址", value: store.localIP.isEmpty ? "未连接" : store.localIP)
            }
            Section("远程桌面") {
                QualityMenu()
                LANPreference()
            }
            #if os(macOS)
            QuickConnectSettings(hotkeys: store.hotkeys, devices: store.devices)
            Section("共享本机") {
                if !store.restoringLogin { SharingControl() }
                Toggle("允许其他账号的局域网设备发现这台 Mac", isOn: $store.lanDiscoverable)
                Text("开启共享后，附近设备可以发起请求，每次都需你同意。关闭发现后，同账号设备仍可直连。")
                    .font(.caption).foregroundStyle(.secondary)
                HostPermissionSettings()
            }
            #endif
            Section {
                Button("退出登录", role: .destructive) { confirm = true }
            }
        }
        .deskFormStyle()
        .onAppear { name = store.name }
        .confirmationDialog("退出登录并断开连接？", isPresented: $confirm, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { store.perform("正在退出") { try await store.signOut() } }
            Button("取消", role: .cancel) {}
        }
    }
}
