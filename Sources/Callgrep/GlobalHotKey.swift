import AppKit
import Carbon.HIToolbox

/// System-wide keyboard shortcuts using Carbon's RegisterEventHotKey.
/// Works without Accessibility permission. Note: since macOS 15, shortcuts whose
/// only modifiers are Option or Option+Shift are refused, so presets avoid those.
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var actions: [UInt32: () -> Void] = [:]
    private var handlerRef: EventHandlerRef?

    private init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return status }
            HotKeyCenter.shared.fire(hotKeyID.id)
            return noErr
        }, 1, &spec, nil, &handlerRef)
    }

    /// Returns false if macOS refused the shortcut (e.g. another app owns it).
    @discardableResult
    func register(id: UInt32, shortcut: Shortcut, action: @escaping () -> Void) -> Bool {
        unregister(id: id)
        guard let keyCode = shortcut.keyCode, let modifiers = shortcut.carbonModifiers else { return true }
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4352_4543), id: id) // 'CREC'
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            NSLog("Callgrep: could not register shortcut %@ (status %d)", shortcut.display, status)
            return false
        }
        refs[id] = ref
        actions[id] = action
        return true
    }

    func unregister(id: UInt32) {
        if let ref = refs.removeValue(forKey: id) {
            UnregisterEventHotKey(ref)
        }
        actions[id] = nil
    }

    fileprivate func fire(_ id: UInt32) {
        guard let action = actions[id] else { return }
        DispatchQueue.main.async(execute: action)
    }
}

/// A shortcut picked in Settings: a modifier preset plus one key.
struct Shortcut: Equatable {
    enum Modifiers: String, CaseIterable, Identifiable {
        case off
        case controlOptionCommand = "ctrl-opt-cmd"
        case controlShift = "ctrl-shift"
        case controlOption = "ctrl-opt"
        case commandShift = "cmd-shift"
        case controlCommand = "ctrl-cmd"

        var id: String { rawValue }

        var symbols: String {
            switch self {
            case .off: return "Off"
            case .controlOptionCommand: return "⌃⌥⌘"
            case .controlShift: return "⌃⇧"
            case .controlOption: return "⌃⌥"
            case .commandShift: return "⌘⇧"
            case .controlCommand: return "⌃⌘"
            }
        }

        var carbon: UInt32? {
            switch self {
            case .off: return nil
            case .controlOptionCommand: return UInt32(controlKey | optionKey | cmdKey)
            case .controlShift: return UInt32(controlKey | shiftKey)
            case .controlOption: return UInt32(controlKey | optionKey)
            case .commandShift: return UInt32(cmdKey | shiftKey)
            case .controlCommand: return UInt32(controlKey | cmdKey)
            }
        }
    }

    var modifiers: Modifiers
    var key: String // "A"..."Z", "0"..."9"

    var keyCode: UInt32? { Shortcut.keyCodes[key.uppercased()].map(UInt32.init) }
    var carbonModifiers: UInt32? { modifiers.carbon }
    var display: String { modifiers == .off ? "Off" : modifiers.symbols + key.uppercased() }

    static let keys: [String] = (65...90).map { String(UnicodeScalar($0)!) } + (0...9).map(String.init)

    private static let keyCodes: [String: Int] = [
        "A": kVK_ANSI_A, "B": kVK_ANSI_B, "C": kVK_ANSI_C, "D": kVK_ANSI_D, "E": kVK_ANSI_E,
        "F": kVK_ANSI_F, "G": kVK_ANSI_G, "H": kVK_ANSI_H, "I": kVK_ANSI_I, "J": kVK_ANSI_J,
        "K": kVK_ANSI_K, "L": kVK_ANSI_L, "M": kVK_ANSI_M, "N": kVK_ANSI_N, "O": kVK_ANSI_O,
        "P": kVK_ANSI_P, "Q": kVK_ANSI_Q, "R": kVK_ANSI_R, "S": kVK_ANSI_S, "T": kVK_ANSI_T,
        "U": kVK_ANSI_U, "V": kVK_ANSI_V, "W": kVK_ANSI_W, "X": kVK_ANSI_X, "Y": kVK_ANSI_Y,
        "Z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
    ]
}
