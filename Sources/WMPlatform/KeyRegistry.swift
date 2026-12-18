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
        /// Carbon refused the app-level hotkey handler, leaving no shortcuts registered.
        case handlerInstallFailed(OSStatus)
        /// Carbon rejected one chord (typically already claimed); previously active bindings stay intact.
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
    }

    /// Tags structured unregister failure logs so stop, rollback, and reload removals stay distinct.
    private enum UnregisterOperation: String {
        case stop
        case rollback
        case removeObsolete = "remove-obsolete"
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

    /// `isolated deinit` unregisters Carbon handles safely on the main actor if released before `stop()`.
    isolated deinit {
        stop()
    }

    /// Atomically replaces the active shortcut set with `table`.
    ///
    /// Newly added chords are registered before any existing chord is removed. If Carbon rejects
    /// any new chord, every newly created registration is rolled back and the previously active
    /// table stays registered unchanged.
    public func apply(_ table: BindingTable) throws(RegistrationFailure) {
        if table.keyEntries.isEmpty {
            // Unregister the Carbon event handler too rather than leaving an idle listener installed.
            stop()
            return
        }
        try installHandlerIfNeeded()

        let added = try registerNewChords(in: table)
        removeObsoleteChords(notIn: table)
        for (chord, registration) in added {
            registrations[chord] = registration
            chordByID[registration.id] = chord
        }
        activeTable = table
        logger.info("Window manager shortcuts applied: count=\(table.keyEntries.count, privacy: .public)")
    }

    /// Unregisters every active window manager shortcut and removes the Carbon event handler so
    /// all previously bound keys pass straight through to other applications again.
    public func stop() {
        for (chord, registration) in registrations {
            unregister(registration.reference, chord: chord, operation: .stop)
        }
        registrations.removeAll()
        chordByID.removeAll()
        activeTable = .empty
        removeHandlerIfInstalled()
    }

    // MARK: - Transactional Registration

    private func registerNewChords(in table: BindingTable) throws(RegistrationFailure) -> [(KeyChord, Registration)] {
        var added: [(KeyChord, Registration)] = []

        for binding in table.keyEntries where registrations[binding.chord] == nil {
            let id = allocateID()
            var reference: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
            // `KeyModifiers.rawValue` matches Carbon modifier masks from `HIToolbox/Events.h`.
            // `kEventHotKeyExclusive` keeps bound chords from double-firing in other handlers.
            let status = RegisterEventHotKey(
                binding.chord.key.carbonKeyCode,
                binding.chord.modifiers.rawValue,
                hotKeyID,
                GetApplicationEventTarget(),
                OptionBits(kEventHotKeyExclusive),
                &reference
            )
            guard status == noErr, let reference else {
                for (addedChord, registration) in added {
                    unregister(registration.reference, chord: addedChord, operation: .rollback)
                }
                // Tear down the handler only when no prior table remains active.
                if registrations.isEmpty {
                    removeHandlerIfInstalled()
                }
                logger.error("Shortcut registration failed: chord=\(binding.chord.displayName, privacy: .public) status=\(status, privacy: .public)")
                throw .hotkeyUnavailable(chord: binding.chord, status: status)
            }
            added.append((binding.chord, Registration(id: id, reference: reference)))
        }
        return added
    }

    private func removeObsoleteChords(notIn table: BindingTable) {
        let obsolete = registrations.keys.filter { table.action(for: $0) == nil }
        for chord in obsolete {
            guard let old = registrations.removeValue(forKey: chord) else { continue }
            chordByID.removeValue(forKey: old.id)
            unregister(old.reference, chord: chord, operation: .removeObsolete)
        }
    }

    private func unregister(_ reference: EventHotKeyRef, chord: KeyChord, operation: UnregisterOperation) {
        let status = UnregisterEventHotKey(reference)
        if status != noErr {
            logger.error("Failed to unregister shortcut: operation=\(operation.rawValue, privacy: .public) chord=\(chord.displayName, privacy: .public) status=\(status, privacy: .public)")
        }
    }

    /// Monotonically advances past `0` and any live ID; within one batch of <= 512 chords, strictly
    /// advancing `UInt32` values cannot collide with one another.
    private func allocateID() -> UInt32 {
        while nextID == 0 || chordByID[nextID] != nil {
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
              let action = activeTable.action(for: chord)
        else {
            // Return unhandled so `HotkeyManager` or other Carbon listeners still receive the event.
            return OSStatus(eventNotHandledErr)
        }
        onAction?(chord, action)
        return noErr
    }
}
