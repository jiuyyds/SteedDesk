import Foundation
import Network

@main
@MainActor
struct UpdateTests {
    static func main() async throws {
        let endpoint = UpdateEndpoint(baseUrl: "https://example.com/", platform: "macos", arch: "arm64")
        let url = endpoint.socketURL(deviceID: "a&b", version: "0.2.5", build: 5)!
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        precondition(parts.scheme == "wss" && parts.host == "example.com" && parts.path == "/api/updates/ws")
        let fields = Dictionary(uniqueKeysWithValues: parts.queryItems!.map { ($0.name, $0.value!) })
        precondition(fields == ["platform":"macos", "arch":"arm64", "device_id":"a&b", "version":"0.2.5", "build":"5"])
        precondition(endpoint.socketURL(deviceID: "", version: "1", build: 1) == nil)

        let release: AppRelease = try Core.decode(Data(#"""
        {"value":{"version":"v0.10.0","build":3,"platform":"macos","arch":"arm64","notes":"新版本"}}
        """#.utf8))
        precondition(release.isNewer(than: "0.2.9", build: 1000))
        precondition(release.isNewer(than: "0.10.0", build: 2))
        precondition(!release.isNewer(than: "0.10", build: 3))
        precondition(!release.isNewer(than: "0.10.1", build: 1))

        try await push()
        print("Update tests passed")
    }

    private static func wait(line: UInt = #line, until ready: () -> Bool) async throws {
        for _ in 0..<250 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        preconditionFailure("Timed out waiting for the local update hub", line: line)
    }

    private static func push() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        let listener = try NWListener(using: parameters)
        var clients: [NWConnection] = []
        listener.newConnectionHandler = { connection in
            DispatchQueue.main.async {
                clients.append(connection)
                connection.start(queue: .main)
                send(#"{"type":"hello","tag":"macos:arm64"}"#, to: connection)
            }
        }
        listener.start(queue: .main)
        defer {
            listener.cancel()
            for client in clients { client.cancel() }
        }
        try await wait { (listener.port?.rawValue ?? 0) != 0 }
        let endpoint = UpdateEndpoint(baseUrl: "http://127.0.0.1:\(listener.port!.rawValue)", platform: "macos", arch: "arm64")
        let updates = DeskUpdates(endpoint: endpoint)
        var revoked = 0
        let first = Task { await updates.watch(deviceID: "mine") { revoked += 1 } }
        try await wait { updates.pushConnected }
        send(#"{"type":"device_revoked","device_id":"other"}"#, to: clients[0])
        send(#"{"type":"device_revoked"}"#, to: clients[0])
        send(#"{"type":"update_available","release":{"version":"999.0","build":5,"platform":"ios","arch":"arm64","notes":"wrong"}}"#, to: clients[0])
        send(#"{"type":"update_available","release":{"version":"10.0","build":7,"platform":"macos","arch":"arm64","notes":"test"}}"#, to: clients[0])
        try await wait { updates.available?.notes == "test" }
        precondition(revoked == 0, "Foreign or missing device IDs must not sign us out")
        clients[0].cancel()
        try await wait { clients.count == 2 && updates.pushConnected }
        send(#"{"type":"device_revoked","device_id":"mine","reason":"evicted"}"#, to: clients[1])
        try await wait { revoked == 1 && !updates.pushConnected }
        await first.value

        var stopped = false
        let second = Task {
            await updates.watch(deviceID: "new") { revoked += 1 }
            stopped = true
        }
        try await wait { updates.pushConnected }
        second.cancel()
        try await wait { stopped }
        precondition(!updates.pushConnected && revoked == 1)
    }

    private static func send(_ text: String, to client: NWConnection) {
        let frame = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "push", metadata: [frame])
        client.send(content: Data(text.utf8), contentContext: context, isComplete: true, completion: .idempotent)
    }
}
