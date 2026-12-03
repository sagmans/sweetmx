// Shared ASCII scalar helpers and diagnostic sanitization for `WMCore`.
//
// Parsing and formatting stay independent of the system locale (including Turkish `I`/`ı`), and
// untrusted config tokens cannot inject ANSI/C1 control sequences, Unicode line breaks, or
// oversized text into stderr, logs, or menu tooltips.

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
    static let controlBound: UInt32 = 0x20
    static let deleteCode: UInt32 = 0x7F
    static let c1Start: UInt32 = 0x80
    static let c1End: UInt32 = 0x9F
    static let lineSeparator: UInt32 = 0x2028
    static let paragraphSeparator: UInt32 = 0x2029
    static let caseOffset: UInt32 = 0x20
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
