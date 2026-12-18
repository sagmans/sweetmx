// Shared TOML AST, diagnostic error, line cursor, and strict scalar lexers for `WMCore`.
//
// Separated from `TOMLReader.swift` so config validators (`AppRules`, `Bindings`, `Config`) can
// depend on `ConfigError` and `TOMLDocument` directly while structural grammar and scalar lexing
// remain cohesive and well-bounded.

import Foundation

/// A structured config error carrying the 1-based source line when the fault came from a file line.
public struct ConfigError: Error, Equatable, Sendable {
    public let line: Int?
    public let message: String

    public init(line: Int? = nil, message: String) {
        self.line = line
        // Sanitize at construction so every error leaving `WMCore` is safe for logs and tooltips.
        self.message = ASCIIScalar.sanitizeForDiagnostic(message)
    }

    /// Formats the error with its file name, keeping a space after `:` when no line number exists.
    public func formatted(file: String) -> String {
        if let line {
            return "\(file):\(line): \(message)"
        }
        return "\(file): \(message)"
    }
}

/// Ordered, line-annotated representation of a parsed TOML document.
///
/// Entries are kept in source order instead of collapsed into a dictionary so semantic validation
/// can report both line numbers for exact and normalized duplicates deterministically.
struct TOMLDocument: Sendable {
    /// Supported value kinds only; dates, inline tables, and nested arrays fail closed at parse time.
    enum Value: Sendable {
        case string(String)
        case integer(Int)
        case float(Double)
        case bool(Bool)
        case array([Value])

        var kindDescription: String {
            switch self {
            case .string: "a string"
            case .integer: "an integer"
            case .float: "a number"
            case .bool: "a boolean"
            case .array: "an array"
            }
        }
    }

    struct Entry: Sendable {
        let key: String
        let value: Value
        let line: Int
    }

    struct Section: Sendable {
        let name: String
        let line: Int
        let isArrayTable: Bool
        var entries: [Entry]
    }

    /// Entries written before the first `[section]` header, kept separate from named sections.
    let rootEntries: [Entry]
    let sections: [Section]
}

/// Hard resource ceilings shared between the TOML structural reader and scalar lexers to reject
/// oversized or hostile configs before unbounded allocation.
enum TOMLLimit {
    /// Config files are a few kilobytes; this blocks accidentally loading a huge file.
    static let fileBytes = 256 * 1024
    // Per-construct caps bound worst-case memory and parse work even within a 256 KiB file.
    static let lines = 10000
    static let entries = 2048
    static let arrayTables = 256
    static let arrayElements = 64
    static let stringBytes = 1024
}

/// ASCII syntax scalars and escape widths shared by `TOMLLineCursor`, `TOMLScalarLexer`, and
/// `TOMLReader` so grammar punctuation lives in one place.
enum TOMLScalar {
    static let hash: Unicode.Scalar = "#"
    static let openBracket: Unicode.Scalar = "["
    static let closeBracket: Unicode.Scalar = "]"
    static let openBrace: Unicode.Scalar = "{"
    static let equals: Unicode.Scalar = "="
    static let dot: Unicode.Scalar = "."
    static let comma: Unicode.Scalar = ","
    static let doubleQuote: Unicode.Scalar = "\""
    static let singleQuote: Unicode.Scalar = "'"
    static let backslash: Unicode.Scalar = "\\"
    static let plus: Unicode.Scalar = "+"
    static let zero: Unicode.Scalar = "0"
    static let lowerExponent: Unicode.Scalar = "e"
    static let upperExponent: Unicode.Scalar = "E"
    static let shortUnicodeDigits = 4
    static let longUnicodeDigits = 8
    static let hexRadix = 16
    static let tripleQuoteCount = 3
}

/// Single-line Unicode scalar cursor with exact 1-based line diagnostics for the TOML parser.
struct TOMLLineCursor {
    let scalars: ArraySlice<Unicode.Scalar>
    let line: Int
    var position: Int

    init(scalars: ArraySlice<Unicode.Scalar>, line: Int) {
        self.scalars = scalars
        self.line = line
        position = scalars.startIndex
    }

    var isAtEnd: Bool {
        position >= scalars.endIndex
    }

    var peek: Unicode.Scalar? {
        isAtEnd ? nil : scalars[position]
    }

    /// Unconsumed trailing text on this line, used for syntax diagnostics.
    var remaining: String {
        String(String.UnicodeScalarView(scalars[position ..< scalars.endIndex]))
    }

    mutating func advance() {
        position += 1
    }

    mutating func skipWhitespace() {
        while let scalar = peek, scalar == ASCIIScalar.space || scalar == ASCIIScalar.tab {
            advance()
        }
    }

    /// Checks for a repeated delimiter (such as triple quotes) without advancing or going out of bounds.
    func hasPrefix(_ scalar: Unicode.Scalar, count: Int) -> Bool {
        guard position + count <= scalars.endIndex else { return false }
        return (0 ..< count).allSatisfy { scalars[position + $0] == scalar }
    }

    func slice(from start: Int) -> String {
        String(String.UnicodeScalarView(scalars[start ..< position]))
    }

    func error(_ message: String) -> ConfigError {
        ConfigError(line: line, message: message)
    }

    /// Rejects unconsumed trailing tokens on a line while permitting optional `#` comments.
    mutating func expectEndOfLine() throws(ConfigError) {
        skipWhitespace()
        guard isAtEnd || peek == TOMLScalar.hash else {
            throw error("unexpected trailing text '\(remaining)'")
        }
    }
}

/// Strict TOML 1.0 scalar lexers for single-line basic/literal strings, booleans, integers, and
/// finite floating-point values.
enum TOMLScalarLexer {
    /// Rejects non-finite TOML floats (`inf`, `nan`) because config gaps and coordinates must be finite.
    private static let nonFiniteTokens: Set<String> = ["inf", "+inf", "-inf", "nan", "+nan", "-nan"]

    // MARK: - Strings

    /// Parses a double-quoted single-line string, counting decoded UTF-8 bytes so `\u`/`\U` escapes
    /// cannot bypass `TOMLLimit.stringBytes`.
    static func parseBasicString(_ cursor: inout TOMLLineCursor) throws(ConfigError) -> String {
        if cursor.hasPrefix(TOMLScalar.doubleQuote, count: TOMLScalar.tripleQuoteCount) {
            throw cursor.error("multi-line strings are not supported")
        }
        cursor.advance()
        var output = String.UnicodeScalarView()
        var byteCount = 0
        while let scalar = cursor.peek {
            cursor.advance()
            if scalar == TOMLScalar.doubleQuote {
                return String(output)
            }
            let decoded = scalar == TOMLScalar.backslash ? try parseEscape(&cursor) : scalar
            byteCount += decoded.utf8.count
            guard byteCount <= TOMLLimit.stringBytes else {
                throw cursor.error("string exceeds maximum length of \(TOMLLimit.stringBytes) bytes")
            }
            output.append(decoded)
        }
        throw cursor.error("unterminated string")
    }

    /// Parses a single-quoted TOML literal string where backslashes stay verbatim.
    static func parseLiteralString(_ cursor: inout TOMLLineCursor) throws(ConfigError) -> String {
        if cursor.hasPrefix(TOMLScalar.singleQuote, count: TOMLScalar.tripleQuoteCount) {
            throw cursor.error("multi-line strings are not supported")
        }
        cursor.advance()
        let start = cursor.position
        while let scalar = cursor.peek {
            if scalar == TOMLScalar.singleQuote {
                let value = cursor.slice(from: start)
                cursor.advance()
                guard value.utf8.count <= TOMLLimit.stringBytes else {
                    throw cursor.error("string exceeds maximum length of \(TOMLLimit.stringBytes) bytes")
                }
                return value
            }
            cursor.advance()
        }
        throw cursor.error("unterminated literal string")
    }

    /// Accepts only TOML 1.0 escape sequences; `Unicode.Scalar` also rejects UTF-16 surrogates.
    private static func parseEscape(_ cursor: inout TOMLLineCursor) throws(ConfigError) -> Unicode.Scalar {
        guard let code = cursor.peek else {
            throw cursor.error("unterminated escape sequence")
        }
        cursor.advance()
        switch code {
        case "\"": return "\""
        case "\\": return "\\"
        case "b": return "\u{08}"
        case "t": return "\t"
        case "n": return "\n"
        case "f": return "\u{0C}"
        case "r": return "\r"
        case "u": return try parseUnicodeEscape(&cursor, prefix: "u", digits: TOMLScalar.shortUnicodeDigits)
        case "U": return try parseUnicodeEscape(&cursor, prefix: "U", digits: TOMLScalar.longUnicodeDigits)
        default: throw cursor.error("unknown escape sequence '\\\(code)'")
        }
    }

    private static func parseUnicodeEscape(_ cursor: inout TOMLLineCursor, prefix: String, digits: Int) throws(ConfigError) -> Unicode.Scalar {
        let start = cursor.position
        for _ in 0 ..< digits {
            guard let digit = cursor.peek, ASCIIScalar.isHexDigit(digit) else {
                throw cursor.error("expected \(digits) hex digits in unicode escape")
            }
            cursor.advance()
        }
        let hex = cursor.slice(from: start)
        guard let codePoint = UInt32(hex, radix: TOMLScalar.hexRadix), let scalar = Unicode.Scalar(codePoint) else {
            throw cursor.error("invalid unicode scalar '\\\(prefix)\(hex)'")
        }
        return scalar
    }

    // MARK: - Booleans & Numbers

    static func parseUnquotedScalar(_ cursor: inout TOMLLineCursor) throws(ConfigError) -> TOMLDocument.Value {
        let start = cursor.position
        while let scalar = cursor.peek, !isScalarDelimiter(scalar) {
            cursor.advance()
        }
        let token = cursor.slice(from: start)
        guard !token.isEmpty else {
            throw cursor.error("expected a value")
        }
        if token == "true" {
            return .bool(true)
        }
        if token == "false" {
            return .bool(false)
        }
        if nonFiniteTokens.contains(token.asciiLowercased) {
            throw cursor.error("non-finite numbers are not allowed")
        }
        return try parseNumber(token, line: cursor.line)
    }

    private static func isScalarDelimiter(_ scalar: Unicode.Scalar) -> Bool {
        scalar == ASCIIScalar.space || scalar == ASCIIScalar.tab || scalar == TOMLScalar.hash
            || scalar == TOMLScalar.comma || scalar == TOMLScalar.closeBracket
    }

    private static func parseNumber(_ token: String, line: Int) throws(ConfigError) -> TOMLDocument.Value {
        let scalars = Array(token.unicodeScalars)
        var index = 0
        if scalars.first == TOMLScalar.plus || scalars.first == ASCIIScalar.hyphen {
            index = 1
        }
        guard index < scalars.count else {
            throw ConfigError(line: line, message: "invalid value '\(token)'")
        }
        let body = scalars[index...]
        if body.contains(TOMLScalar.dot) || body.contains(TOMLScalar.lowerExponent) || body.contains(TOMLScalar.upperExponent) {
            return try parseFloat(token, body: body, line: line)
        }
        return try parseInteger(token, body: body, line: line)
    }

    private static func parseInteger(_ token: String, body: ArraySlice<Unicode.Scalar>, line: Int) throws(ConfigError) -> TOMLDocument.Value {
        guard isValidUnsignedInteger(body) else {
            throw ConfigError(line: line, message: "invalid value '\(token)'")
        }
        let cleaned = token.replacingOccurrences(of: "_", with: "")
        guard let value = Int(cleaned) else {
            throw ConfigError(line: line, message: "integer '\(token)' is out of range")
        }
        return .integer(value)
    }

    private static func parseFloat(_ token: String, body: ArraySlice<Unicode.Scalar>, line: Int) throws(ConfigError) -> TOMLDocument.Value {
        guard isValidUnsignedFloat(body) else {
            throw ConfigError(line: line, message: "invalid number '\(token)'")
        }
        let cleaned = token.replacingOccurrences(of: "_", with: "")
        guard let value = Double(cleaned), value.isFinite else {
            throw ConfigError(line: line, message: "number '\(token)' is out of range")
        }
        return .float(value)
    }

    /// Rejects multi-digit leading zeros per TOML 1.0 to avoid octal ambiguity.
    private static func isValidUnsignedInteger(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        guard isValidDigitRun(scalars) else { return false }
        if scalars.count > 1, scalars.first == TOMLScalar.zero {
            return false
        }
        return true
    }

    private static func isValidUnsignedFloat(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        let expSplit = splitOnce(scalars, where: { $0 == TOMLScalar.lowerExponent || $0 == TOMLScalar.upperExponent })
        let mantissa = expSplit.before
        if let exponent = expSplit.after {
            let expDigits = (exponent.first == TOMLScalar.plus || exponent.first == ASCIIScalar.hyphen) ? exponent.dropFirst() : exponent
            guard isValidDigitRun(expDigits) else { return false }
        }
        let dotSplit = splitOnce(mantissa, where: { $0 == TOMLScalar.dot })
        if let fraction = dotSplit.after {
            return isValidUnsignedInteger(dotSplit.before) && isValidDigitRun(fraction)
        }
        return isValidUnsignedInteger(mantissa)
    }

    private static func splitOnce(
        _ scalars: ArraySlice<Unicode.Scalar>,
        where predicate: (Unicode.Scalar) -> Bool
    ) -> (before: ArraySlice<Unicode.Scalar>, after: ArraySlice<Unicode.Scalar>?) {
        guard let splitIndex = scalars.firstIndex(where: predicate) else {
            return (scalars, nil)
        }
        return (scalars[..<splitIndex], scalars[scalars.index(after: splitIndex)...])
    }

    /// Starting `previousWasUnderscore` as true rejects leading, repeated, and trailing underscores
    /// in one pass per TOML 1.0.
    private static func isValidDigitRun(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        guard !scalars.isEmpty else { return false }
        var previousWasUnderscore = true
        for scalar in scalars {
            if scalar == ASCIIScalar.underscore {
                guard !previousWasUnderscore else { return false }
                previousWasUnderscore = true
            } else if ASCIIScalar.isDigit(scalar) {
                previousWasUnderscore = false
            } else {
                return false
            }
        }
        return !previousWasUnderscore
    }
}
