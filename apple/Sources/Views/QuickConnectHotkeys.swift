#if os(macOS)
import Carbon
import SwiftUI

@MainActor
final class QuickConnectHotkeys: ObservableObject {
    static let signature: OSType = 0x5351444B // SQDK
    static let slots = 0..<6
    private static let storageKey = "quickConnectHotkeys"

    private struct Shortcut: Codable {
        let code: UInt16
        let modifiers: UInt32
        let label: String

        private static let functions: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        private static let special: [UInt16: String] = [
            36: "↩", 48: "⇥", 49: "空格", 51: "⌫", 76: "⌤", 115: "↖", 116: "⇞",
            117: "⌦", 119: "↘", 121: "⇟", 123: "←", 124: "→", 125: "↓", 126: "↑"
        ]

        init?(_ event: NSEvent) {
            code = event.keyCode
            var mask: UInt32 = 0
            var prefix = ""
            for (flag, carbon, symbol): (NSEvent.ModifierFlags, Int, String) in [
                (.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
                (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
            ] where event.modifierFlags.contains(flag) {
                mask |= UInt32(carbon)
                prefix += symbol
            }
            modifiers = mask
            if let index = Self.functions.firstIndex(of: code) {
                label = prefix + "F\(index + 1)"
                return
            }
            guard mask != 0 else { return nil }
            if let key = Self.special[code] {
                label = prefix + key
            } else {
                guard let key = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers,
                      key.count == 1, key.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
                label = prefix + key.uppercased()
            }
        }
    }

    @Published private var shortcuts: [Int: Shortcut]
    @Published private(set) var recording: Int?
    @Published private(set) var issue: String?
    var onTrigger: ((Int) -> Void)?

    private let defaults: UserDefaults
    private var enabled = false
    private var handler: EventHandlerRef?
    private var registered: [Int: EventHotKeyRef] = [:]
    private var monitor: Any?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        shortcuts = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([Int: Shortcut].self, from: $0) } ?? [:]
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        for ref in registered.values { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }

    func label(for slot: Int) -> String? { shortcuts[slot]?.label }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        cancelRecording()
        issue = nil
        if enabled {
            for slot in Self.slots {
                if let key = shortcuts[slot] { register(key, at: slot) }
            }
        } else {
            for ref in registered.values { UnregisterEventHotKey(ref) }
            registered.removeAll()
        }
    }

    func beginRecording(_ slot: Int) {
        guard Self.slots.contains(slot) else { return }
        cancelRecording()
        recording = slot
        issue = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if !event.isARepeat { self.capture(event) }
            return nil
        }
    }

    func cancelRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
    }

    func capture(_ event: NSEvent) {
        guard let slot = recording else { return }
        cancelRecording()
        if event.keyCode == kVK_Escape { return }
        if (event.keyCode == kVK_Delete || event.keyCode == kVK_ForwardDelete),
           event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty {
            return clear(slot)
        }
        guard let key = Shortcut(event) else {
            issue = "请使用带修饰键的组合键，或单独使用 F1 至 F12。"
            return
        }
        if let duplicate = shortcuts.first(where: {
            $0.key != slot && $0.value.code == key.code && $0.value.modifiers == key.modifiers
        }) {
            issue = "该快捷键已绑定到设备 #\(duplicate.key + 1)。"
            return
        }
        guard !enabled || register(key, at: slot) else { return }
        shortcuts[slot] = key
        save()
    }

    func clear(_ slot: Int) {
        cancelRecording()
        issue = nil
        if let ref = registered.removeValue(forKey: slot) { UnregisterEventHotKey(ref) }
        shortcuts[slot] = nil
        save()
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(shortcuts), forKey: Self.storageKey)
    }

    @discardableResult
    private func register(_ key: Shortcut, at slot: Int) -> Bool {
        if handler == nil { installHandler() }
        guard handler != nil else {
            issue = "无法启用全局快捷键。"
            return false
        }
        if registered[slot] != nil, shortcuts[slot]?.code == key.code,
           shortcuts[slot]?.modifiers == key.modifiers { return true }

        // Keep the previous shortcut registered until macOS accepts the replacement.
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: UInt32(slot))
        let status = RegisterEventHotKey(UInt32(key.code), key.modifiers, id, GetApplicationEventTarget(),
                                         OptionBits(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else {
            issue = "设备 #\(slot + 1) 的 \(key.label) 已被占用或不可用，请更换快捷键。"
            return false
        }
        if let old = registered.updateValue(ref, forKey: slot) { UnregisterEventHotKey(old) }
        return true
    }

    private func installHandler() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard status == noErr, key.signature == QuickConnectHotkeys.signature else {
                return OSStatus(eventNotHandledErr)
            }
            return MainActor.assumeIsolated {
                let keys = Unmanaged<QuickConnectHotkeys>.fromOpaque(context).takeUnretainedValue()
                let slot = Int(key.id)
                guard keys.registered[slot] != nil else { return OSStatus(eventNotHandledErr) }
                if let recording = keys.recording {
                    keys.cancelRecording()
                    if recording != slot { keys.issue = "该快捷键已绑定到设备 #\(slot + 1)。" }
                } else {
                    keys.onTrigger?(slot)
                }
                return noErr
            }
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
}

struct QuickConnectSettings: View {
    @ObservedObject var hotkeys: QuickConnectHotkeys
    let devices: [Device]

    var body: some View {
        Section {
            ForEach(QuickConnectHotkeys.slots, id: \.self) { slot in
                let recording = hotkeys.recording == slot
                let label = hotkeys.label(for: slot)
                HStack(spacing: 10) {
                    Text("#\(slot + 1)").monospacedDigit().foregroundStyle(.secondary)
                    if devices.indices.contains(slot) {
                        Text(devices[slot].deviceName).lineLimit(1)
                    } else {
                        Text("暂无设备").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        if recording { hotkeys.cancelRecording() }
                        else { hotkeys.beginRecording(slot) }
                    } label: {
                        Text(recording ? "请按组合键…" : label ?? "录制快捷键")
                            .frame(minWidth: 86)
                    }
                    .accessibilityLabel("设备 #\(slot + 1) 的快捷键")
                    .accessibilityValue(recording ? "正在录制" : label ?? "未设置")
                    Button { hotkeys.clear(slot) } label: {
                        Label("清除设备 #\(slot + 1) 的快捷键", systemImage: "xmark.circle.fill")
                    }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .foregroundStyle(.secondary).disabled(label == nil)
                    .help("清除快捷键")
                }
            }
            if let issue = hotkeys.issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        } header: {
            Text("快速连接快捷键")
        } footer: {
            Text(hotkeys.recording == nil
                 ? "快捷键跟随设备列表的位置。登录后，SteedDesk 在后台也能响应。"
                 : "按下组合键或 F1 至 F12。按 Esc 取消，按 Delete 清除。")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            hotkeys.cancelRecording()
        }
        .onDisappear { hotkeys.cancelRecording() }
    }
}
#endif
