// Global hotkey registration for the window manager via Carbon's RegisterEventHotKey.
//
// Uses RegisterEventHotKey exclusively under its own OSType signature, separate from SweetMX's
// HotkeyManager. Installs no CGEventTap or global key monitor, so unbound keystrokes never reach
// SweetMX. Swaps binding tables transactionally on reload and unregisters every key immediately
// when the window manager stops.

import Carbon.HIToolbox
import Foundation
import OSLog
import WMCore

/// Owns all Carbon global hotkey registrations for the window manager on the main actor.
///
/// Carbon Event Manager APIs are main-thread-only, so this type opts into `@MainActor` explicitly
/// inside the non-main-actor `WMPlatform` target.
@MainActor
public final class KeyRegistry {
    /// Failure returned when Carbon refuses to install the handler or register a bound shortcut.
    public enum RegistrationFailure: Error, Equatable, Sendable {
        case handlerInstallFailed(OSStatus)
        case hotkeyUnavailable(chord: KeyChord, status: OSStatus)

        public var description: String {
            switch self {
            case let .handlerInstallFailed(status):
                return "cannot install window manager shortcut handler (OSStatus \(status))"
            case let .hotkeyUnavailable(chord, status):
                if status == OSStatus(eventHotKeyExistsErr) {
                    return "shortcut '\(chord.displayName)' is already registered by another app"
                }
                return "cannot register shortcut '\(chord.displayName)' (OSStatus \(status))"
            }
        }
    }

    private struct Registration {
        let id: UInt32
        let reference: EventHotKeyRef
        var action: BindingAction
    }

    /// Distinct from `HotkeyManager` (`'ABOX'`), so both handlers coexist on the app event target
    /// and pass non-matching events through via `eventNotHandledErr`.
    private static let signature: OSType = 0x5357_4D4B
    private static let logCategory = "wm-keys"

    /// Called synchronously on the main actor when a registered window manager shortcut is pressed.
    public var onAction: ((KeyChord, BindingAction) -> Void)?

    /// The binding table currently registered with Carbon.
    public private(set) var activeTable: BindingTable = .empty

    private let logger: Logger
    private var eventHandler: EventHandlerRef?
    private var registrations: [KeyChord: Registration] = [:]
    private var chordByID: [UInt32: KeyChord] = [:]
    private var nextID: UInt32 = 1

    public init(logSubsystem: String) {
        logger = Logger(subsystem: logSubsystem, category: Self.logCategory)
    }

    isolated deinit {
        stop()
    }

    /// Atomically replaces the active shortcut set with `table`.
    ///
    /// Newly added chords are registered before any existing chord is removed. If Carbon rejects
    /// any new chord, every newly created registration is rolled back and the previously active
    /// table stays registered unchanged.
    public func apply(_ table: BindingTable) throws(RegistrationFailure) {
        if table.isEmpty {
            stop()
            return
        }
        try installHandlerIfNeeded()

        let added = try registerNewChords(in: table)
        removeObsoleteChords(notIn: table)
        commit(table: table, added: added)
        logger.info("Window manager shortcuts applied: count=\(table.count, privacy: .public)")
    }

    /// Unregisters every active window manager shortcut and removes the Carbon event handler so
    /// all previously bound keys pass straight through to other applications again.
    public func stop() {
        for registration in registrations.values {
            let status = UnregisterEventHotKey(registration.reference)
            if status != noErr {
                logger.error("Failed to unregister window manager shortcut: id=\(registration.id, privacy: .public) status=\(status, privacy: .public)")
            }
        }
        registrations.removeAll()
        chordByID.removeAll()
        activeTable = .empty
        removeHandlerIfInstalled()
    }

    // MARK: - Transactional Registration

    private func registerNewChords(in table: BindingTable) throws(RegistrationFailure) -> [(KeyChord, Registration)] {
        var added: [(KeyChord, Registration)] = []
        var reservedIDs = Set(chordByID.keys)

        for binding in table.entries where registrations[binding.chord] == nil {
            let id = allocateID(avoiding: reservedIDs)
            var reference: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
            let status = RegisterEventHotKey(
                binding.chord.key.carbonKeyCode,
                Self.carbonModifiers(binding.chord.modifiers),
                hotKeyID,
                GetApplicationEventTarget(),
                OptionBits(kEventHotKeyExclusive),
                &reference
            )
            guard status == noErr, let reference else {
                rollback(added)
                if registrations.isEmpty {
                    removeHandlerIfInstalled()
                }
                logger.error("Shortcut registration failed: chord=\(binding.chord.displayName, privacy: .public) status=\(status, privacy: .public)")
                throw .hotkeyUnavailable(chord: binding.chord, status: status)
            }
            reservedIDs.insert(id)
            added.append((binding.chord, Registration(id: id, reference: reference, action: binding.action)))
        }
        return added
    }

    private func rollback(_ added: [(KeyChord, Registration)]) {
        for (_, registration) in added {
            _ = UnregisterEventHotKey(registration.reference)
        }
    }

    private func removeObsoleteChords(notIn table: BindingTable) {
        let wanted = Set(table.entries.map(\.chord))
        let obsolete = registrations.keys.filter { !wanted.contains($0) }
        for chord in obsolete {
            guard let old = registrations.removeValue(forKey: chord) else { continue }
            chordByID.removeValue(forKey: old.id)
            let status = UnregisterEventHotKey(old.reference)
            if status != noErr {
                logger.error("Failed to unregister obsolete shortcut: chord=\(chord.displayName, privacy: .public) status=\(status, privacy: .public)")
            }
        }
    }

    private func commit(table: BindingTable, added: [(KeyChord, Registration)]) {
        for (chord, registration) in added {
            registrations[chord] = registration
            chordByID[registration.id] = chord
        }
        for binding in table.entries {
            registrations[binding.chord]?.action = binding.action
        }
        activeTable = table
    }

    private func allocateID(avoiding used: Set<UInt32>) -> UInt32 {
        while nextID == 0 || used.contains(nextID) {
            nextID &+= 1
        }
        let allocated = nextID
        nextID &+= 1
        return allocated
    }

    // MARK: - Carbon Event Handler

    private func installHandlerIfNeeded() throws(RegistrationFailure) {
        if eventHandler != nil {
            return
        }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, info in
                guard let event, let info else { return OSStatus(eventNotHandledErr) }
                let registry = Unmanaged<KeyRegistry>.fromOpaque(info).takeUnretainedValue()
                return MainActor.assumeIsolated { registry.handle(event) }
            },
            1,
            &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandler
        )
        guard status == noErr else {
            logger.error("Cannot install window manager shortcut handler: status=\(status, privacy: .public)")
            throw .handlerInstallFailed(status)
        }
    }

    private func removeHandlerIfInstalled() {
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func handle(_ event: EventRef) -> OSStatus {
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
        guard status == noErr,
              hotKeyID.signature == Self.signature,
              let chord = chordByID[hotKeyID.id],
              let registration = registrations[chord]
        else {
            return OSStatus(eventNotHandledErr)
        }
        let action = registration.action
        onAction?(chord, action)
        return noErr
    }

    private static func carbonModifiers(_ modifiers: KeyModifiers) -> UInt32 {
        var mask: UInt32 = 0
        if modifiers.contains(.command) {
            mask |= UInt32(cmdKey)
        }
        if modifiers.contains(.shift) {
            mask |= UInt32(shiftKey)
        }
        if modifiers.contains(.option) {
            mask |= UInt32(optionKey)
        }
        if modifiers.contains(.control) {
            mask |= UInt32(controlKey)
        }
        return mask
    }
}
