import AppKit
import Carbon.HIToolbox
import OSLog
import WMCore

enum HotkeyMode: String, CaseIterable {
    case application
    case clipboard

    var defaultPreset: HotkeyPreset {
        self == .application ? .commandSpace : .optionSpace
    }

    var fallbackPreset: HotkeyPreset {
        self == .application ? .commandF1 : .commandF2
    }

    var displayName: String {
        self == .application ? "App Search" : "Clipboard History"
    }
}

/// Use named choices so restoring preferences cannot register an arbitrary key code.
enum HotkeyPreset: String, CaseIterable {
    case commandSpace
    case commandOptionV
    case optionSpace
    case controlSpace
    case commandShiftSpace
    case optionShiftSpace
    case controlOptionSpace
    case controlShiftSpace
    case commandF1
    case commandF2
    case controlOptionF1
    case controlOptionF2

    /// Shared `WMCore.KeyChord` representation so launcher shortcuts and window manager bindings
    /// enforce the exact same conflict rule.
    var keyChord: KeyChord {
        switch self {
        case .commandSpace: KeyChord(key: KeyNames.space, modifiers: .command)
        case .commandOptionV: KeyChord(key: KeyNames.v, modifiers: [.command, .option])
        case .optionSpace: KeyChord(key: KeyNames.space, modifiers: .option)
        case .controlSpace: KeyChord(key: KeyNames.space, modifiers: .control)
        case .commandShiftSpace: KeyChord(key: KeyNames.space, modifiers: [.command, .shift])
        case .optionShiftSpace: KeyChord(key: KeyNames.space, modifiers: [.option, .shift])
        case .controlOptionSpace: KeyChord(key: KeyNames.space, modifiers: [.control, .option])
        case .controlShiftSpace: KeyChord(key: KeyNames.space, modifiers: [.control, .shift])
        case .commandF1: KeyChord(key: KeyNames.f1, modifiers: .command)
        case .commandF2: KeyChord(key: KeyNames.f2, modifiers: .command)
        case .controlOptionF1: KeyChord(key: KeyNames.f1, modifiers: [.control, .option])
        case .controlOptionF2: KeyChord(key: KeyNames.f2, modifiers: [.control, .option])
        }
    }

    var label: String {
        switch self {
        case .commandSpace: "⌘Space"
        case .commandOptionV: "⌥⌘V"
        case .optionSpace: "⌥Space"
        case .controlSpace: "⌃Space"
        case .commandShiftSpace: "⇧⌘Space"
        case .optionShiftSpace: "⌥⇧Space"
        case .controlOptionSpace: "⌃⌥Space"
        case .controlShiftSpace: "⌃⇧Space"
        case .commandF1: "⌘F1"
        case .commandF2: "⌘F2"
        case .controlOptionF1: "⌃⌥F1"
        case .controlOptionF2: "⌃⌥F2"
        }
    }

    var chord: (label: String, key: UInt32, modifiers: UInt32) {
        let normalized = keyChord
        return (label, normalized.key.carbonKeyCode, normalized.modifiers.rawValue)
    }
}

final class HotkeyManager {
    private struct Registration {
        let id: UInt32
        let preset: HotkeyPreset
        let reference: EventHotKeyRef
    }

    private static let signature: OSType = 0x4142_4F58
    private static let preferencePrefix = "GlobalShortcut."
    private let callback: (HotkeyMode) -> Void
    private let preferences: UserDefaults
    /// Optional conflict check owned by another subsystem (such as the window manager); returns a
    /// human-readable owner description when `chord` is already claimed.
    var externalConflict: ((KeyChord) -> String?)?
    private var eventHandler: EventHandlerRef?
    private var active: [HotkeyMode: Registration] = [:]
    private var nextID: UInt32 = 1
    private let logger = Logger(subsystem: LogSubsystem.name, category: "hotkey")

    init(preferences: UserDefaults = .standard, callback: @escaping (HotkeyMode) -> Void) {
        self.preferences = preferences
        self.callback = callback
    }

    /// Isolated so teardown can unregister hot keys, which are only touched on the main actor.
    isolated deinit {
        stop()
    }

    func preferredPreset(for mode: HotkeyMode) -> HotkeyPreset {
        preferences.string(forKey: preferenceKey(for: mode)).flatMap(HotkeyPreset.init(rawValue:)) ?? mode.defaultPreset
    }

    func activePreset(for mode: HotkeyMode) -> HotkeyPreset? {
        active[mode]?.preset
    }

    /// Shortcuts currently reserved by App Search and Clipboard History so the window manager config
    /// loader rejects any colliding binding with the exact owner name.
    func reservedShortcuts() -> [ReservedShortcut] {
        HotkeyMode.allCases.map { mode in
            let preset = activePreset(for: mode) ?? preferredPreset(for: mode)
            return ReservedShortcut(chord: preset.keyChord, owner: mode.displayName)
        }
    }

    func start() {
        guard installHandler() else { return }
        for mode in HotkeyMode.allCases {
            let preferred = preferredPreset(for: mode)
            if !register(preferred, for: mode), active[mode] == nil, preferred != mode.fallbackPreset {
                _ = register(mode.fallbackPreset, for: mode)
            }
        }
    }

    func choose(_ preset: HotkeyPreset, for mode: HotkeyMode) -> Bool {
        guard installHandler(), register(preset, for: mode) else { return false }
        preferences.set(preset.rawValue, forKey: preferenceKey(for: mode))
        return true
    }

    func stop() {
        for registration in active.values {
            UnregisterEventHotKey(registration.reference)
        }
        active.removeAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func register(_ preset: HotkeyPreset, for mode: HotkeyMode) -> Bool {
        let previous = active[mode]
        if previous?.preset == preset {
            return true
        }
        guard !active.values.contains(where: { $0.preset == preset }) else { return false }
        if let conflict = externalConflict?(preset.keyChord) {
            logger.notice("Global shortcut conflicts with \(conflict, privacy: .public) for \(mode.rawValue, privacy: .public)")
            return false
        }

        // Register the replacement first so a conflict leaves the working chord in place.
        let chord = preset.chord
        let id = nextID
        nextID &+= 1
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(chord.key, chord.modifiers, EventHotKeyID(signature: Self.signature, id: id), GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &reference)
        guard status == noErr, let reference else {
            logger.notice("Global shortcut unavailable for \(mode.rawValue, privacy: .public): \(status, privacy: .public)")
            return false
        }
        if let previous, UnregisterEventHotKey(previous.reference) != noErr {
            UnregisterEventHotKey(reference)
            logger.error("Could not replace global shortcut for \(mode.rawValue, privacy: .public)")
            return false
        }
        active[mode] = Registration(id: id, preset: preset, reference: reference)
        return true
    }

    private func preferenceKey(for mode: HotkeyMode) -> String {
        Self.preferencePrefix + mode.rawValue
    }

    private func installHandler() -> Bool {
        if eventHandler != nil {
            return true
        }

        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, info in
            guard let event, let info else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(info).takeUnretainedValue()
            return manager.handle(event)
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        guard status == noErr else {
            logger.error("Cannot install global shortcut handler: \(status, privacy: .public)")
            return false
        }
        return true
    }

    private func handle(_ event: EventRef) -> OSStatus {
        var id = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
        guard status == noErr, id.signature == Self.signature,
              let mode = active.first(where: { $0.value.id == id.id })?.key else { return OSStatus(eventNotHandledErr) }
        callback(mode)
        return noErr
    }
}
