// Global Carbon hotkey registration, preset persistence, and cross-subsystem conflict sharing.
//
// Coordinates reserved launcher chords with the window manager through `WMCore.KeyChord` so neither
// feature can silently claim a shortcut already active in the other.

import AppKit
import Carbon.HIToolbox
import OSLog
import WMCore

/// Launcher surfaces bound to independent global shortcuts.
enum HotkeyMode: String, CaseIterable {
    case application
    case clipboard
    case scratchpad
    case worldClock

    /// Preferred first-run shortcut when no saved preference exists.
    var defaultPreset: HotkeyPreset {
        switch self {
        case .application: .commandSpace
        case .clipboard: .optionSpace
        case .scratchpad: .commandOptionPeriod
        case .worldClock: .commandOptionComma
        }
    }

    /// Distinct backup tried only on startup when the preferred chord is unavailable (for example,
    /// `Command-Space` claimed by Spotlight).
    var fallbackPreset: HotkeyPreset {
        switch self {
        case .application: .commandF1
        case .clipboard: .commandF2
        case .scratchpad: .commandF3
        case .worldClock: .commandF4
        }
    }

    /// User-facing name surfaced in window manager conflict messages and spoken shortcut help.
    var displayName: String {
        switch self {
        case .application: "App Search"
        case .clipboard: "Clipboard History"
        case .scratchpad: "Quick Scratchpad"
        case .worldClock: "World Clock"
        }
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
    case commandOptionPeriod
    case commandPeriod
    case commandShiftPeriod
    case controlOptionPeriod
    case commandOptionComma
    case controlOptionComma
    case optionN
    case commandF1
    case commandF2
    case commandF3
    case commandF4
    case controlOptionF1
    case controlOptionF2
    case controlOptionF3
    case controlOptionF4

    /// Shared `WMCore.KeyChord` representation so launcher shortcuts and window manager bindings
    /// enforce the exact same conflict rule and menu symbol formatting.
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
        case .commandOptionPeriod: KeyChord(key: KeyNames.period, modifiers: [.command, .option])
        case .commandPeriod: KeyChord(key: KeyNames.period, modifiers: .command)
        case .commandShiftPeriod: KeyChord(key: KeyNames.period, modifiers: [.command, .shift])
        case .controlOptionPeriod: KeyChord(key: KeyNames.period, modifiers: [.control, .option])
        case .commandOptionComma: KeyChord(key: KeyNames.comma, modifiers: [.command, .option])
        case .controlOptionComma: KeyChord(key: KeyNames.comma, modifiers: [.control, .option])
        case .optionN: KeyChord(key: KeyNames.n, modifiers: .option)
        case .commandF1: KeyChord(key: KeyNames.f1, modifiers: .command)
        case .commandF2: KeyChord(key: KeyNames.f2, modifiers: .command)
        case .commandF3: KeyChord(key: KeyNames.f3, modifiers: .command)
        case .commandF4: KeyChord(key: KeyNames.f4, modifiers: .command)
        case .controlOptionF1: KeyChord(key: KeyNames.f1, modifiers: [.control, .option])
        case .controlOptionF2: KeyChord(key: KeyNames.f2, modifiers: [.control, .option])
        case .controlOptionF3: KeyChord(key: KeyNames.f3, modifiers: [.control, .option])
        case .controlOptionF4: KeyChord(key: KeyNames.f4, modifiers: [.control, .option])
        }
    }
}

/// Registers and tracks Carbon global hotkeys for launcher modes, preserving the active binding
/// whenever a replacement conflicts or fails OS registration.
final class HotkeyManager {
    /// Typed result of choosing a launcher shortcut so conflict ownership is evaluated once.
    enum ChooseResult: Equatable {
        case chosen
        /// Claimed by another in-app owner returned from `externalConflict`, carrying its label.
        case conflict(String)
        /// Rejected by duplicate in-manager use, missing event handler, or Carbon registration error.
        case unavailable
    }

    /// Pairs the Carbon dispatch ID (`EventHotKeyID.id`) with the opaque ref needed for unregistration.
    private struct Registration {
        let id: UInt32
        let preset: HotkeyPreset
        let reference: EventHotKeyRef
    }

    /// Four-char OSType `'SWMX'` kept distinct from `WMPlatform.KeyRegistry` (`'SWMK'`) so both
    /// Carbon handlers coexist on `GetApplicationEventTarget()` without misrouting hotkey events.
    private static let signature: OSType = 0x5357_4D58
    /// UserDefaults key prefix grouping global shortcut preset choices.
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

    /// Falls back to `defaultPreset` if unset or unrecognized.
    func preferredPreset(for mode: HotkeyMode) -> HotkeyPreset {
        preferences.string(forKey: Self.preferenceKey(for: mode)).flatMap(HotkeyPreset.init(rawValue:)) ?? mode.defaultPreset
    }

    func activePreset(for mode: HotkeyMode) -> HotkeyPreset? {
        active[mode]?.preset
    }

    /// Shortcuts currently reserved by App Search, Clipboard History, Quick Scratchpad, and World Clock
    /// so the window manager config loader rejects any colliding binding with the exact owner name.
    func reservedShortcuts() -> [ReservedShortcut] {
        HotkeyMode.allCases.map { mode in
            let preset = activePreset(for: mode) ?? preferredPreset(for: mode)
            return ReservedShortcut(chord: preset.keyChord, owner: mode.displayName)
        }
    }

    /// Tries each mode's fallback only when no working chord is active.
    func start() {
        guard installHandler() else { return }
        for mode in HotkeyMode.allCases {
            let preferred = preferredPreset(for: mode)
            if register(preferred, for: mode) != .chosen, active[mode] == nil, preferred != mode.fallbackPreset {
                _ = register(mode.fallbackPreset, for: mode)
            }
        }
    }

    /// Persists `preset` only after OS registration succeeds so a failed attempt never overwrites a working choice.
    func choose(_ preset: HotkeyPreset, for mode: HotkeyMode) -> ChooseResult {
        guard installHandler() else { return .unavailable }
        let result = register(preset, for: mode)
        if result == .chosen {
            preferences.set(preset.rawValue, forKey: Self.preferenceKey(for: mode))
        }
        return result
    }

    /// Unregisters hotkeys before removing the event handler so teardown cannot leave live callbacks.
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

    private func register(_ preset: HotkeyPreset, for mode: HotkeyMode) -> ChooseResult {
        let previous = active[mode]
        if previous?.preset == preset {
            return .chosen
        }
        guard !active.values.contains(where: { $0.preset == preset }) else { return .unavailable }
        let chord = preset.keyChord
        if let owner = externalConflict?(chord) {
            logger.notice("Global shortcut conflicts with \(owner, privacy: .public) for \(mode.rawValue, privacy: .public)")
            return .conflict(owner)
        }

        // Register the replacement first so a conflict leaves the working chord in place.
        // Wrapping increment avoids trapping on UInt32 overflow during long-lived sessions.
        let id = nextID
        nextID &+= 1
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            chord.key.carbonKeyCode,
            chord.modifiers.rawValue,
            EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(),
            // Exclusive prevents silently sharing a chord with another registrant.
            OptionBits(kEventHotKeyExclusive),
            &reference
        )
        guard status == noErr, let reference else {
            logger.notice("Global shortcut unavailable for \(mode.rawValue, privacy: .public): \(status, privacy: .public)")
            return .unavailable
        }
        if let previous, UnregisterEventHotKey(previous.reference) != noErr {
            // Roll back the replacement so two chords never stay active for the same mode.
            UnregisterEventHotKey(reference)
            logger.error("Could not replace global shortcut for \(mode.rawValue, privacy: .public)")
            return .unavailable
        }
        active[mode] = Registration(id: id, preset: preset, reference: reference)
        return .chosen
    }

    static func preferenceKey(for mode: HotkeyMode) -> String {
        preferencePrefix + mode.rawValue
    }

    private func installHandler() -> Bool {
        if eventHandler != nil {
            return true
        }

        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        // `passUnretained` is safe because `isolated deinit` calls `stop()` to remove this handler first.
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

    /// Filters on `signature` so hotkey events owned by other Carbon handlers on the app target pass through.
    private func handle(_ event: EventRef) -> OSStatus {
        var id = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
        guard status == noErr, id.signature == Self.signature,
              let mode = active.first(where: { $0.value.id == id.id })?.key else { return OSStatus(eventNotHandledErr) }
        callback(mode)
        return noErr
    }
}
