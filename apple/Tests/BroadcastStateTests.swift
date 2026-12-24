import Foundation

@main
struct BroadcastStateTests {
    @MainActor static func main() async throws {
        let group = "group.com.hanson.steeddesk"
        precondition(BroadcastBridge.groupIdentifier(for: "com.hanson.steeddesk") == group)
        precondition(BroadcastBridge.groupIdentifier(for: "com.hanson.steeddesk.broadcast") == group)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bridge = BroadcastBridge(folder: folder)
        let now = Date()
        precondition(bridge.pending() == nil)
        let old = try bridge.prepare(name: "测试 iPhone")
        precondition(bridge.pending()?.id == old.id)
        precondition(ScreenSharingSession.restored(bridge: bridge) == nil, "A pending picker cannot start sharing")
        precondition(bridge.pending(at: now.addingTimeInterval(301)) == nil)
        let current = try bridge.prepare(name: "测试 iPad")
        bridge.cancel(old)
        precondition(bridge.pending()?.id == current.id)
        precondition(!bridge.isCurrent(old))
        precondition(!bridge.publish(.starting, for: old))
        let expiry = now.addingTimeInterval(600)
        let waiting = BroadcastState.waiting(code: "BNJ782", until: expiry, lanOnly: false)
        precondition(!bridge.publish(.available(lanOnly: false), for: current))
        precondition(bridge.publish(waiting, for: current))
        precondition(bridge.pending() == nil, "a second capture must not reuse the same request")
        precondition(bridge.state(for: current) == waiting)
        precondition(bridge.state(for: old) == nil)
        // The system may recreate the app while the upload extension keeps running.
        let reopened = BroadcastBridge(folder: folder)
        let invitation = try reopened.prepare(name: "测试 iPad")
        precondition(invitation.id == current.id, "Reopening the app revoked a waiting invitation")
        precondition(reopened.state(for: invitation) == waiting)
        precondition(reopened.pending() == nil)
        guard let session = ScreenSharingSession.restored(bridge: reopened) else {
            preconditionFailure("Lost access to the running extension")
        }
        precondition(session.state == waiting)
        let live = BroadcastState.sharing(viewer: "iPad", until: expiry, lan: false)
        precondition(bridge.publish(live, for: current))
        for _ in 0..<100 where session.state != live { try await Task.sleep(for: .milliseconds(20)) }
        precondition(session.state == live, "The app must observe a viewer joining in the background")
        precondition(bridge.state(for: current) == live)
        let sharing = try reopened.prepare(name: "测试 iPad")
        precondition(sharing.id == current.id && reopened.state(for: sharing) == live)
        precondition(reopened.pending() == nil)
        precondition(bridge.state(for: current, at: now.addingTimeInterval(20)) == .ended("系统广播已中断"))
        precondition(reopened.activeRequest(at: now.addingTimeInterval(20)) == nil)
        // A failed stop must keep the live report and leave the user able to retry.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        precondition(!session.stop())
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        precondition(bridge.state(for: current) == live)
        precondition(session.stop())
        precondition(!bridge.isCurrent(current))
        precondition(!bridge.publish(waiting, for: current))
        precondition(bridge.state(for: current) == nil)
        let ended = try bridge.prepare(name: "iPhone")
        precondition(bridge.publish(.ended("已停止"), for: ended))
        precondition(ScreenSharingSession.restored(bridge: bridge) == nil)
        let next = try reopened.prepare(name: "iPhone")
        precondition(next.id != ended.id && reopened.pending()?.id == next.id)
        precondition(bridge.publish(.sharing(viewer: "iPhone", until: now, lan: true), for: next))
        precondition(ScreenSharingSession.restored(bridge: reopened) == nil)
        session.stop()
        precondition(bridge.isCurrent(next), "A late stop must not affect a new session")
        let fresh = ScreenSharingSession(name: "iPhone", bridge: bridge)
        guard let request = bridge.pending() else { preconditionFailure("Missing invitation") }
        precondition(bridge.publish(.starting, for: request))
        for _ in 0..<100 where fresh.state != .starting { try await Task.sleep(for: .milliseconds(20)) }
        precondition(fresh.state == .starting)
        let finished = BroadcastState.ended("系统已停止屏幕共享")
        precondition(bridge.publish(finished, for: request))
        for _ in 0..<100 where fresh.state != finished { try await Task.sleep(for: .milliseconds(20)) }
        precondition(fresh.state == finished && !bridge.isCurrent(request))
        try checkAccountSharing(in: folder)
        print("Broadcast state tests passed")
    }

    @MainActor private static func checkAccountSharing(in folder: URL) throws {
        let tokens = MemoryTokens()
        let app = BroadcastBridge(folder: folder, tokens: tokens)
        let upload = BroadcastBridge(folder: folder, tokens: tokens)
        let account = BroadcastAccount(deviceID: "iphone-1", accessToken: "one-use-access-token")
        let session = ScreenSharingSession(name: "iPhone", account: account, bridge: app)
        guard let request = upload.pending() else { preconditionFailure("Missing account request") }
        precondition(session.accountDeviceID == account.deviceID && request.accountDeviceID == account.deviceID)
        precondition(ScreenSharingSession.restored(bridge: app) == nil)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        for file in files {
            let data = try Data(contentsOf: file)
            precondition(data.range(of: Data(account.accessToken.utf8)) == nil)
        }
        let received = try upload.takeAccount(for: request)
        precondition(received?.deviceID == account.deviceID && received?.accessToken == account.accessToken)
        precondition(tokens.items.isEmpty)
        do {
            _ = try upload.takeAccount(for: request)
            preconditionFailure("A missing account token must never fall back to temporary pairing")
        } catch {}
        let unexpected = BroadcastState.waiting(code: "ABC234", until: .distantFuture, lanOnly: false)
        precondition(!upload.publish(unexpected, for: request), "An account share must never show a pairing code")
        precondition(upload.publish(.available(lanOnly: false), for: request))
        do {
            _ = try app.prepare(name: "iPhone")
            preconditionFailure("Cannot open a running account share as temporary assistance")
        } catch {}
        guard let restored = ScreenSharingSession.restored(bridge: app) else {
            preconditionFailure("Lost a waiting account share")
        }
        precondition(restored.accountDeviceID == account.deviceID && restored.state == .available(lanOnly: false))
        let live = BroadcastState.sharing(viewer: "Mac", until: nil, lan: true)
        precondition(upload.publish(live, for: request))
        precondition(ScreenSharingSession.restored(bridge: app)?.state == live)
        precondition(app.activeRequest(at: Date().addingTimeInterval(20)) == nil)
        precondition(restored.stop())

        let pending = try app.prepare(name: "iPhone", account: account)
        let temporary = try app.prepare(name: "iPhone")
        precondition(tokens.items.isEmpty && temporary.accountDeviceID == nil)
        let guest = try upload.takeAccount(for: temporary)
        precondition(guest == nil)
        let next = try app.prepare(name: "iPhone", account: account)
        precondition(app.cancel(pending) && tokens.items[next.id] == account.accessToken)
        precondition(app.cancel(next) && tokens.items.isEmpty)
        precondition(session.stop())
    }

    private final class MemoryTokens: BroadcastTokenStore {
        var items = [UUID: String]()
        func save(_ token: String, for id: UUID) throws { items[id] = token }
        func take(for id: UUID) -> String? { items.removeValue(forKey: id) }
        func remove(for id: UUID) { items[id] = nil }
    }
}
