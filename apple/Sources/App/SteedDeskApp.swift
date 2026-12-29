import SwiftUI

@main
struct SteedDeskApp: App {
    @StateObject private var store = DeskStore()
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MacDelegate.self) private var delegate
    @StateObject private var permissions = HostPermissionState()
    #endif

    var body: some Scene {
        #if os(macOS)
        Window("SteedDesk", id: "main") {
            DeskRoot().environmentObject(store).environmentObject(permissions)
                .frame(minWidth: 700, minHeight: 510)
        }
        .defaultSize(width: 1020, height: 680)
        Settings {
            HostPermissionSettings()
                .environmentObject(permissions)
                .padding(20)
                .frame(width: 460)
                .fixedSize(horizontal: false, vertical: true)
        }
        #else
        WindowGroup {
            DeskRoot().environmentObject(store)
        }
        #endif
    }
}

private struct DeskRoot: View {
    @EnvironmentObject private var store: DeskStore
    @Environment(\.scenePhase) private var phase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    var body: some View {
        ZStack {
            Group {
                if let remote = store.remote {
                    RemoteViewer(url: remote.url, targetName: remote.name, requiresApproval: remote.requiresApproval,
                                 refreshEndpoint: remote.refreshEndpoint) {
                        if store.remote?.id == remote.id { store.disconnect() }
                    }.id(remote.id)
                } else if let limit = store.deviceLimit {
                    DeviceReplacementView(limit: limit)
                } else if store.account == nil && !store.restoringLogin {
                    if store.page == .pairing {
                        DeskNavigation { PairingView().navigationTitle("临时协助") }
                    } else { LoginView() }
                } else {
                    dashboard
                }
            }
            .disabled(store.activity != nil || store.restoringLogin)
            if store.activity != nil || store.restoreIssue != nil {
                VStack(spacing: 14) {
                    if let title = store.activity {
                        ProgressView(title)
                    } else if let issue = store.restoreIssue {
                        Text(issue).multilineTextAlignment(.center)
                        HStack {
                            Button("重试") { store.restore() }
                            Button("退出登录", role: .destructive) { store.forgetSavedLogin() }
                        }.buttonStyle(.bordered)
                    }
                    if store.waitingLAN {
                        Button("取消请求", role: .cancel, action: store.cancelLAN)
                            .buttonStyle(.bordered)
                    }
                }
                .padding(22)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .shadow(color: .black.opacity(0.1), radius: 12)
            }
            #if os(macOS)
            HostObserver(host: store.host)
            #endif
        }
        .safeAreaInset(edge: .top) {
            if let message = store.networkIssue, store.remote == nil {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout).padding(10).frame(maxWidth: .infinity)
                    .background(.orange.opacity(0.13))
            }
        }
        .onAppear { store.restore() }
        .task { await store.poll() }
        .task(id: pushDeviceID) {
            let id = pushDeviceID
            guard !id.isEmpty else { return }
            await store.updates.watch(deviceID: id) {
                if store.deviceID == id { await store.revoked() }
            }
        }
        #if os(iOS)
        .task(id: phase == .background) {
            if phase != .background { await store.pollLAN() }
        }
        #else
        .task { await store.pollLAN() }
        #endif
        .task(id: store.pairing?.sessionToken) {
            guard let session = store.pairing else { return }
            let expiration = Date(timeIntervalSince1970: session.expiresAt)
            while expiration > Date() {
                let remaining = max(0, min(60, expiration.timeIntervalSinceNow))
                do { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
                catch { return }
            }
            if store.pairing?.sessionToken == session.sessionToken { store.endPairing() }
        }
        .alert("SteedDesk", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("好") { store.error = nil }
        } message: { Text(store.error ?? "") }
        #if os(iOS)
        .sheet(item: $store.screenSharing) { ScreenSharingView(session: $0) }
        .onValueChange(of: phase) { new in
            if new == .background { store.background() }
        }
        #endif
    }

    private var pushDeviceID: String {
        #if os(iOS)
        if phase == .background { return "" }
        #endif
        return store.deviceID
    }

    @ViewBuilder private var dashboard: some View {
        if store.pairing != nil {
            DeskNavigation { PairingView().navigationTitle("临时协助") }
        } else {
            #if os(iOS)
            if sizeClass == .compact {
                TabView(selection: $store.page) {
                    ForEach(Page.allCases) { page in
                        DeskNavigation { content(page) }
                            .tabItem { Label(page.rawValue, systemImage: page.icon) }.tag(page)
                    }
                }
            } else if #available(iOS 16, *) {
                split
            } else {
                NavigationView {
                    sidebar
                    content(store.page)
                }
                .navigationViewStyle(.columns)
            }
            #else
            split
            #endif
        }
    }

    @available(iOS 16, *)
    private var split: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 180, ideal: 212, max: 290)
        } detail: { content(store.page) }
    }

    private var sidebar: some View {
        Group {
            if #available(iOS 16, macOS 13, *) {
                List(selection: Binding<Page?>(get: { store.page }, set: { if let page = $0 { store.page = page } })) {
                    ForEach(Page.allCases) { page in
                        Label(page.rawValue, systemImage: page.icon).tag(page)
                    }
                }
            } else {
                // List selection requires edit mode on iPadOS 15.
                List(Page.allCases) { page in
                    Button { store.page = page } label: {
                        Label(page.rawValue, systemImage: page.icon)
                    }
                    .listRowBackground(store.page == page ? Color.accentColor.opacity(0.15) : Color.clear)
                    .accessibilityAddTraits(store.page == page ? .isSelected : [])
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top) {
            HStack(spacing: 10) {
                DeskLogo(size: 34)
                Text("SteedDesk").font(.title2.bold())
                Spacer()
            }.padding()
        }
        .safeAreaInset(edge: .bottom) {
            Label(store.account?.user.email ?? "", systemImage: "person.circle")
                .font(.callout).lineLimit(1).truncationMode(.middle).padding()
        }
    }

    private func content(_ page: Page) -> some View {
        Group {
            switch page {
            case .devices: DevicesView()
            case .pairing: PairingView()
            case .settings: SettingsView()
            case .about: AboutView(updates: store.updates)
            }
        }.navigationTitle(page.rawValue)
    }
}
