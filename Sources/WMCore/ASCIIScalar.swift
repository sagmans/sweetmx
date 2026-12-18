// Shared ASCII scalar helpers, locale-independent case folding, text syntax errors, and ASCII
// session/app identity validation for `WMCore`.
//
// Parsing and formatting stay independent of the system locale (including Turkish `I`/`ı`), and
// untrusted config or snapshot tokens cannot inject ANSI/C1 control sequences, Unicode line
// breaks, or oversized text into stderr, logs, menu tooltips, or persisted match keys.

import Foundation

/// ASCII scalar classifiers, bounds, and diagnostic sanitization shared across `WMCore`.
enum ASCIIScalar {
    static let tab: Unicode.Scalar = "\t"
    static let lineFeed: Unicode.Scalar = "\n"
    static let carriageReturn: Unicode.Scalar = "\r"
    static let space: Unicode.Scalar = " "
    static let hyphen: Unicode.Scalar = "-"
    static let underscore: Unicode.Scalar = "_"
    static let period: Unicode.Scalar = "."

    static let digitZero: UInt32 = 0x30
    static let digitNine: UInt32 = 0x39
    static let upperA: UInt32 = 0x41
    static let upperF: UInt32 = 0x46
    static let upperZ: UInt32 = 0x5A
    static let lowerA: UInt32 = 0x61
    static let lowerF: UInt32 = 0x66
    static let lowerZ: UInt32 = 0x7A
    // C0 bound, DEL, C1 range, and Unicode line/paragraph breaks escaped so untrusted tokens
    // cannot forge multiline logs or inject terminal escape sequences.
    static let controlBound: UInt32 = 0x20
    static let deleteCode: UInt32 = 0x7F
    static let c1Start: UInt32 = 0x80
    static let c1End: UInt32 = 0x9F
    static let lineSeparator: UInt32 = 0x2028
    static let paragraphSeparator: UInt32 = 0x2029
    /// Offset between ASCII uppercase (`'A'...'Z'`) and lowercase (`'a'...'z'`).
    static let caseOffset: UInt32 = 0x20
    /// Caps diagnostic length so hostile config values cannot bloat stderr, logs, or menu tooltips.
    static let maxDiagnosticScalars = 512

    /// Decimal ASCII digit `0`–`9`.
    static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= digitZero && scalar.value <= digitNine
    }

    /// ASCII alphanumeric `[A-Za-z0-9]`.
    static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        isDigit(scalar)
            || (scalar.value >= upperA && scalar.value <= upperZ)
            || (scalar.value >= lowerA && scalar.value <= lowerZ)
    }

    /// Hexadecimal ASCII digit `0`–`9`, `A`–`F`, `a`–`f`.
    static func isHexDigit(_ scalar: Unicode.Scalar) -> Bool {
        isDigit(scalar)
            || (scalar.value >= upperA && scalar.value <= upperF)
            || (scalar.value >= lowerA && scalar.value <= lowerF)
    }

    /// Identifier character `[A-Za-z0-9_-]` shared by TOML bare keys and workspace names.
    static func isIdentifier(_ scalar: Unicode.Scalar) -> Bool {
        isAlphanumeric(scalar) || scalar == hyphen || scalar == underscore
    }

    /// True for C0 controls (other than horizontal tab) and DEL.
    static func isDisallowedControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar != tab && isC0OrDelete(scalar)
    }

    /// Escapes C0/C1 controls, DEL, and Unicode line/paragraph separators and caps diagnostic
    /// length so untrusted config text cannot forge multiline output, inject terminal escapes,
    /// or inflate tooltips and logs.
    static func sanitizeForDiagnostic(_ text: String) -> String {
        let scalars = text.unicodeScalars
        let needsEscape = scalars.contains(where: isDiagnosticControl)
        if !needsEscape, scalars.count <= maxDiagnosticScalars {
            return text
        }
        var output = ""
        output.reserveCapacity(min(scalars.count, maxDiagnosticScalars))
        var emitted = 0
        for scalar in scalars {
            if emitted >= maxDiagnosticScalars {
                output += "..."
                break
            }
            if isDiagnosticControl(scalar) {
                output += escapeDiagnosticScalar(scalar)
            } else {
                output.unicodeScalars.append(scalar)
            }
            emitted += 1
        }
        return output
    }

    private static func isC0OrDelete(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < controlBound || scalar.value == deleteCode
    }

    private static func isDiagnosticControl(_ scalar: Unicode.Scalar) -> Bool {
        isC0OrDelete(scalar)
            || (scalar.value >= c1Start && scalar.value <= c1End)
            || scalar.value == lineSeparator
            || scalar.value == paragraphSeparator
    }

    /// Formats common whitespace controls readably while hex-escaping all other control scalars so
    /// diagnostics remain single-line and safe for terminals and tooltips.
    private static func escapeDiagnosticScalar(_ scalar: Unicode.Scalar) -> String {
        switch scalar {
        case lineFeed: "\\n"
        case carriageReturn: "\\r"
        case tab: "\\t"
        default:
            if scalar.value <= c1End {
                String(format: "\\x%02X", scalar.value)
            } else {
                String(format: "\\u{%04X}", scalar.value)
            }
        }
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

    /// Uppercases only an initial ASCII letter so key labels capitalize uniformly across locales
    /// without altering punctuation or non-ASCII text.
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

/// A bad word. The message says what was wanted, so the error names the fix; the caller adds
/// where the text came from.
public struct TextSyntaxError: Error, Equatable, Sendable {
    public let message: String

    public init(message: String) {
        self.message = message
    }
}

/// Validation helpers shared between `WMCore` snapshot decoding and `WMPlatform` POSIX storage.
public enum SessionValidation {
    public enum Limit {
        /// Maximum UTF-8 byte length of XNU `kern.bootsessionuuid`.
        public static let maxBootSessionIDBytes = 64
        /// Maximum UTF-8 byte length of a macOS bundle identifier.
        public static let maxBundleIDBytes = 255
    }

    /// Validates an XNU boot session UUID (`kern.bootsessionuuid`): non-empty ASCII alphanumerics
    /// and hyphens only, bounded to `Limit.maxBootSessionIDBytes`.
    public static func isValidBootSessionID(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= Limit.maxBootSessionIDBytes
            && value.unicodeScalars.allSatisfy { scalar in
                ASCIIScalar.isAlphanumeric(scalar) || scalar == ASCIIScalar.hyphen
            }
    }

    /// Validates an observed macOS bundle identifier: non-empty ASCII `[A-Za-z0-9._-]` within
    /// `Limit.maxBundleIDBytes`, rejecting whitespace, slashes, and control characters so untrusted
    /// files or apps can never inject arbitrary text into persisted match keys.
    public static func isValidBundleIdentifier(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= Limit.maxBundleIDBytes
            && value.unicodeScalars.allSatisfy { scalar in
                ASCIIScalar.isIdentifier(scalar) || scalar == ASCIIScalar.period
            }
    }
}

/// Normalized application identity used to recognize sibling windows of the same app without
/// storing bundle tables or process IDs inside `WMState`.
///
/// Valid bundle identifiers (per `SessionValidation.isValidBundleIdentifier`) fold ASCII
/// case-insensitively to match macOS LaunchServices and `AppRuleTable`, so multi-process instances
/// of one app share an identity. Absent or malformed bundle identifiers fail closed to `processID`
/// so unrelated bundleless processes never collide and untrusted strings cannot forge keys.
public struct AppIdentity: Hashable, Sendable {
    /// Separate cases guarantee a malformed or numeric bundle string can never collide with a PID.
    private enum Key: Hashable, Sendable {
        case bundle(String)
        case process(Int32)
    }

    private let key: Key

    /// Uses a validated, ASCII-lowercased bundle ID when available, failing closed to `processID`.
    public init(bundleIdentifier: String?, processID: Int32) {
        if let bundleIdentifier, SessionValidation.isValidBundleIdentifier(bundleIdentifier) {
            key = .bundle(bundleIdentifier.asciiLowercased)
        } else {
            key = .process(processID)
        }
    }
}
