import Foundation

@main
struct ClientTests {
    static func main() async throws {
        let suite = "SteedDesk.ClientTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let identities = DeviceIdentities(defaults: defaults)
        defaults.set("legacy", forKey: "device.first")
        precondition(identities.loginID(for: "a@example.com") == nil)
        let first = Account.User(id: "first", email: "a@example.com")
        precondition(identities.remember(first, proposedID: nil) == "legacy")
        precondition(identities.loginID(for: "A@example.com") == "legacy")
        let second = Account.User(id: "second", email: "b@example.com")
        let id = identities.loginID(for: second.email)!
        precondition(id != "legacy")
        precondition(identities.remember(second, proposedID: id) == id)
        precondition(identities.loginID(for: second.email) == id)
        precondition(identities.savedID(for: second) == id)
        precondition(Pairing.normalize("  abc 234\n") == "ABC234")
        precondition(Pairing.normalize("0aBC1A") == nil)
        precondition(Pairing.normalize("ABC2345") == nil)
        precondition(Pairing.isScreenShare(Pairing.screenShareName("iPad")))
        precondition(!Pairing.isScreenShare("iOS 开发用 Mac"))
        precondition(!Pairing.isScreenShare(nil))
        let row = Device(id: "1", deviceName: "PC", os: "windows", virtualIp: "10.144.15.2",
                         allowRemote: true, lastSeenAt: 10)
        precondition(row.isOnline(at: 310) && !row.isOnline(at: 311))
        precondition(!row.canControl(myID: "1", now: 43))
        precondition(row.canControl(myID: "2", now: 43))
        let mobile = Device(id: "1", deviceName: "iPad", os: "ios", virtualIp: "10.144.15.2",
                            allowRemote: true, lastSeenAt: 10)
        precondition(mobile.canConnect(myID: "2", now: 43), "A sharing iPad should accept an account connection")
        precondition(!mobile.canControl(myID: "2", now: 43), "Account sharing must stay view-only")
        precondition(!mobile.canConnect(myID: "1", now: 43))
        precondition(!mobile.canConnect(myID: "2", now: 311))
        let inactive = Device(id: "1", deviceName: "iPad", os: "ios", virtualIp: "10.144.15.2",
                              allowRemote: false, lastSeenAt: 10)
        precondition(!inactive.canConnect(myID: "2", now: 43))
        for invalid in ["127.0.0.1", "10.145.1.1", "10.144.256.0", "10.144.2.2:8000", "10.144.05.2",
                        "10.144.0.0", "10.144.255.255"] {
            precondition(!Device.isMeshAddress(invalid))
        }

        let url = try StreamPlan(streamPort: 48191, tier: .init(width: 1920, height: 1080, fps: 60, bitrateKbps: 3000))
            .viewerURL(localPort: 52345, secret: "a+b&=", name: "家 + A", quality: .auto, hevc: true)
        precondition(url.host == "127.0.0.1" && url.port == 52345 && url.path == "/stream")
        precondition(url.absoluteString.contains("secret=a%2Bb%26%3D"))
        precondition(url.absoluteString.contains("controller=%E5%AE%B6%20%2B%20A"))
        precondition(url.absoluteString.contains("abr=1") && url.absoluteString.contains("bitrate=3000"))
        precondition(url.absoluteString.contains("res_locked=0"))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let conflict = Data(#"""
        {"error":"full","status":409,"code":"DEVICE_LIMIT_REACHED","limit":{"max_devices":3,"devices":[
          {"id":"pc","device_name":"PC","os":"windows","allow_remote":true,"last_seen_at":5,"sort_order":2},
          {"id":"me","device_name":"Mac","os":"macos","allow_remote":false,"last_seen_at":12,"sort_order":4},
          {"id":"phone","device_name":"Phone","os":"ios","allow_remote":false,"last_seen_at":22,
           "sort_order":8,"is_offline":true}
        ]}}
        """#.utf8)
        do {
            let _: Device = try Core.decode(conflict)
            fatalError("Unregistered device must not be accepted")
        } catch let error as DeskError {
            precondition(error.status == 409 && error.limit?.maxDevices == 3)
            let devices = error.limit!.devices
            precondition(devices.map(\.id) == ["pc", "me", "phone"])
            precondition(!devices[2].isOnline(at: 25))
            let mixed = [devices[2], devices[0], devices[1], row]
            let order = DeviceOrder(mixed, myID: "me", now: 311, routes: nil)
            precondition(order.devices.map(\.id) == ["me", "phone", "pc", "1"])
            precondition(order.onlineIDs == ["me"])
            precondition(order.sameGroup("phone", "pc") && !order.sameGroup("me", "pc"))
            let expired = DeviceOrder(mixed, myID: "me", now: 500, routes: nil)
            precondition(expired.onlineIDs == ["me"], "Local device stays online")
            let recent = DeviceOrder(mixed, myID: "me", now: 25, routes: nil)
            precondition(recent.devices.map(\.id) == ["pc", "me", "1", "phone"])
            precondition(devices.moving("pc", to: "phone") == ["me", "phone", "pc"])
            precondition(devices.moving("phone", to: "pc") == ["phone", "pc", "me"])
            precondition(devices.moving("missing", to: "me") == nil)
            precondition(devices.moving("me", to: "me") == nil)
        }
        let nearby = try decoder.decode(LANState.self, from: Data(#"""
        {"local_ips":["192.168.1.4"],"peers":[
          {"device_id":"1","device_name":"PC","os":"windows","lan_ip":"192.168.1.5",
           "gateway_port":48192,"allow_remote":true,"busy":false,"same_account":true,"discoverable":false},
          {"device_id":"2","device_name":"Guest","os":"windows","lan_ip":"192.168.1.7",
           "gateway_port":48190,"allow_remote":true,"busy":true,"same_account":false,"discoverable":true}
        ]}
        """#.utf8))
        var offline = row
        offline.lanIps = ["192.168.1.4", "192.168.1.5", "127.0.0.1", "192.168.1.6"]
        let lan = nearby.target(for: offline)
        precondition(lan.ips == ["192.168.1.5", "192.168.1.6"])
        precondition(lan.gatewayPort == 48192)
        precondition(offline.canControl(myID: "3", now: 500, lan: lan))
        precondition(DeviceOrder([offline], myID: "3", now: 500, routes: nearby).onlineIDs == ["1"])
        offline.isOffline = true
        precondition(DeviceOrder([offline], myID: "3", now: 500, routes: nearby).onlineIDs.isEmpty)
        precondition(!offline.canControl(myID: "3", now: 500, lan: lan))
        precondition(mobile.canConnect(myID: "3", now: 500, lan: lan))
        precondition(!mobile.canControl(myID: "3", now: 500, lan: lan))
        precondition(!offline.canControl(myID: "1", now: 500, lan: lan))
        precondition(nearby.nearby(excluding: [offline]).map(\.deviceId) == ["2"])
        let direct = try decoder.decode(StreamPlan.self, from: Data(#"""
        {"route":"lan","target_ip":"192.168.1.5","stream_port":48191,"rtt_ms":1.2,
         "tier":{"width":0,"height":0,"fps":60,"bitrate_kbps":35000}}
        """#.utf8))
        let directURL = try direct.viewerURL(secret: "one+time", name: "Mac", quality: .lan, hevc: true, viewOnly: true)
        precondition(directURL.host == "192.168.1.5" && directURL.port == 48191)
        precondition(ViewerEndpoint(directURL)?.isLAN == true && ViewerEndpoint(directURL)?.viewOnly == true)
        precondition(ViewerEndpoint(directURL)?.measuredRTT == 1.2)
        precondition(directURL.absoluteString.contains("res_locked=1"))
        precondition(ViewerEndpoint(directURL)?.url(.clipboard).host == directURL.host)
        let address: String = try await Core.call("address", ["id": "desk"])
        precondition(address.hasPrefix("10.144.") && address.hasSuffix("/16"))
        do {
            let _: String = try await Core.call("login", ["password": "redact-me"])
            fatalError("Invalid request accepted")
        } catch {
            precondition(!error.localizedDescription.contains("redact-me"))
        }
        print("Client tests passed")
    }
}
