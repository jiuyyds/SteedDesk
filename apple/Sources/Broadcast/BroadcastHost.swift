import Foundation
import ImageIO
import VideoToolbox

private extension BroadcastAccount {
    func heartbeat(ip: String) async throws {
        let _: Bool = try await Core.call("heartbeat", ["token": accessToken, "id": deviceID, "ip": ip])
    }

    func setAvailable(_ enabled: Bool) async throws {
        let device: Device = try await Core.call("update", ["token": accessToken, "id": deviceID, "allow": enabled])
        guard device.id == deviceID, device.allowRemote == enabled else {
            throw HostError("未能同步屏幕共享状态")
        }
    }
}

/// The capture process owns both the network and the availability it advertises,
/// including while the main app is suspended during a ReplayKit broadcast.
@MainActor
final class BroadcastHost {
    private let mesh = DeskMesh()
    private var deviceID = UUID().uuidString
    private var server: HostServer?
    private var pair: Pairing?
    private var advertisedAccount: BroadcastAccount?
    private let video = BroadcastVideo()
    private var session: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var expiresAt = Date.distantFuture
    let revocation = DispatchGroup()
    private var paused = false
    private(set) var state = BroadcastState.starting
    var onChange: ((BroadcastState) -> Void)?

    private func update(_ value: BroadcastState) {
        state = value
        onChange?(value)
    }

    func start(name: String, account: BroadcastAccount?) {
        guard session == nil else { return }
        video.onFailure = { [weak self] in self?.stop($0.localizedDescription) }
        session = Task { [weak self, revocation] in
            do {
                if let account {
                    try await self?.shareAccount(account, name: name)
                    return
                }
                let hostname = Pairing.screenShareName(name)
                let result: Pairing = try await Core.call("create", ["name": hostname])
                guard let self, !Task.isCancelled else {
                    Self.destroy(result, pending: revocation)
                    return
                }
                self.pair = result
                try await self.shareTemporary(result, name: hostname)
            } catch {
                if !Task.isCancelled { self?.stop(error.localizedDescription) }
            }
        }
        update(.starting)
    }

    private func shareAccount(_ account: BroadcastAccount, name: String) async throws {
        deviceID = account.deviceID
        let cidr: String = try Core.local("address", ["id": deviceID])
        let ip = String(cidr.prefix { $0 != "/" })
        try await account.heartbeat(ip: ip)
        try Task.checkCancellation()
        let network: Bootstrap = try await Core.call("bootstrap", ["token": account.accessToken])
        try Task.checkCancellation()
        let lanOnly = try await open(network.mesh, cidr: cidr, peers: network.peers, name: name)
        advertisedAccount = account
        try await account.setAvailable(true)
        try Task.checkCancellation()
        if case .starting = state { update(.available(lanOnly: lanOnly)) }
        var nextHeartbeat = Date().addingTimeInterval(120)
        while !Task.isCancelled {
            do {
                // There is only one viewing slot. Withdraw the button for other
                // account devices once this viewer has authenticated.
                if case .sharing = state, advertisedAccount != nil {
                    try await account.setAvailable(false)
                    advertisedAccount = nil
                }
                if Date() >= nextHeartbeat {
                    try await account.heartbeat(ip: ip)
                    nextHeartbeat = Date().addingTimeInterval(120)
                }
            } catch let error as DeskError where error.code == "NETWORK_ERROR" {
                // A temporary API outage must not interrupt an established direct stream.
            }
            try await Task.sleep(nanoseconds: 3_000_000_000)
            try refreshLAN(name: name)
        }
    }

    private func open(_ config: MeshCredentials, cidr: String, peers: [String], name: String) async throws -> Bool {
        let server = try HostServer(address: "127.0.0.1", secret: config.networkSecret,
                                    hostname: name, viewOnly: true)
        self.server = server
        server.onConnect = { [weak self] viewer, options in self?.connected(viewer, options) }
        server.onCommand = { [weak self] in self?.video.handle($0) }
        server.onFailure = { [weak self] in self?.stop($0.localizedDescription) }
        server.onDisconnect = { [weak self] in self?.stop("对方已断开连接") }
        try await server.start()
        try Task.checkCancellation()
        var lanOnly = false
        do {
            try await mesh.start(networkName: config.networkName, networkSecret: config.networkSecret,
                                 hostname: name, ipv4CIDR: cidr, peers: peers, directOnly: true)
            try Task.checkCancellation()
            guard await mesh.setHosting(true, gatewayPort: server.gatewayPort, streamPort: server.streamPort)
            else { throw HostError("无法开启 P2P 共享端口") }
        } catch {
            try Task.checkCancellation()
            let addresses: [String] = try Core.local("lan_ips", [:])
            guard !addresses.isEmpty else { throw error }
            lanOnly = true
        }
        try Task.checkCancellation()
        try refreshLAN(name: name)
        return lanOnly
    }

    private func refreshLAN(name: String) throws {
        let ips: [String] = try Core.local("lan_ips", [:])
        server?.configureLAN(deviceID: deviceID, addresses: ips, pairingTag: pair?.pairingCodeTag,
                             discoverable: false, hostname: name)
    }

    private func shareTemporary(_ pair: Pairing, name: String) async throws {
        expiresAt = Date(timeIntervalSince1970: pair.expiresAt)
        guard pair.isHost, Pairing.normalize(pair.code) != nil, !pair.pairingCodeTag.isEmpty, expiresAt > Date(),
              let viewerIP = pair.controllerIp, Device.isMeshAddress(viewerIP) else {
            throw HostError("配对信息无效，请重新共享")
        }
        let lanOnly = try await open(pair.mesh, cidr: pair.cidr, peers: pair.peers, name: name)
        update(.waiting(code: pair.code, until: expiresAt, lanOnly: lanOnly))
        // Neither a blocked status request nor a suspended UI may extend access.
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if Date() >= self.expiresAt { return self.stop("配对码已过期") }
                if case .sharing = self.state, self.server?.streamIsLAN == false,
                   !(await self.mesh.hasDirectRoute(to: viewerIP)) {
                    return self.stop("P2P 直连已断开，屏幕共享已停止")
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        while !Task.isCancelled {
            do {
                let status: PairingStatus = try await Core.call("status", pair.parameters)
                try Task.checkCancellation()
                guard status.code == pair.code, !["destroyed", "expired"].contains(status.status) else {
                    return stop("临时协助已结束")
                }
            } catch let error as DeskError where error.code == "NETWORK_ERROR" {
                // Temporary API outages do not change the local expiration date.
            }
            try await Task.sleep(nanoseconds: 3_000_000_000)
            try refreshLAN(name: name)
        }
    }

    private func connected(_ viewer: String, _ options: HostOptions) {
        guard let server, options.viewOnly, Date() < expiresAt else {
            return stop("当前共享不可用")
        }
        switch state {
        case .available, .waiting: break
        case .starting where advertisedAccount != nil: break  // The viewer saw the update before its HTTP reply.
        default: return stop("当前共享不可用")
        }
        update(.sharing(viewer: viewer, until: pair == nil ? nil : expiresAt, lan: server.streamIsLAN))
        video.connect(server: server, options: options)
    }

    func push(_ sample: CMSampleBuffer, orientation: CGImagePropertyOrientation) {
        guard !paused, Date() < expiresAt, let image = sample.imageBuffer else { return }
        video.push(image, orientation: orientation, timestamp: DispatchTime.now().uptimeNanoseconds / 1_000)
    }

    func pause(_ value: Bool) {
        guard paused != value else { return }
        paused = value
        if paused { video.clearFrame() }
    }

    func stop(_ message: String = "屏幕共享已结束") {
        guard let session else { return }
        session.cancel()
        self.session = nil
        watchdog?.cancel()
        watchdog = nil
        video.stop()
        server?.onDisconnect = nil
        server?.stop()
        server = nil
        Task { [mesh] in await mesh.stop() }
        if let pair { Self.destroy(pair, pending: revocation) }
        pair = nil
        if let account = advertisedAccount {
            advertisedAccount = nil
            revocation.enter()
            Task { [revocation] in
                defer { revocation.leave() }
                // A late response to the initial update must not re-enable a stopped broadcast.
                await session.value
                try? await account.setAvailable(false)
            }
        }
        update(.ended(message))
    }

    private static func destroy(_ pair: Pairing, pending: DispatchGroup) {
        pending.enter()
        Task.detached {
            defer { pending.leave() }
            let _: PairingEnd? = try? await Core.call("destroy", pair.parameters)
        }
    }
}
