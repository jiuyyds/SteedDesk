import Combine
import Foundation

/// Owned by the app, independently of the pairing page and its presentation.
@MainActor
final class ScreenSharingSession: ObservableObject, Identifiable {
    @Published private(set) var state: BroadcastState?
    private var stopCapture: (() -> Bool)?
    private let name: String
    let accountDeviceID: String?
    #if os(iOS) && canImport(ScreenCaptureKit) && compiler(>=6.4)
    private var account: BroadcastAccount?
    #endif

    init(name: String, account: BroadcastAccount? = nil, bridge: BroadcastBridge? = .shared) {
        self.name = name
        accountDeviceID = account?.deviceID
        #if os(iOS) && canImport(ScreenCaptureKit) && compiler(>=6.4)
        if #available(iOS 27, *) {
            self.account = account
            return
        }
        #endif
        guard let bridge else {
            state = .ended("无法与广播扩展通信，请检查 App Group 签名配置")
            return
        }
        do { observe(bridge, try bridge.prepare(name: name, account: account)) }
        catch { state = .ended(error.localizedDescription) }
    }

    static func restored(bridge: BroadcastBridge? = .shared) -> ScreenSharingSession? {
        guard let bridge, let request = bridge.activeRequest() else { return nil }
        return ScreenSharingSession(bridge: bridge, request: request)
    }

    private init(bridge: BroadcastBridge, request: BroadcastBridge.Request) {
        name = request.name
        accountDeviceID = request.accountDeviceID
        observe(bridge, request)
    }

    private func observe(_ bridge: BroadcastBridge, _ request: BroadcastBridge.Request) {
        state = bridge.state(for: request)
        let observer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 300_000_000) } catch { return }
                guard let self else { return }
                if let report = bridge.state(for: request) {
                    if report != state { state = report }
                    if case .ended = report { stop(); return }
                } else if !bridge.isCurrent(request) || Date().timeIntervalSince(request.created) >= 300 {
                    state = .ended("共享邀请已过期，请重新发起")
                    stop()
                    return
                }
            }
        }
        stopCapture = {
            guard bridge.cancel(request) else { return false }
            observer.cancel()
            return true
        }
    }

    #if os(iOS) && canImport(ScreenCaptureKit) && compiler(>=6.4)
    @available(iOS 27, *)
    func presentPicker() {
        guard stopCapture == nil, state == nil else { return }
        let capture = ScreenCapture(name: name, account: account)
        capture.onChange = { [weak self] report in
            self?.state = report
            switch report {
            case nil, .ended: self?.stop()
            default: break
            }
        }
        stopCapture = {
            capture.stop()
            return true
        }
        capture.present()
    }
    #endif

    @discardableResult
    func stop() -> Bool {
        guard stopCapture?() != false else { return false }
        stopCapture = nil
        return true
    }
}

#if os(iOS) && canImport(ScreenCaptureKit) && compiler(>=6.4)
import ScreenCaptureKit
import VideoToolbox

/// iOS 27+ owns the capture in the app. No network listener is created until
/// the system picker has supplied a filter and capture has actually started.
@available(iOS 27.0, *)
@MainActor
private final class ScreenCapture: NSObject, SCContentSharingPickerObserver, SCStreamDelegate, SCStreamOutput {
    private let host = BroadcastHost()
    private let picker = SCContentSharingPicker.shared
    private let name: String
    private let account: BroadcastAccount?
    private var stream: SCStream?
    private var active = false
    var onChange: ((BroadcastState?) -> Void)?

    init(name: String, account: BroadcastAccount?) {
        self.name = name
        self.account = account
    }

    func present() {
        guard picker.isAvailable else {
            onChange?(.ended("当前设备无法共享屏幕，请检查屏幕录制限制"))
            return
        }
        active = true
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    func stop() {
        guard active else { return }
        active = false
        picker.remove(self)
        picker.isActive = false
        host.onChange = nil
        host.stop()
        if let stream {
            self.stream = nil
            stream.stopCapture { _ in }
        }
    }

    private func finish(_ state: BroadcastState?) {
        guard active else { return }
        stop()
        onChange?(state)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            if self.stream == nil { self.finish(nil) }
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in self.finish(.ended(error.localizedDescription)) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                         for stream: SCStream?) {
        Task { @MainActor [self] in
            guard self.active, self.stream == nil, stream == nil else { return }
            let config = SCStreamConfiguration()
            config.capturesAudio = false
            let capture = SCStream(filter: filter, configuration: config, delegate: self)
            self.stream = capture
            self.onChange?(.starting)
            do {
                try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
                try await capture.startCapture()
                guard self.active, self.stream === capture else {
                    try? await capture.stopCapture()
                    return
                }
                self.host.onChange = { [weak self] state in
                    if case .ended = state { self?.finish(state) }
                    else { self?.onChange?(state) }
                }
                self.host.start(name: self.name, account: self.account)
            } catch {
                self.finish(.ended(error.localizedDescription))
            }
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.stream === stream else { return }
            let reason = error as NSError
            self.stream = nil
            if reason.domain == SCStreamErrorDomain, reason.code == SCStreamError.Code.userStopped.rawValue {
                self.finish(.ended("已停止屏幕共享"))
            } else {
                self.finish(.ended("屏幕共享中断（\(reason.code)）\n\(reason.localizedDescription)"))
            }
        }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]]
        let status = (attachments?.first?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:))
        let raw = (attachments?.first?[.videoOrientation] as? NSNumber)?.uint32Value ?? 1
        let orientation = CGImagePropertyOrientation(rawValue: raw) ?? .up
        MainActor.assumeIsolated {
            guard self.stream === stream else { return }
            switch status {
            case .idle: return
            case .blank, .suspended: host.pause(true)
            case .stopped:
                host.pause(true)
                if !stream.isCapturing { finish(.ended("系统已停止屏幕共享")) }
            case .complete, .started, nil:
                host.pause(false)
                host.push(sampleBuffer, orientation: orientation)
            @unknown default: break
            }
        }
    }
}
#endif
