// Fixed allowlist of keyboard keys and modifiers for the window manager config.
//
// `HotkeyManager` in the app accepts named presets only so a saved value cannot register an
// arbitrary virtual key code. The window manager keeps that property here: every key name in a
// config file must match one entry in this table, and raw numeric key codes are always rejected.
//
// `WMCore` imports Foundation only, so this file carries the ABI-stable ANSI virtual key codes and
// Carbon modifier bit offsets from HIToolbox/Events.h directly.

import Foundation

/// Shared ASCII scalar helpers used across `WMCore` so parsing and formatting stay independent of
/// system locale (including Turkish `I`/`ı`) and diagnostic text never carries raw control bytes.
enum ASCIIScalar {
    static let tab: Unicode.Scalar = "\t"
    static let lineFeed: Unicode.Scalar = "\n"
    static let carriageReturn: Unicode.Scalar = "\r"
    static let space: Unicode.Scalar = " "
    static let digitZero: UInt32 = 0x30
    static let digitNine: UInt32 = 0x39
    static let upperA: UInt32 = 0x41
    static let upperF: UInt32 = 0x46
    static let upperZ: UInt32 = 0x5A
    static let lowerA: UInt32 = 0x61
    static let lowerF: UInt32 = 0x66
    static let lowerZ: UInt32 = 0x7A
    static let hyphen: UInt32 = 0x2D
    static let underscore: UInt32 = 0x5F
    static let controlBound: UInt32 = 0x20
    static let deleteCode: UInt32 = 0x7F
    static let caseOffset: UInt32 = 0x20

    /// Decimal ASCII digit `0`–`9`.
    static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= digitZero && scalar.value <= digitNine
    }

    /// Hexadecimal ASCII digit `0`–`9`, `A`–`F`, `a`–`f`.
    static func isHexDigit(_ scalar: Unicode.Scalar) -> Bool {
        isDigit(scalar)
            || (scalar.value >= upperA && scalar.value <= upperF)
            || (scalar.value >= lowerA && scalar.value <= lowerF)
    }

    /// Identifier character `[A-Za-z0-9_-]` shared by TOML bare keys and workspace names.
    static func isIdentifier(_ scalar: Unicode.Scalar) -> Bool {
        isDigit(scalar)
            || (scalar.value >= upperA && scalar.value <= upperZ)
            || (scalar.value >= lowerA && scalar.value <= lowerZ)
            || scalar.value == hyphen
            || scalar.value == underscore
    }

    /// True for C0 controls (other than horizontal tab) and DEL.
    static func isDisallowedControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar != tab && (scalar.value < controlBound || scalar.value == deleteCode)
    }

    /// Replaces control scalars (`< 0x20` or `0x7F`) with visible escape text so untrusted config
    /// tokens cannot inject ANSI escapes or forge multiline stderr diagnostics.
    static func sanitizeForDiagnostic(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value < controlBound || $0.value == deleteCode }) else {
            return text
        }
        var output = ""
        output.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case lineFeed: output += "\\n"
            case carriageReturn: output += "\\r"
            case tab: output += "\\t"
            case let code where code.value < controlBound || code.value == deleteCode:
                output += String(format: "\\x%02X", code.value)
            default:
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }
}

/// ASCII-only case folding so key and modifier names parse the same under every locale
/// (including Turkish, where standard lowercasing maps `I` to dotless `ı`).
extension String {
    var asciiLowercased: String {
        var result = UnicodeScalarView()
        result.reserveCapacity(unicodeScalars.count)
        for scalar in unicodeScalars {
            if scalar.value >= ASCIIScalar.upperA, scalar.value <= ASCIIScalar.upperZ,
               let lowered = UnicodeScalar(scalar.value + ASCIIScalar.caseOffset)
            {
                result.append(lowered)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    var asciiCapitalizedFirst: String {
        guard let first = unicodeScalars.first,
              first.value >= ASCIIScalar.lowerA, first.value <= ASCIIScalar.lowerZ,
              let upper = UnicodeScalar(first.value - ASCIIScalar.caseOffset)
        else { return self }
        var result = UnicodeScalarView()
        result.reserveCapacity(unicodeScalars.count)
        result.append(upper)
        result.append(contentsOf: unicodeScalars.dropFirst())
        return String(result)
    }
}

/// Modifier keys allowed in a window manager or launcher global shortcut.
///
/// The raw bit positions match Carbon's `cmdKey`, `shiftKey`, `optionKey` and `controlKey` masks
/// from `HIToolbox/Events.h`, so platform registration needs no second translation table.
public struct KeyModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public static let command = KeyModifiers(rawValue: 1 << 8)
    public static let shift = KeyModifiers(rawValue: 1 << 9)
    public static let option = KeyModifiers(rawValue: 1 << 11)
    public static let control = KeyModifiers(rawValue: 1 << 12)

    /// Modifiers that distinguish a shortcut from normal text typing.
    public static let primary: KeyModifiers = [.command, .option, .control]

    /// Accepted config spellings for each modifier (ASCII lowercase).
    static let byName: [String: KeyModifiers] = [
        "cmd": .command,
        "command": .command,
        "opt": .option,
        "option": .option,
        "alt": .option,
        "ctrl": .control,
        "control": .control,
        "shift": .shift,
    ]

    /// Canonical word order for diagnostics and config output (`Ctrl+Opt+Cmd+Shift`).
    private static let orderedNames: [(flag: KeyModifiers, display: String)] = [
        (.control, "Ctrl"),
        (.option, "Opt"),
        (.command, "Cmd"),
        (.shift, "Shift"),
    ]

    /// Standard macOS menu glyph order (`⌃⌥⇧⌘`) for launcher menus and help text.
    private static let orderedSymbols: [(flag: KeyModifiers, symbol: String)] = [
        (.control, "⌃"),
        (.option, "⌥"),
        (.shift, "⇧"),
        (.command, "⌘"),
    ]

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// Human-readable tokens in canonical order, e.g. `["Ctrl", "Opt"]`.
    var displayParts: [String] {
        Self.orderedNames.compactMap { contains($0.flag) ? $0.display : nil }
    }

    /// Compact macOS menu symbols in Apple HIG order, e.g. `"⌃⌥"`.
    var symbolPrefix: String {
        Self.orderedSymbols.compactMap { contains($0.flag) ? $0.symbol : nil }.joined()
    }
}

/// One allowed physical key from the fixed ANSI virtual key table.
///
/// Because `init` is internal and every value comes from `KeyNames`, no caller outside this table
/// can fabricate an arbitrary key code.
public struct KeyName: Hashable, Sendable {
    /// Canonical config spelling (ASCII lowercase), e.g. `"h"`, `"return"`, `"="`.
    public let canonicalName: String
    /// Carbon virtual key code (`kVK_*` in `HIToolbox/Events.h`).
    public let carbonKeyCode: UInt32
    /// Function keys (`F1`–`F20`) do not produce typed text and may be bound without a primary modifier.
    public let isFunctionKey: Bool

    /// Human-readable label for diagnostics and menus, e.g. `"H"`, `"Return"`, `"="`, `"F1"`.
    public var displayName: String {
        canonicalName.asciiCapitalizedFirst
    }

    init(_ canonicalName: String, code: UInt32, functionKey: Bool = false) {
        self.canonicalName = canonicalName
        carbonKeyCode = code
        isFunctionKey = functionKey
    }
}

/// The complete fixed allowlist of keys accepted in config files and shared with launcher presets.
public enum KeyNames {
    // Shared named keys referenced directly by SweetMX's launcher shortcut presets.
    public static let space = KeyName("space", code: 0x31)
    public static let v = KeyName("v", code: 0x09)
    public static let f1 = KeyName("f1", code: 0x7A, functionKey: true)
    public static let f2 = KeyName("f2", code: 0x78, functionKey: true)

    /// Every allowed canonical key in the fixed ANSI virtual key table (`HIToolbox/Events.h`).
    public static let all: [KeyName] = [
        // Letters (kVK_ANSI_A .. kVK_ANSI_Z)
        KeyName("a", code: 0x00), KeyName("s", code: 0x01), KeyName("d", code: 0x02),
        KeyName("f", code: 0x03), KeyName("h", code: 0x04), KeyName("g", code: 0x05),
        KeyName("z", code: 0x06), KeyName("x", code: 0x07), KeyName("c", code: 0x08),
        v, KeyName("b", code: 0x0B), KeyName("q", code: 0x0C),
        KeyName("w", code: 0x0D), KeyName("e", code: 0x0E), KeyName("r", code: 0x0F),
        KeyName("y", code: 0x10), KeyName("t", code: 0x11), KeyName("o", code: 0x1F),
        KeyName("u", code: 0x20), KeyName("i", code: 0x22), KeyName("p", code: 0x23),
        KeyName("l", code: 0x25), KeyName("j", code: 0x26), KeyName("k", code: 0x28),
        KeyName("n", code: 0x2D), KeyName("m", code: 0x2E),
        // Digits (kVK_ANSI_0 .. kVK_ANSI_9)
        KeyName("1", code: 0x12), KeyName("2", code: 0x13), KeyName("3", code: 0x14),
        KeyName("4", code: 0x15), KeyName("5", code: 0x17), KeyName("6", code: 0x16),
        KeyName("7", code: 0x1A), KeyName("8", code: 0x1C), KeyName("9", code: 0x19),
        KeyName("0", code: 0x1D),
        // Punctuation and symbols
        KeyName("=", code: 0x18), KeyName("-", code: 0x1B), KeyName("]", code: 0x1E),
        KeyName("[", code: 0x21), KeyName("'", code: 0x27), KeyName(";", code: 0x29),
        KeyName("\\", code: 0x2A), KeyName(",", code: 0x2B), KeyName("/", code: 0x2C),
        KeyName(".", code: 0x2F), KeyName("`", code: 0x32),
        // Navigation and editing keys
        KeyName("return", code: 0x24), KeyName("tab", code: 0x30), space,
        KeyName("backspace", code: 0x33), KeyName("escape", code: 0x35),
        KeyName("left", code: 0x7B), KeyName("right", code: 0x7C),
        KeyName("down", code: 0x7D), KeyName("up", code: 0x7E),
        // Function keys (kVK_F1 .. kVK_F20)
        f1, f2,
        KeyName("f3", code: 0x63, functionKey: true), KeyName("f4", code: 0x76, functionKey: true),
        KeyName("f5", code: 0x60, functionKey: true), KeyName("f6", code: 0x61, functionKey: true),
        KeyName("f7", code: 0x62, functionKey: true), KeyName("f8", code: 0x64, functionKey: true),
        KeyName("f9", code: 0x65, functionKey: true), KeyName("f10", code: 0x6D, functionKey: true),
        KeyName("f11", code: 0x67, functionKey: true), KeyName("f12", code: 0x6F, functionKey: true),
        KeyName("f13", code: 0x69, functionKey: true), KeyName("f14", code: 0x6B, functionKey: true),
        KeyName("f15", code: 0x71, functionKey: true), KeyName("f16", code: 0x6A, functionKey: true),
        KeyName("f17", code: 0x40, functionKey: true), KeyName("f18", code: 0x4F, functionKey: true),
        KeyName("f19", code: 0x50, functionKey: true), KeyName("f20", code: 0x5A, functionKey: true),
    ]

    /// Alias-to-canonical-name map so both `"ctrl+opt+="` and `"ctrl+opt+equal"` resolve to the same key.
    private static let aliases: [String: String] = [
        "enter": "return",
        "esc": "escape",
        "delete": "backspace",
        "minus": "-",
        "equal": "=",
        "backslash": "\\",
        "slash": "/",
        "comma": ",",
        "period": ".",
        "semicolon": ";",
        "quote": "'",
        "backtick": "`",
        "grave": "`",
        "leftbracket": "[",
        "rightbracket": "]",
        "leftarrow": "left",
        "rightarrow": "right",
        "uparrow": "up",
        "downarrow": "down",
    ]

    private static let lookup: [String: KeyName] = {
        var map = Dictionary(uniqueKeysWithValues: all.map { ($0.canonicalName, $0) })
        for (alias, canonical) in aliases {
            if let key = map[canonical] {
                map[alias] = key
            }
        }
        return map
    }()

    /// Looks up a single key name (case-insensitive ASCII). Returns nil for any unknown name or raw key code.
    public static func named(_ raw: String) -> KeyName? {
        lookup[raw.asciiLowercased]
    }
}

/// One normalized key combination: a fixed key from `KeyNames` plus zero or more modifiers.
///
/// Equivalent spellings such as `"ctrl+opt+="` and `"Option+Control+Equal"` produce equal values,
/// so duplicate detection and shortcut conflict checks compare semantics rather than raw text.
public struct KeyChord: Hashable, Sendable {
    public let key: KeyName
    public let modifiers: KeyModifiers

    public init(key: KeyName, modifiers: KeyModifiers) {
        self.key = key
        self.modifiers = modifiers
    }

    /// Human-readable label, e.g. `"Ctrl+Opt+H"`, `"Cmd+Space"`.
    public var displayName: String {
        (modifiers.displayParts + [key.displayName]).joined(separator: "+")
    }

    /// Compact macOS menu symbol label, e.g. `"⌘Space"`, `"⌥⌘V"`, `"⌃⌥F1"`.
    public var symbolLabel: String {
        "\(modifiers.symbolPrefix)\(key.displayName)"
    }

    /// Parses a key combination such as `"ctrl+opt+shift+h"` or `"Cmd+Space"`.
    ///
    /// Rejects empty tokens, unknown modifiers, duplicate modifiers, unknown key names, raw numeric
    /// key codes, and non-function keys without at least one of `cmd`, `opt`, or `ctrl`.
    public static func parse(_ raw: String) throws(TextSyntaxError) -> KeyChord {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw TextSyntaxError(message: "empty key combination")
        }
        let parts = trimmed.split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let keyToken = parts.last, !keyToken.isEmpty else {
            throw TextSyntaxError(message: "missing key name in '\(trimmed)'")
        }
        let modifiers = try parseModifiers(parts.dropLast(), in: trimmed)
        let loweredKey = keyToken.asciiLowercased
        if KeyModifiers.byName[loweredKey] != nil {
            throw TextSyntaxError(message: "missing key name in '\(trimmed)'")
        }
        guard let key = KeyNames.named(loweredKey) else {
            throw TextSyntaxError(message: "unknown key name '\(keyToken)'")
        }
        let chord = KeyChord(key: key, modifiers: modifiers)
        if !key.isFunctionKey, modifiers.isDisjoint(with: .primary) {
            throw TextSyntaxError(message: "key binding '\(chord.displayName)' needs at least one of cmd, opt, or ctrl")
        }
        return chord
    }

    private static func parseModifiers(_ tokens: ArraySlice<String>, in raw: String) throws(TextSyntaxError) -> KeyModifiers {
        var modifiers: KeyModifiers = []
        for token in tokens {
            guard !token.isEmpty else {
                throw TextSyntaxError(message: "empty modifier in '\(raw)'")
            }
            guard let flag = KeyModifiers.byName[token.asciiLowercased] else {
                throw TextSyntaxError(message: "unknown modifier '\(token)'")
            }
            guard !modifiers.contains(flag) else {
                throw TextSyntaxError(message: "duplicate modifier '\(token)' in '\(raw)'")
            }
            modifiers.insert(flag)
        }
        return modifiers
    }
}

/// A global shortcut owned by another part of SweetMX (App Search or Clipboard History).
///
/// Shared between `HotkeyManager` (and future custom launcher shortcuts) and the window manager
/// config validator so both enforce one conflict rule.
public struct ReservedShortcut: Equatable, Sendable {
    public let chord: KeyChord
    public let owner: String

    /// Default SweetMX launcher shortcuts when no custom preset overrides them.
    public static let defaults: [ReservedShortcut] = [
        ReservedShortcut(chord: KeyChord(key: KeyNames.space, modifiers: .command), owner: "App Search"),
        ReservedShortcut(chord: KeyChord(key: KeyNames.space, modifiers: .option), owner: "Clipboard History"),
    ]

    public init(chord: KeyChord, owner: String) {
        self.chord = chord
        self.owner = owner
    }
}
