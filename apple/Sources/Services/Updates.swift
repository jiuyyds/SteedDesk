import Combine
import Foundation

struct UpdateEndpoint: Decodable {
    let baseUrl: String
    let platform: String
    let arch: String

    func socketURL(deviceID: String, version: String, build: UInt64) -> URL? {
        guard !deviceID.isEmpty, var parts = URLComponents(string: baseUrl), parts.host != nil,
              parts.scheme == "https" || parts.scheme == "http" else { return nil }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.path = "/api/updates/ws"
        parts.queryItems = [
            URLQueryItem(name: "device_id", value: deviceID),
            URLQueryItem(name: "platform", value: platform),
            URLQueryItem(name: "arch", value: arch),
            URLQueryItem(name: "version", value: version),
            URLQueryItem(name: "build", value: String(build))
        ]
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }
}

struct AppRelease: Decodable {
    let version: String
    let build: UInt64
    let platform: String
    let arch: String
    let notes: String

    // Match the desktop updater's numeric version ordering, with the build as the tiebreaker.
    func isNewer(than currentVersion: String, build currentBuild: UInt64) -> Bool {
        func order(_ version: String, _ build: UInt64) -> (UInt64, UInt64, UInt64, UInt64) {
            let core = version.trimmingCharacters(in: .whitespacesAndNewlines)
                .drop(while: { $0 == "v" }).prefix { $0 != "-" && $0 != "+" }
            let parts = core.split(separator: ".", omittingEmptySubsequences: false).prefix(3)
                .map { UInt64($0) ?? 0 } + [0, 0, 0]
            return (parts[0], parts[1], parts[2], build)
        }
        return order(version, build) > order(currentVersion, currentBuild)
    }
}

@MainActor
final class DeskUpdates: ObservableObject {
    private struct Latest: Decodable {
        let release: AppRelease?
    }

    private struct Message: Decodable {
        let type: String
        let device_id: String?
        let release: AppRelease?
    }

    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    let build = UInt64(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    @Published private(set) var pushConnected = false
    @Published private(set) var available: AppRelease?
    @Published private(set) var checking = false
    @Published private(set) var checkResult: String?

    private let endpoint: UpdateEndpoint?
    private var activeSession: URLSession?

    init(endpoint: UpdateEndpoint? = try? Core.local("update_endpoint", [:])) {
        self.endpoint = endpoint
    }

    func check() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        do {
            let result: Latest = try await Core.call("latest_release", [:])
            guard !Task.isCancelled else { return }
            if let release = result.release { consider(release) }
            checkResult = available == nil ? (result.release == nil ? "暂无适用于本机的发布版本" : "已是最新版本") : nil
        } catch {
            checkResult = "检查失败，\(error.localizedDescription)"
        }
    }

    private func consider(_ release: AppRelease) {
        guard let endpoint, release.platform.lowercased() == endpoint.platform.lowercased(),
              release.arch.lowercased() == endpoint.arch.lowercased(),
              release.isNewer(than: available?.version ?? version, build: available?.build ?? build) else { return }
        available = release
        checkResult = nil
    }

    func watch(deviceID: String, onRevoked: @escaping @MainActor () async -> Void) async {
        guard !Task.isCancelled else { return }
        activeSession?.invalidateAndCancel()
        activeSession = nil
        pushConnected = false
        guard let url = endpoint?.socketURL(deviceID: deviceID, version: version, build: build) else { return }
        let session = URLSession(configuration: .ephemeral)
        activeSession = session
        defer {
            session.invalidateAndCancel()
            if activeSession === session {
                activeSession = nil
                pushConnected = false
            }
        }
        var delay = 3
        while !Task.isCancelled, activeSession === session {
            let socket = session.webSocketTask(with: url)
            socket.maximumMessageSize = 256 * 1024
            socket.resume()
            let revoked = await withTaskCancellationHandler {
                await listen(socket, session: session, deviceID: deviceID)
            } onCancel: {
                socket.cancel()
            }
            socket.cancel(with: .goingAway, reason: nil)
            guard !Task.isCancelled, activeSession === session else { return }
            if pushConnected { delay = 3 }
            pushConnected = false
            if revoked {
                await onRevoked()
                return
            }
            do { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
            catch { return }
            delay = min(delay * 2, 60)
        }
    }

    // The hub answers an application-level ping. Close a stalled connection so watch can reconnect.
    private func listen(_ socket: URLSessionWebSocketTask, session: URLSession, deviceID: String) async -> Bool {
        var awaitingReply = false
        let keepAlive = Task {
            do {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 45_000_000_000)
                    if awaitingReply { socket.cancel(); return }
                    awaitingReply = true
                    try await socket.send(.string(#"{"type":"ping"}"#))
                }
            } catch { socket.cancel() }
        }
        defer { keepAlive.cancel() }
        let decoder = JSONDecoder()
        while !Task.isCancelled, let frame = try? await socket.receive() {
            guard !Task.isCancelled, activeSession === session else { return false }
            guard case .string(let text) = frame,
                  let message = try? decoder.decode(Message.self, from: Data(text.utf8)) else { continue }
            switch message.type {
            case "hello", "pong":
                pushConnected = true
                awaitingReply = false
            case "update_available":
                if let release = message.release { consider(release) }
            case "device_revoked" where message.device_id == deviceID:
                return true
            default: break
            }
        }
        return false
    }
}
