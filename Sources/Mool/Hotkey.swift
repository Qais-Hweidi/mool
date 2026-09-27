import AppKit
import Carbon.HIToolbox

/// Global hotkey via Carbon. Still works on macOS 26 and needs **no**
/// Accessibility permission, unlike NSEvent.addGlobalMonitorForEvents.
@MainActor
final class Hotkey {

    /// Carbon fires its handler on the main thread; the box just carries the
    /// closure across the C boundary.
    private final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let lock = NSLock()
        private var actions: [UInt32: @Sendable () -> Void] = [:]

        func set(_ id: UInt32, _ action: @escaping @Sendable () -> Void) {
            lock.withLock { actions[id] = action }
        }
        func remove(_ id: UInt32) { lock.withLock { actions[id] = nil } }
        func fire(_ id: UInt32) {
            let action = lock.withLock { actions[id] }
            action?()
        }
    }

    private static let signature: OSType = 0x4D4F4F4C  // 'MOOL'
    private static var nextID: UInt32 = 1
    private static var handlerInstalled = false

    // Touched from deinit, which is nonisolated. Only ever written in init.
    nonisolated(unsafe) private var ref: EventHotKeyRef?
    private let id: UInt32

    /// ⌥⌘R by default.
    static let defaultKeyCode = UInt32(kVK_ANSI_R)
    static let defaultModifiers = UInt32(optionKey | cmdKey)

    init?(keyCode: UInt32 = Hotkey.defaultKeyCode,
          modifiers: UInt32 = Hotkey.defaultModifiers,
          action: @escaping @Sendable () -> Void) {
        Hotkey.installHandlerIfNeeded()
        id = Hotkey.nextID
        Hotkey.nextID += 1
        Registry.shared.set(id, action)

        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Hotkey.signature, id: id)
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            Registry.shared.remove(id)
            return nil
        }
        self.ref = ref
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        Registry.shared.remove(id)
    }

    private static func installHandlerIfNeeded() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hkID = EventHotKeyID()
            let err = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                        EventParamType(typeEventHotKeyID), nil,
                                        MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            guard err == noErr, hkID.signature == Hotkey.signature else { return err }
            Registry.shared.fire(hkID.id)
            return noErr
        }, 1, &spec, nil, nil)
    }

    static var displayName: String { "⌥⌘R" }
}
