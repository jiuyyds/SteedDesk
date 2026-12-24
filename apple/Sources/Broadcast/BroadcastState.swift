import Foundation
import Security

enum BroadcastState: Codable, Equatable {
    case starting
    case available(lanOnly: Bool)
    case waiting(code: String, until: Date, lanOnly: Bool)
    case sharing(viewer: String, until: Date?, lan: Bool)
    case ended(String)
}

struct BroadcastAccount {
    let deviceID: String
    let accessToken: String
}

protocol BroadcastTokenStore {
    func save(_ token: String, for id: UUID) throws
    func take(for id: UUID) -> String?
    func remove(for id: UUID)
}

private enum BroadcastError: LocalizedError {
    case credential, active

    var errorDescription: String? {
        switch self {
        case .credential: return "无法获取账号共享凭据，请解锁设备并重新发起共享"
        case .active: return "请先停止正在进行的屏幕共享"
        }
    }
}

/// The ReplayKit extension and app share a keychain access group. Each
/// invitation carries a one-use lookup ID, never a login or network secret.
private struct BroadcastKeychain: BroadcastTokenStore {
    let group: String

    private func item(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrAccessGroup as String: group,
         kSecAttrService as String: "SteedDesk.Broadcast",
         kSecAttrAccount as String: id.uuidString]
    }

    func save(_ token: String, for id: UUID) throws {
        var attributes = item(id)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecValueData as String] = Data(token.utf8)
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw BroadcastError.credential }
    }

    func take(for id: UUID) -> String? {
        var query = item(id)
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data, SecItemDelete(item(id) as CFDictionary) == errSecSuccess else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func remove(for id: UUID) { SecItemDelete(item(id) as CFDictionary) }
}

struct BroadcastBridge {
    struct Request: Codable {
        let id: UUID
        let name: String
        let created: Date
        let accountDeviceID: String?

        func accepts(_ state: BroadcastState) -> Bool {
            switch state {
            case .starting, .ended: return true
            case .available, .sharing(_, nil, _): return accountDeviceID != nil
            case .waiting, .sharing(_, .some, _): return accountDeviceID == nil
            }
        }
    }

    private struct Report: Codable {
        let id: UUID
        let state: BroadcastState
        let updated: Date
    }

    let folder: URL
    private let tokens: BroadcastTokenStore?
    private var requestFile: URL { folder.appendingPathComponent("broadcast-request.json") }
    private var reportFile: URL { folder.appendingPathComponent("broadcast-status.json") }
    private var request: Request? { read(requestFile) }
    private var report: Report? { read(reportFile) }

    init(folder: URL, tokens: BroadcastTokenStore? = nil) {
        self.folder = folder
        self.tokens = tokens
    }

    static var shared: Self? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        let group = groupIdentifier(for: id)
        guard let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        return Self(folder: folder, tokens: BroadcastKeychain(group: group))
    }

    static func groupIdentifier(for bundleID: String) -> String {
        let suffix = ".broadcast"
        let appID = bundleID.hasSuffix(suffix) ? String(bundleID.dropLast(suffix.count)) : bundleID
        return "group." + appID
    }

    private func read<T: Decodable>(_ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    func prepare(name: String, account: BroadcastAccount? = nil) throws -> Request {
        if let active = activeRequest() {
            guard active.accountDeviceID == account?.deviceID else { throw BroadcastError.active }
            return active
        }
        let previous = request
        let next = Request(id: UUID(), name: name, created: .now, accountDeviceID: account?.deviceID)
        if let account {
            guard let tokens, !account.deviceID.isEmpty, !account.accessToken.isEmpty else {
                throw BroadcastError.credential
            }
            try tokens.save(account.accessToken, for: next.id)
        }
        do { try JSONEncoder().encode(next).write(to: requestFile, options: .atomic) }
        catch {
            if account != nil { tokens?.remove(for: next.id) }
            throw error
        }
        if let previous, previous.accountDeviceID != nil { tokens?.remove(for: previous.id) }
        try? FileManager.default.removeItem(at: reportFile)
        return next
    }

    func takeAccount(for session: Request) throws -> BroadcastAccount? {
        guard let pending = pending(), pending.id == session.id else { throw BroadcastError.credential }
        guard let deviceID = pending.accountDeviceID else { return nil }
        guard let token = tokens?.take(for: pending.id), !token.isEmpty else { throw BroadcastError.credential }
        return BroadcastAccount(deviceID: deviceID, accessToken: token)
    }

    /// An upload extension can outlive the app. Reattach only to a session
    /// with a recent heartbeat, never to an unconfirmed or expired invitation.
    func activeRequest(at now: Date = .now) -> Request? {
        guard let request, let state = state(for: request, at: now) else { return nil }
        switch state {
        case .starting, .available, .sharing(_, nil, _): return request
        case let .waiting(_, until, _), let .sharing(_, until?, _): return now < until ? request : nil
        case .ended: return nil
        }
    }

    func pending(at now: Date = .now) -> Request? {
        guard let request, (0..<300).contains(now.timeIntervalSince(request.created)),
              report?.id != request.id else { return nil }
        return request
    }

    func isCurrent(_ session: Request) -> Bool { request?.id == session.id }

    @discardableResult
    func cancel(_ session: Request) -> Bool {
        guard isCurrent(session) else { return true }
        // The extension keeps sending while this request exists. Leave its
        // report intact if the app couldn't revoke access.
        do { try FileManager.default.removeItem(at: requestFile) }
        catch { return !isCurrent(session) }
        if session.accountDeviceID != nil { tokens?.remove(for: session.id) }
        try? FileManager.default.removeItem(at: reportFile)
        return true
    }

    func publish(_ state: BroadcastState, for session: Request) -> Bool {
        guard isCurrent(session), session.accepts(state) else { return false }
        let update = Report(id: session.id, state: state, updated: .now)
        do {
            try JSONEncoder().encode(update).write(to: reportFile, options: .atomic)
            return true
        } catch { return false }
    }

    func state(for session: Request, at now: Date = .now) -> BroadcastState? {
        guard let report, report.id == session.id, isCurrent(session), session.accepts(report.state) else { return nil }
        if case .ended = report.state { return report.state }
        guard now.timeIntervalSince(report.updated) < 12 else { return .ended("系统广播已中断") }
        return report.state
    }
}
