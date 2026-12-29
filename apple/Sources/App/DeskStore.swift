import SwiftUI
import VideoToolbox

enum Page: String, CaseIterable, Identifiable {
    case devices = "我的设备"
    case pairing = "临时协助"
    case settings = "设置"
    case about = "关于"
    var id: Self { self }
    var icon: String {
        switch self {
        case .devices: return "desktopcomputer"
        case .pairing: return "link"
        case .settings: return "gearshape"
        case .about: return "info.circle"
        }
    }
}

struct RemoteSession: Identifiable {
    let id = UUID()
    let name: String
    let url: URL
    var requiresApproval = false
    var refreshEndpoint: ViewerSession.RefreshEndpoint?
}

@MainActor
final class DeskStore: ObservableObject {
    @Published var page = Page.devices
    @Published var error: String?
    @Published private(set) var activity: String?
    @Published private(set) var account: Account?
    private var accountDevices: [Device] = []
    @Published private(set) var deviceOrder = DeviceOrder([], myID: "", now: 0, routes: nil)
    var devices: [Device] { deviceOrder.devices }
    @Published private(set) var deviceLimit: DeviceLimit?
    @Published private(set) var probes: [String: SpeedProbe] = [:]
    let updates = DeskUpdates()
    @Published private(set) var pairing: Pairing?
    @Published private(set) var peer: String?
    @Published private(set) var remote: RemoteSession?
    @Published private(set) var deviceID = ""
    @Published private(set) var name: String
    @Published private(set) var localIP = ""
    @Published private(set) var networkIssue: String?
    @Published private(set) var sharing = false
    @Published private(set) var lan = LANState.empty {
        didSet { refreshDeviceOrder() }
    }
    @Published private(set) var scanningLAN = false
    @Published private(set) var waitingLAN = false
    @Published var preferLAN = UserDefaults.standard.object(forKey: "preferLAN") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(preferLAN, forKey: "preferLAN")
            refreshDeviceOrder()
        }
    }
    var directRoutes: LANState? { preferLAN ? lan : nil }
    @Published var lanDiscoverable = UserDefaults.standard.object(forKey: "lanDiscoverable") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(lanDiscoverable, forKey: "lanDiscoverable")
            #if os(macOS)
            configureLANHost()
            #endif
        }
    }
    private let guestID = UUID().uuidString.lowercased()
    private var lanID: String { deviceID.isEmpty ? guestID : deviceID }
    private var visibleOnLAN: Bool { pairing == nil && (account == nil || lanDiscoverable) }
    @Published var quality = Quality(rawValue: UserDefaults.standard.string(forKey: "quality") ?? "") ?? .auto {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "quality") }
    }

    #if os(macOS)
    let host = MacHost()
    let hotkeys = QuickConnectHotkeys()
    @Published private(set) var controlled = false
    private var accountBroadcasting: Bool { false }
    #else
    // Only dismissing the root sheet revokes an invitation. Switching apps
    // and rebuilding the compact / regular dashboard leave it running.
    @Published var screenSharing = ScreenSharingSession.restored() {
        didSet {
            guard oldValue !== screenSharing else { return }
            oldValue?.stop()
            if oldValue?.accountDeviceID == deviceID {
                // Rejoin after the capture owner releases our virtual address.
                needsSharingSync = true
                nextHeartbeat = .distantPast
            }
        }
    }
    private var accountBroadcasting: Bool { screenSharing?.accountDeviceID != nil }
    var controlled: Bool { false }
    #endif

    private let mesh = DeskMesh.shared
    private var bootstrap: Bootstrap?
    private var networkTask: Task<Void, Error>?
    private var refreshDate = Date.distantFuture
    private var remember = false
    // Route the first frame locally. Only verified sessions can use account actions.
    @Published private(set) var restoringLogin = Keychain.hasSavedLogin
    @Published private(set) var restoreIssue: String?
    private var operation: Task<Void, Never>?
    private var generation = 0
    private var nextHeartbeat = Date.distantPast
    private var needsSharingSync = false
    private var meshIssue: String?
    private var refreshTask: Task<Account, Error>?
    private var deviceRevision = 0

    private struct Login {
        let session: Account
        let id: String
        let name: String
        let remember: Bool
        let issued = Date()
    }
    private var pendingLogin: Login?

    init() {
        #if os(macOS)
        let fallback = Host.current().localizedName ?? "Mac"
        #else
        let fallback = UIDevice.current.name
        #endif
        name = UserDefaults.standard.string(forKey: "deviceName") ?? fallback
        #if os(macOS)
        host.$controller.map { $0 != nil }.assign(to: &$controlled)
        hotkeys.onTrigger = { [weak self] slot in self?.quickConnect(slot) }
        #endif
    }

    func perform(_ title: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        error = nil
        activity = title
        generation += 1
        let id = generation
        operation = Task {
            defer {
                if generation == id { activity = nil; operation = nil }
            }
            do { try await work() }
            catch is CancellationError {}
            catch { if generation == id { self.error = error.localizedDescription } }
        }
    }

    let identities = DeviceIdentities()

    func restore() {
        guard restoringLogin, activity == nil else { return }
        restoreIssue = nil
        perform("正在恢复登录") {
            do {
                guard let token = try Keychain.load() else {
                    self.restoringLogin = false
                    return
                }
                let session: Account = try await Core.call("refresh", ["token": token])
                // Refresh rotates the token. Never register a deleted device during restore.
                try Keychain.save(session.refreshToken)
                guard let id = self.identities.savedID(for: session.user) else {
                    throw DeskError("请重新登录", status: 401)
                }
                let rows: [Device] = try await Core.call("devices", ["token": session.accessToken])
                guard let current = rows.first(where: { $0.id == id }) else {
                    throw DeskError("设备已移除", status: 401, code: "DEVICE_REVOKED")
                }
                let login = Login(session: session, id: id, name: current.deviceName, remember: true)
                _ = self.identities.remember(session.user, proposedID: id)
                self.activate(login)
                self.restoringLogin = false
                self.setDevices(rows)
                self.needsSharingSync = current.allowRemote
                // The regular poll sends the first heartbeat once the mesh is ready.
                self.nextHeartbeat = .distantPast
            } catch let failure as DeskError where failure.status == 401 {
                self.restoringLogin = false
                try Keychain.save(nil)
                throw failure
            } catch {
                self.restoreIssue = error.localizedDescription
            }
        }
    }

    func forgetSavedLogin() {
        guard restoringLogin, activity == nil else { return }
        restoringLogin = false
        restoreIssue = nil
        do { try Keychain.save(nil) }
        catch { self.error = error.localizedDescription }
    }

    func signIn(_ session: Account, id: String?, name: String, remember: Bool) async throws {
        stopHost()
        // Registration can commit before the network drops. Retry with the same ID.
        let stableID = identities.remember(session.user, proposedID: id)
        let login = Login(session: session, id: stableID,
                          name: name.trimmingCharacters(in: .whitespacesAndNewlines), remember: remember)
        try await bind(login)
    }

    private func bind(_ login: Login, replacing id: String? = nil) async throws {
        let cidr: String = try Core.local("address", ["id": login.id])
        var fields: [String: Any] = [
            "token": login.session.accessToken, "id": login.id, "ip": String(cidr.prefix { $0 != "/" }),
            "name": login.name, "allow": false
        ]
        fields["evict_device_id"] = id
        do {
            let _: Device = try await Core.call("register_device", fields)
        } catch let failure as DeskError where failure.code == "DEVICE_LIMIT_REACHED" {
            guard let limit = failure.limit, !limit.devices.isEmpty else { throw failure }
            pendingLogin = login
            deviceLimit = limit
            return
        }
        pendingLogin = nil
        deviceLimit = nil
        try Keychain.save(login.remember ? login.session.refreshToken : nil)
        activate(login)
        nextHeartbeat = Date().addingTimeInterval(120)
        try await fetchDevices()
    }

    private func activate(_ login: Login) {
        remember = login.remember
        deviceID = login.id
        setName(login.name)
        account = login.session
        refreshDate = login.issued.addingTimeInterval(login.session.expiresIn - 60)
        page = .devices
        #if os(macOS)
        hotkeys.setEnabled(true)
        #endif
        guard !accountBroadcasting else { return }
        // Device listing uses the account API and can run independently of EasyTier.
        networkTask = Task {
            defer { if !Task.isCancelled { self.networkTask = nil } }
            do {
                try Task.checkCancellation()
                try await self.joinAccountNetwork()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if !Task.isCancelled {
                    self.networkIssue = error.localizedDescription
                    self.nextHeartbeat = .distantPast
                }
                throw error
            }
        }
    }

    func replace(_ device: Device) async throws {
        guard let login = pendingLogin, deviceLimit?.devices.contains(where: { $0.id == device.id }) == true else { return }
        guard Date().timeIntervalSince(login.issued) < min(300, login.session.expiresIn) else {
            cancelLogin()
            throw DeskError("登录已过期，请重新登录")
        }
        do { try await bind(login, replacing: device.id) }
        catch let failure as DeskError where failure.status == 401 {
            cancelLogin()
            throw failure
        }
    }

    func cancelLogin() {
        guard let login = pendingLogin else { return }
        pendingLogin = nil
        deviceLimit = nil
        Task { let _: Bool? = try? await Core.call("logout", ["token": login.session.refreshToken]) }
    }

    private func setName(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        name = String(trimmed.prefix(128))
        UserDefaults.standard.set(name, forKey: "deviceName")
    }

    // The server rotates a refresh token on every use. Share the in-flight
    // request with the heartbeat so a user action cannot consume it twice.
    private func accessToken(minimumValidity: TimeInterval = 0) async throws -> String {
        guard let current = account else { throw DeskError("请先登录") }
        if refreshDate.timeIntervalSinceNow > minimumValidity { return current.accessToken }
        if let refreshTask { return try await refreshTask.value.accessToken }
        let task = Task<Account, Error> {
            let result: Account = try await Core.call("refresh", ["token": current.refreshToken])
            guard self.account?.refreshToken == current.refreshToken else { throw CancellationError() }
            self.account = result
            self.refreshDate = Date().addingTimeInterval(result.expiresIn - 60)
            if self.remember { try Keychain.save(result.refreshToken) }
            return result
        }
        refreshTask = task
        defer { refreshTask = nil }
        do { return try await task.value.accessToken }
        catch let failure as DeskError where failure.status == 401 && account?.refreshToken == current.refreshToken {
            try await signOut(revoke: false)
            throw failure
        }
    }

    private func ensureAccountNetwork() async throws {
        if let networkTask { try await networkTask.value }
        else if bootstrap == nil { try await joinAccountNetwork() }
    }

    private func cancelNetworkStartup() {
        networkTask?.cancel()
        networkTask = nil
    }

    private func joinAccountNetwork() async throws {
        guard !accountBroadcasting else { throw CancellationError() }
        let token = try await accessToken()
        let cidr: String = try Core.local("address", ["id": deviceID])
        let config: Bootstrap = try await Core.call("bootstrap", ["token": token])
        try Task.checkCancellation()
        guard account?.accessToken == token, pairing == nil, !accountBroadcasting else { throw CancellationError() }
        try await startNetwork(config.mesh, cidr, config.peers)
        try Task.checkCancellation()
        guard account?.accessToken == token, pairing == nil, !accountBroadcasting else { throw CancellationError() }
        bootstrap = config
        localIP = String(cidr.prefix { $0 != "/" })
    }

    private func startNetwork(_ config: MeshCredentials, _ cidr: String, _ peers: [String],
                              directOnly: Bool = false) async throws {
        meshIssue = nil
        do {
            try await mesh.start(networkName: config.networkName, networkSecret: config.networkSecret,
                                 hostname: name, ipv4CIDR: cidr, peers: peers, directOnly: directOnly)
        } catch {
            guard !lan.localIps.isEmpty, preferLAN || pairing?.isHost == true else { throw error }
            meshIssue = "虚拟网络未启动，当前仅支持局域网直连"
        }
        networkIssue = meshIssue
    }

    private func refreshDeviceOrder(rowsChanged: Bool = false) {
        let order = DeviceOrder(accountDevices, myID: deviceID, now: Date().timeIntervalSince1970, routes: directRoutes)
        if rowsChanged || order.onlineIDs != deviceOrder.onlineIDs { deviceOrder = order }
    }

    private func setDevices(_ rows: [Device]) {
        deviceRevision += 1
        accountDevices = rows
        refreshDeviceOrder(rowsChanged: true)
        probes = probes.filter { id, _ in rows.contains { $0.id == id } }
        if let current = rows.first(where: { $0.id == deviceID }), name != current.deviceName {
            setName(current.deviceName)
            #if os(macOS)
            configureLANHost()
            #endif
        }
    }

    func refresh() async throws {
        guard account != nil, pairing == nil else { return }
        try await ensureAccountNetwork()
        try await fetchDevices()
    }

    private func fetchDevices() async throws {
        let token = try await accessToken()
        let revision = deviceRevision
        let rows: [Device] = try await Core.call("devices", ["token": token])
        guard account?.accessToken == token, pairing == nil, revision == deviceRevision else { return }
        guard rows.contains(where: { $0.id == deviceID }) else {
            await revoked()
            return
        }
        setDevices(rows)
        if bootstrap != nil { networkIssue = meshIssue }
    }

    func move(_ id: String, to target: String) async throws {
        guard deviceOrder.sameGroup(id, target), let ids = accountDevices.moving(id, to: target) else { return }
        let token = try await accessToken()
        let rows: [Device] = try await Core.call("reorder", ["token": token, "device_ids": ids])
        guard account?.accessToken == token else { return }
        setDevices(rows)
    }

    func remove(_ device: Device) async throws {
        guard device.id != deviceID else { return }
        let token = try await accessToken()
        let _: Bool = try await Core.call("delete", ["token": token, "id": device.id])
        guard account?.accessToken == token else { return }
        setDevices(accountDevices.filter { $0.id != device.id })
    }

    func rename(_ device: Device, to value: String) async throws {
        if device.id == deviceID { return try await update(name: value) }
        let trimmed = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(128))
        guard !trimmed.isEmpty else { throw DeskError("请输入设备名称") }
        let token = try await accessToken()
        let updated: Device = try await Core.call("update", ["token": token, "id": device.id, "name": trimmed])
        guard account?.accessToken == token else { return }
        setDevices(accountDevices.map { $0.id == updated.id ? updated : $0 })
    }

    func update(name value: String? = nil) async throws {
        let id = deviceID
        let allow = sharing
        var fields: [String: Any] = ["token": try await accessToken(), "id": id, "allow": allow]
        guard id == deviceID, !accountBroadcasting else { return }
        if let value {
            let trimmed = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(128))
            guard !trimmed.isEmpty else { throw DeskError("请输入设备名称") }
            fields["name"] = trimmed
        }
        let updated: Device = try await Core.call("update", fields)
        guard id == deviceID else { return }
        needsSharingSync = sharing != allow
        setDevices(accountDevices.map { $0.id == updated.id ? updated : $0 })
    }

    func signOut(revoke: Bool = true) async throws {
        cancelNetworkStartup()
        let old = account
        let id = deviceID
        stopHost()
        #if os(macOS)
        hotkeys.setEnabled(false)
        #endif
        remote = nil
        account = nil
        needsSharingSync = false
        meshIssue = nil
        setDevices([])
        bootstrap = nil
        localIP = ""
        deviceID = ""
        page = .devices
        networkIssue = nil
        await mesh.stop()
        if let old, revoke {
            Task {
                let _: Device? = try? await Core.call("update", [
                    "token": old.accessToken, "id": id, "allow": false
                ])
                let _: Bool? = try? await Core.call("logout", ["token": old.refreshToken, "id": id])
            }
        }
        try Keychain.save(nil)
    }

    func revoked() async {
        guard account != nil else { return }
        generation += 1
        operation?.cancel()
        operation = nil
        activity = "正在断开连接"
        if let pair = pairing {
            pairing = nil
            peer = nil
            Task { let _: PairingEnd? = try? await Core.call("destroy", pair.parameters) }
        }
        defer { activity = nil }
        do {
            try await signOut(revoke: false)
            error = "本机已从账号中移除，请重新登录。"
        } catch { self.error = error.localizedDescription }
    }

    private func heartbeat() async throws {
        let token = try await accessToken()
        let id = deviceID
        do {
            let _: Bool = try await Core.call("heartbeat", ["token": token, "id": id, "ip": localIP])
        } catch let failure as DeskError where failure.status == 404 && failure.code == "NOT_FOUND" {
            if account?.accessToken == token, deviceID == id { await revoked() }
            return
        }
        guard account?.accessToken == token, pairing == nil, !accountBroadcasting else { return }
        nextHeartbeat = Date().addingTimeInterval(120)
        if needsSharingSync { try await update() }
    }

    // Skip overlapping operations and avoid polling the device list during a session.
    func poll() async {
        var nextDeviceRefresh = Date.distantPast
        while !Task.isCancelled {
            do {
                if let login = pendingLogin, activity == nil,
                   Date().timeIntervalSince(login.issued) >= min(300, login.session.expiresIn) {
                    cancelLogin()
                    error = "登录已过期，请重新登录"
                } else if let pair = pairing, activity == nil {
                    try await pollPairing(pair)
                } else if pairing == nil, account != nil, activity == nil, !accountBroadcasting {
                    let due = Date() >= nextHeartbeat
                    if due {
                        nextHeartbeat = Date().addingTimeInterval(30)
                        try await ensureAccountNetwork()
                        try await heartbeat()
                    }
                    // iOS sharing can start and end between two device heartbeats.
                    if activity == nil, remote == nil, !controlled,
                       due || (page == .devices && Date() >= nextDeviceRefresh &&
                               devices.contains { $0.isIOS && $0.id != deviceID }) {
                        nextDeviceRefresh = Date().addingTimeInterval(10)
                        try await refresh()
                    }
                }
            } catch is CancellationError { if Task.isCancelled { return } }
            catch {
                if account != nil || pairing != nil { networkIssue = error.localizedDescription }
            }
            // Heartbeats can expire even while a refresh is failing.
            if !accountDevices.isEmpty { refreshDeviceOrder() }
            try? await Task.sleep(nanoseconds: pairing == nil ? 2_000_000_000 : 3_000_000_000)
        }
    }

    private func pollPairing(_ pair: Pairing) async throws {
        do {
            let status: PairingStatus = try await Core.call("status", pair.parameters)
            guard pairing?.sessionToken == pair.sessionToken, status.code == pair.code else { return }
            if status.status == "destroyed" {
                endPairing()
                return
            }
            peer = pair.isHost ? status.controllerName : status.hostName
            if !pair.isHost { pairing?.hostLanIps = status.hostLanIps }
            networkIssue = meshIssue
        } catch let failure as DeskError where [401, 403, 404].contains(failure.status ?? 0) {
            if pairing?.sessionToken == pair.sessionToken { endPairing() }
        }
    }

    func beginPairing(code: String?) async throws {
        guard !controlled, remote == nil, pairing == nil else { return }
        if sharing {
            stopHost()
            if account != nil { try await update() }
        }
        let session: Pairing
        if let code {
            guard let clean = Pairing.normalize(code) else { throw DeskError("请输入有效的六位配对码") }
            session = try await Core.call("join", ["code": clean, "name": name])
        } else {
            #if os(macOS)
            session = try await Core.call("create", ["name": name])
            #else
            throw DeskError("请从「共享本机屏幕」发起系统广播")
            #endif
        }
        guard !controlled, !Task.isCancelled else {
            let _: PairingEnd? = try? await Core.call("destroy", session.parameters)
            try Task.checkCancellation()
            throw DeskError("请先断开正在进行的共享")
        }
        stopHost()
        pairing = session
        peer = session.peerName
        page = .pairing
        var joined = false
        do {
            try Task.checkCancellation()
            try await startNetwork(session.mesh, session.cidr, session.peers, directOnly: session.screenShare)
            joined = true
            try Task.checkCancellation()
            #if os(macOS)
            if session.isHost { try await startHost(session.mesh) }
            #endif
            do { try await pollPairing(session) }
            catch let error as DeskError where error.code == "NETWORK_ERROR" &&
                (session.isHost || directRoutes?.target(for: session).ips.isEmpty == false) {
                networkIssue = error.localizedDescription
            }
            if !session.isHost, pairing != nil { try await connectPairing() }
        } catch {
            if !joined || session.isHost || Task.isCancelled {
                if !Task.isCancelled { self.error = error.localizedDescription }
                endPairing()
            }
            throw error
        }
    }

    func connectPairing() async throws {
        guard let pair = pairing, !pair.isHost else { return }
        if Date().timeIntervalSince1970 >= pair.expiresAt { return endPairing() }
        try await connect(ip: pair.hostIp, name: pair.peerName ?? "远程设备",
                          secret: pair.mesh.networkSecret, target: directRoutes?.target(for: pair),
                          viewOnly: pair.screenShare)
    }

    func endPairing() {
        guard let old = pairing else { return }
        generation += 1
        operation?.cancel()
        stopHost()
        remote = nil
        pairing = nil
        peer = nil
        networkIssue = nil
        let preceding = operation
        activity = "正在退出临时协助"
        operation = Task {
            async let deletion: PairingEnd? = try? Core.call("destroy", old.parameters)
            await mesh.stop()
            await preceding?.value
            if let bootstrap {
                do {
                    try await startNetwork(bootstrap.mesh, localIP + "/16", bootstrap.peers)
                } catch { self.bootstrap = nil; networkIssue = error.localizedDescription }
            }
            if await deletion == nil { error = "本机已断开，服务端未确认配对码销毁" }
            nextHeartbeat = .distantPast
            activity = nil
            operation = nil
        }
    }

    // Discovery must keep ticking during cloud timeouts and while waiting for approval.
    func pollLAN() async {
        defer {
            let _: Bool? = try? Core.local("lan_stop", [:])
            lan = .empty
            scanningLAN = false
        }
        var scanned = false
        while !Task.isCancelled {
            if account != nil || page == .pairing || sharing {
                let id = lanID
                let scan = scanningLAN && !scanned
                var config: [String: Any] = [
                    "device_id": id, "name": name, "busy": controlled || remote != nil,
                    "allow_remote": false, "discoverable": visibleOnLAN, "scan": scan
                ]
                if pairing == nil { config["user_id"] = account?.user.id }
                if pairing?.isHost == true { config["pairing_code"] = pairing?.code }
                #if os(macOS)
                config["allow_remote"] = sharing && host.lanReady
                #endif
                do {
                    let snapshot: LANState = try await Core.call("lan_tick", ["config": config])
                    guard !Task.isCancelled else { return }
                    if id == lanID, snapshot != lan {
                        lan = snapshot
                        #if os(macOS)
                        configureLANHost()
                        #endif
                    }
                } catch { lan.issue = error.localizedDescription }
                if scanned { scanningLAN = false }
                scanned = scan
            } else if lan != .empty {
                let _: Bool? = try? Core.local("lan_stop", [:])
                lan = .empty
                scanningLAN = false
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    func scanLAN() {
        scanningLAN = true
        #if os(macOS)
        configureLANHost()
        #endif
    }

    func cancelLAN() {
        guard waitingLAN else { return }
        operation?.cancel()
    }

    private func prepareController() throws {
        guard !controlled, remote == nil, pairing == nil else { throw DeskError("请先断开正在进行的共享") }
        if sharing { stopHost() }
    }

    func requestLAN(_ request: LANInvitation, viewOnly: Bool) async throws {
        guard request.peer?.busy != true, request.peer?.allowRemote != false,
              !lan.localIps.contains(request.ip) else { throw DeskError("当前设备不可连接") }
        try prepareController()
        waitingLAN = true
        defer { waitingLAN = false }
        let grant = try await request.request(name: name, deviceID: lanID)
        try Task.checkCancellation()
        let target = LANTarget(peer: request.peer, cloud: [request.ip], local: lan.localIps, deviceID: grant.deviceID)
        try await connect(ip: nil, name: grant.hostName, secret: grant.secret, target: target,
                          viewOnly: viewOnly, requiresApproval: true)
    }

    func probe(_ device: Device) async throws {
        try await ensureAccountNetwork()
        let target = directRoutes?.target(for: device)
        guard let bootstrap, remote == nil, pairing == nil, !controlled, !device.isIOS, device.id != deviceID,
              device.isOnline(at: Date().timeIntervalSince1970, lan: target) else {
            throw DeskError("设备暂时无法测速")
        }
        probes[device.id] = nil
        let secret = bootstrap.mesh.networkSecret
        let result: SpeedProbe
        if let direct = try await target?.probe(secret: secret) {
            result = direct
        } else {
            try Task.checkCancellation()
            guard let ip = device.virtualIp, Device.isMeshAddress(ip), ip != localIP else {
                throw DeskError("局域网不可达，设备暂无可用的虚拟地址")
            }
            do {
                let ports = try await mesh.forward(to: ip, probing: true)
                result = try await Core.call("probe", [
                    "port": ports.gateway, "secret": secret, "direct": ports.direct
                ])
            } catch {
                await mesh.closeForwards()
                throw error
            }
            await mesh.closeForwards()
        }
        try Task.checkCancellation()
        probes[device.id] = result
    }

    #if os(macOS)
    private func quickConnect(_ slot: Int) {
        guard account != nil, activity == nil, pairing == nil, remote == nil else { return }
        NSApp.unhide(nil)
        NSApp.activate()
        if let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.canBecomeMain }) {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        }
        perform("正在连接设备 #\(slot + 1)") {
            if !self.devices.indices.contains(slot) { try await self.refresh() }
            guard self.devices.indices.contains(slot) else { throw DeskError("该位置还没有设备") }
            let device = self.devices[slot]
            guard device.id != self.deviceID else { throw DeskError("该位置是本机") }
            try await self.connect(device)
        }
    }
    #endif

    func connect(_ device: Device, viewOnly: Bool = false) async throws {
        if account != nil, pairing == nil { try await ensureAccountNetwork() }
        let target = directRoutes?.target(for: device)
        guard let bootstrap, device.canConnect(myID: deviceID, now: Date().timeIntervalSince1970, lan: target) else {
            throw DeskError("设备暂不可连接，请确认对方已开启共享并刷新列表")
        }
        try prepareController()
        try await connect(ip: device.virtualIp, name: device.deviceName,
                          secret: bootstrap.mesh.networkSecret, target: target,
                          viewOnly: device.isIOS || viewOnly, directOnly: device.isIOS)
    }

    private func connect(ip: String?, name title: String, secret: String, target: LANTarget?,
                         viewOnly: Bool = false, requiresApproval: Bool = false, directOnly: Bool = false) async throws {
        guard !controlled, remote == nil else { throw DeskError("当前设备不可连接") }
        try Task.checkCancellation()
        let hevc = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        let direct = try await target?.prepare(secret: secret, quality: quality)
        try Task.checkCancellation()
        if let direct {
            let url = try direct.viewerURL(secret: secret, name: name, quality: quality, hevc: hevc, viewOnly: viewOnly)
            var session = RemoteSession(name: title, url: url, requiresApproval: requiresApproval)
            #if os(iOS)
            // Only a previously authorized account desktop may resume. Never reuse
            // a one-time grant, a pairing credential or an unverified LAN address.
            if !viewOnly, !requiresApproval, pairing == nil, account != nil,
               let id = target?.deviceID, devices.contains(where: { $0.id == id && $0.os.lowercased() == "macos" }) {
                let sessionID = session.id
                session.refreshEndpoint = { [weak self] in
                    guard let self, self.remote?.id == sessionID, self.pairing == nil,
                          let device = self.devices.first(where: { $0.id == id }),
                          let routes = self.directRoutes, let secret = self.bootstrap?.mesh.networkSecret,
                          let plan = try await routes.target(for: device).prepare(secret: secret, quality: self.quality),
                          self.remote?.id == sessionID, !Task.isCancelled else { return nil }
                    return try plan.viewerURL(secret: secret, name: self.name, quality: self.quality, hevc: hevc)
                }
            }
            #endif
            remote = session
            return
        }
        guard let ip, Device.isMeshAddress(ip), ip != localIP else {
            throw DeskError("局域网直连不可用，请确认对方已开启共享并处于同一网络")
        }
        do {
            let requireDirect = directOnly || pairing?.screenShare == true
            var ports = try await mesh.forward(to: ip, requireDirect: requireDirect)
            let mode: Quality = quality == .lan ? .auto : quality
            let plan: StreamPlan = try await Core.call("prepare", [
                "port": ports.gateway, "secret": secret, "quality": mode.rawValue, "direct": ports.direct
            ])
            try Task.checkCancellation()
            if plan.streamPort != 48191 {
                ports = try await mesh.forward(to: ip, streamPort: plan.streamPort, requireDirect: requireDirect)
            }
            try Task.checkCancellation()
            let url = try plan.viewerURL(localPort: ports.stream, secret: secret, name: name,
                                         quality: mode, hevc: hevc, viewOnly: viewOnly)
            remote = RemoteSession(name: title, url: url)
        } catch {
            await mesh.closeForwards()
            throw error
        }
    }

    func disconnect() {
        if pairing != nil { return endPairing() }
        remote = nil
        perform("正在断开") { await self.mesh.closeForwards() }
    }

    #if os(iOS)
    func shareAccountScreen() async throws {
        guard screenSharing == nil, remote == nil, pairing == nil, !deviceID.isEmpty else { return }
        // Allow time for the system picker and the first broadcast heartbeat.
        let token = try await accessToken(minimumValidity: 420)
        let id = deviceID
        // ReplayKit can outlive the app. Only one mesh may own the account IP,
        // and the capture process always runs it in P2P-only mode.
        cancelNetworkStartup()
        await mesh.stop()
        bootstrap = nil
        nextHeartbeat = .distantPast
        try Task.checkCancellation()
        guard id == deviceID, account?.accessToken == token else { return }
        let credentials = BroadcastAccount(deviceID: id, accessToken: token)
        screenSharing = ScreenSharingSession(name: name, account: credentials)
    }

    func background() {
        if pairing != nil { endPairing() }
        else if remote != nil { disconnect() }
        else { operation?.cancel() }
        nextHeartbeat = .distantPast
    }
    #endif

    func stopHost() {
        #if os(macOS)
        host.stop()
        if sharing, account != nil, pairing == nil {
            needsSharingSync = true
            nextHeartbeat = .distantPast
        }
        if sharing { Task { await mesh.setHosting(false) } }
        #else
        if accountBroadcasting { screenSharing = nil }
        #endif
        sharing = false
    }

    #if os(macOS)
    private func configureLANHost() {
        guard sharing else { return }
        host.configureLAN(deviceID: lanID, addresses: lan.localIps, pairingTag: pairing?.pairingCodeTag,
                          discoverable: visibleOnLAN, hostname: name)
    }

    private func startHost(_ config: MeshCredentials?) async throws {
        // Guest sharing has no account or mesh credentials. Only an approved LAN grant is usable.
        try await host.start(address: "127.0.0.1", secret: config?.networkSecret ?? UUID().uuidString, hostname: name)
        if config != nil, !(await mesh.setHosting(true, gatewayPort: host.gatewayPort, streamPort: host.streamPort)) {
            guard !lan.localIps.isEmpty else {
                host.stop()
                throw DeskError("无法开启共享端口")
            }
            meshIssue = "虚拟网络共享不可用，当前仅支持局域网共享"
            networkIssue = meshIssue
        }
        sharing = true
        configureLANHost()
        if Task.isCancelled { stopHost(); throw CancellationError() }
    }

    func setSharing(_ enabled: Bool) async throws {
        guard pairing == nil, remote == nil else { return }
        if enabled {
            if account != nil { try await ensureAccountNetwork() }
            guard account == nil || bootstrap != nil else { throw DeskError("尚未加入账号网络") }
            try await startHost(bootstrap?.mesh)
        } else { stopHost() }
        guard account != nil else { return }
        do { try await update() }
        catch let error as DeskError where error.code == "NETWORK_ERROR" && sharing && host.lanReady {
            needsSharingSync = true
            networkIssue = "局域网共享已开启，网络恢复后将重试同步共享状态"
        }
        catch { stopHost(); throw error }
    }

    func stopSharing() {
        if pairing != nil { return endPairing() }
        stopHost()
        guard account != nil else { return }
        perform("正在关闭共享") { try await self.update() }
    }
    #endif
}
