import AppKit
import Carbon

@main
@MainActor
struct HotkeyTests {
    static func main() {
        _ = NSApplication.shared
        let suite = "SteedDesk.HotkeyTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = QuickConnectHotkeys(defaults: defaults)
        let modifiers: NSEvent.ModifierFlags = [.control, .option, .command]
        precondition((0..<6).allSatisfy { keys.label(for: $0) == nil })

        func record(_ slot: Int, _ code: Int, _ flags: NSEvent.ModifierFlags = [], _ text: String = "",
                    on target: QuickConnectHotkeys? = nil) {
            let target = target ?? keys
            target.beginRecording(slot)
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                        timestamp: 0, windowNumber: 0, context: nil,
                                        characters: text, charactersIgnoringModifiers: text,
                                        isARepeat: false, keyCode: UInt16(code))!
            target.capture(event)
        }

        record(5, kVK_ANSI_6, [], "6")
        precondition(keys.issue != nil && keys.label(for: 5) == nil, "Plain typing must not trigger a connection")
        record(5, kVK_ANSI_6, modifiers, "6")
        precondition(keys.label(for: 5) == "⌃⌥⌘6")
        record(0, kVK_F4, [.function])
        precondition(keys.label(for: 0) == "F4")
        record(0, kVK_ANSI_6, modifiers.union(.capsLock), "6")
        precondition(keys.issue != nil && keys.label(for: 0) == "F4", "A duplicate must preserve the old shortcut")
        record(0, kVK_Escape)
        precondition(keys.recording == nil && keys.label(for: 0) == "F4")
        record(0, kVK_Delete)
        precondition(keys.label(for: 0) == nil)

        let restored = QuickConnectHotkeys(defaults: defaults)
        precondition(restored.label(for: 5) == "⌃⌥⌘6" && restored.label(for: 0) == nil)
        var triggered: [Int] = []
        restored.onTrigger = { triggered.append($0) }
        restored.setEnabled(true)
        precondition(restored.issue == nil, "Could not register the test hotkey")
        var occupied: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_7), UInt32(controlKey | optionKey | cmdKey),
                                         EventHotKeyID(signature: 0x54455354, id: 1), GetApplicationEventTarget(),
                                         OptionBits(kEventHotKeyExclusive), &occupied)
        precondition(status == noErr)
        record(5, kVK_ANSI_7, modifiers, "7", on: restored)
        precondition(restored.issue != nil && restored.label(for: 5) == "⌃⌥⌘6",
                     "A system registration conflict must leave the previous shortcut active")
        UnregisterEventHotKey(occupied)
        sendHotkey(5)
        precondition(triggered == [5])
        restored.beginRecording(1)
        sendHotkey(5)
        precondition(triggered == [5] && restored.issue != nil, "Recording must not open the viewer")
        restored.setEnabled(false)
        sendHotkey(5)
        precondition(triggered == [5], "Logged-out hotkeys must be inactive")
        restored.setEnabled(true)
        record(5, kVK_ANSI_7, modifiers, "7", on: restored)
        precondition(restored.issue == nil && restored.label(for: 5) == "⌃⌥⌘7")
        sendHotkey(5)
        precondition(triggered == [5, 5])
        restored.clear(5)
        sendHotkey(5)
        precondition(triggered == [5, 5], "Cleared slots must ignore stale events")
        precondition(QuickConnectHotkeys(defaults: defaults).label(for: 5) == nil)
        print("Hotkey tests passed")
    }

    // Dispatch through this process's Carbon handler without injecting a system-wide keystroke.
    private static func sendHotkey(_ slot: Int) {
        var event: EventRef?
        let status = CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed),
                                 GetCurrentEventTime(), 0, &event)
        precondition(status == noErr)
        defer { ReleaseEvent(event) }
        var key = EventHotKeyID(signature: QuickConnectHotkeys.signature, id: UInt32(slot))
        precondition(SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       MemoryLayout<EventHotKeyID>.size, &key) == noErr)
        SendEventToEventTarget(event, GetApplicationEventTarget())
    }
}
