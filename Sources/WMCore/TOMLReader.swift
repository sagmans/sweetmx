// Strict, zero-dependency TOML 1.0 subset reader for the window manager config.
//
// Third-party Swift TOML packages (`TOMLDecoder`, `swift-toml`, `TOMLKit`) discard per-entry
// source line numbers after parsing and report only one line on duplicate keys, which cannot meet
// SweetMX's config diagnostic contract (line numbers for every bad command, bad key name, shortcut
// conflict, and both lines for duplicate bindings). Keeping a small, strict reader in `WMCore`
// preserves exact line numbers, avoids adding a C++ parser or external dependency, and bounds
// untrusted input tightly.

import Foundation

/// A structured config error carrying the 1-based source line when the fault came from a file line.
public struct ConfigError: Error, Equatable, Sendable {
    public let line: Int?
    public let message: String

    public init(line: Int? = nil, message: String) {
        self.line = line
        self.message = message
    }

    /// Formats the error in the same `<line>: <message>` form used by `wm-sim` scenario diagnostics.
    public var formatted: String {
        if let line {
            return "\(line): \(message)"
        }
        return message
    }
}

/// Ordered, line-annotated representation of a parsed TOML document.
///
/// Entries are kept in source order instead of collapsed into a dictionary so semantic validation
/// can report both line numbers for exact and normalized duplicates deterministically.
struct TOMLDocument: Sendable {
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
        /// Empty string represents entries written before the first `[section]` header.
        let name: String
        /// Zero for the implicit root section before any `[section]` header.
        let line: Int
        var entries: [Entry]
    }

    let sections: [Section]
}

/// Strict TOML 1.0 subset parser supporting single-segment `[section]` headers, bare and quoted
/// keys, single-line strings, integers, finite floats, booleans, single-line scalar arrays, and
/// `#` comments. Unsupported TOML constructs fail closed with the offending line number.
enum TOMLReader {
    enum Limit {
        /// Config files are a few kilobytes; this blocks accidentally loading a huge file.
        static let fileBytes = 256 * 1024
        static let lines = 10000
        static let entries = 2048
        static let arrayElements = 64
        static let stringBytes = 1024
    }

    private enum Scalar {
        static let tab: Unicode.Scalar = "\t"
        static let lineFeed: Unicode.Scalar = "\n"
        static let carriageReturn: Unicode.Scalar = "\r"
        static let space: Unicode.Scalar = " "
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
        static let underscore: Unicode.Scalar = "_"
        static let plus: Unicode.Scalar = "+"
        static let minus: Unicode.Scalar = "-"
        static let zero: Unicode.Scalar = "0"
        static let deleteCode: UInt32 = 0x7F
        static let controlBound: UInt32 = 0x20
        static let shortUnicodeDigits = 4
        static let longUnicodeDigits = 8
        static let hexRadix = 16
        static let tripleQuoteCount = 3
    }

    private static let nonFiniteTokens: Set<String> = ["inf", "+inf", "-inf", "nan", "+nan", "-nan"]

    /// Parses UTF-8 TOML text into an ordered, line-numbered `TOMLDocument`.
    static func parse(_ text: String) throws(ConfigError) -> TOMLDocument {
        guard text.utf8.count <= Limit.fileBytes else {
            throw ConfigError(message: "config exceeds maximum size of \(Limit.fileBytes) bytes")
        }
        let lines = try splitAndValidateLines(text)
        var sections: [TOMLDocument.Section] = []
        var sectionLines: [String: Int] = [:]
        var currentIndex: Int?
        var totalEntries = 0

        for (offset, scalars) in lines.enumerated() {
            let lineNumber = offset + 1
            var cursor = LineCursor(scalars: scalars, line: lineNumber)
            cursor.skipWhitespace()
            if cursor.isAtEnd || cursor.peek == Scalar.hash {
                continue
            }
            if cursor.peek == Scalar.openBracket {
                let name = try parseSectionHeader(&cursor)
                if let firstLine = sectionLines[name] {
                    throw ConfigError(line: lineNumber, message: "duplicate section '[\(name)]' (first defined on line \(firstLine))")
                }
                sectionLines[name] = lineNumber
                sections.append(TOMLDocument.Section(name: name, line: lineNumber, entries: []))
                currentIndex = sections.count - 1
                continue
            }
            totalEntries += 1
            guard totalEntries <= Limit.entries else {
                throw ConfigError(line: lineNumber, message: "config exceeds maximum of \(Limit.entries) entries")
            }
            let entry = try parseEntry(&cursor)
            if currentIndex == nil {
                sections.append(TOMLDocument.Section(name: "", line: 0, entries: []))
                currentIndex = 0
            }
            if let index = currentIndex {
                sections[index].entries.append(entry)
            }
        }
        return TOMLDocument(sections: sections)
    }

    // MARK: - Line Splitting & Control-Character Validation

    private static func splitAndValidateLines(_ text: String) throws(ConfigError) -> [[Unicode.Scalar]] {
        let scalars = Array(text.unicodeScalars)
        var lines: [[Unicode.Scalar]] = []
        var current: [Unicode.Scalar] = []
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == Scalar.lineFeed {
                lines.append(current)
                guard lines.count <= Limit.lines else {
                    throw ConfigError(line: lines.count, message: "config exceeds maximum of \(Limit.lines) lines")
                }
                current = []
                index += 1
            } else if scalar == Scalar.carriageReturn {
                guard index + 1 < scalars.count, scalars[index + 1] == Scalar.lineFeed else {
                    throw ConfigError(line: lines.count + 1, message: "bare carriage return is not allowed")
                }
                lines.append(current)
                guard lines.count <= Limit.lines else {
                    throw ConfigError(line: lines.count, message: "config exceeds maximum of \(Limit.lines) lines")
                }
                current = []
                index += 2
            } else {
                if isDisallowedControl(scalar) {
                    throw ConfigError(line: lines.count + 1, message: "disallowed control character in config")
                }
                current.append(scalar)
                index += 1
            }
        }
        lines.append(current)
        guard lines.count <= Limit.lines else {
            throw ConfigError(line: lines.count, message: "config exceeds maximum of \(Limit.lines) lines")
        }
        return lines
    }

    private static func isDisallowedControl(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == Scalar.tab {
            return false
        }
        return scalar.value < Scalar.controlBound || scalar.value == Scalar.deleteCode
    }

    // MARK: - Headers & Entries

    private static func parseSectionHeader(_ cursor: inout LineCursor) throws(ConfigError) -> String {
        cursor.advance()
        if cursor.peek == Scalar.openBracket {
            throw cursor.error("array tables '[[' are not supported")
        }
        cursor.skipWhitespace()
        let name = try parseKey(&cursor)
        guard !name.isEmpty else {
            throw cursor.error("section name cannot be empty")
        }
        cursor.skipWhitespace()
        if cursor.peek == Scalar.dot {
            throw cursor.error("dotted section names are not supported")
        }
        guard cursor.peek == Scalar.closeBracket else {
            throw cursor.error("expected ']' to close section header")
        }
        cursor.advance()
        try cursor.expectEndOfLine()
        return name
    }

    private static func parseEntry(_ cursor: inout LineCursor) throws(ConfigError) -> TOMLDocument.Entry {
        let key = try parseKey(&cursor)
        cursor.skipWhitespace()
        if cursor.peek == Scalar.dot {
            throw cursor.error("dotted keys are not supported")
        }
        guard cursor.peek == Scalar.equals else {
            throw cursor.error("expected '=' after key '\(key)'")
        }
        cursor.advance()
        cursor.skipWhitespace()
        let value = try parseValue(&cursor, allowArrays: true)
        try cursor.expectEndOfLine()
        return TOMLDocument.Entry(key: key, value: value, line: cursor.line)
    }

    // MARK: - Keys

    private static func parseKey(_ cursor: inout LineCursor) throws(ConfigError) -> String {
        guard let first = cursor.peek else {
            throw cursor.error("expected a key")
        }
        if first == Scalar.doubleQuote {
            return try parseBasicString(&cursor)
        }
        if first == Scalar.singleQuote {
            return try parseLiteralString(&cursor)
        }
        let start = cursor.position
        while let scalar = cursor.peek, isBareKeyScalar(scalar) {
            cursor.advance()
        }
        guard cursor.position > start else {
            throw cursor.error("expected a key before '\(first)'")
        }
        let key = cursor.slice(from: start)
        guard key.utf8.count <= Limit.stringBytes else {
            throw cursor.error("key exceeds maximum length of \(Limit.stringBytes) bytes")
        }
        return key
    }

    private static func isBareKeyScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x30 ... 0x39, 0x41 ... 0x5A, 0x61 ... 0x7A, 0x2D, 0x5F: true
        default: false
        }
    }

    // MARK: - Values

    private static func parseValue(_ cursor: inout LineCursor, allowArrays: Bool) throws(ConfigError) -> TOMLDocument.Value {
        guard let first = cursor.peek else {
            throw cursor.error("expected a value")
        }
        switch first {
        case Scalar.doubleQuote:
            return try .string(parseBasicString(&cursor))
        case Scalar.singleQuote:
            return try .string(parseLiteralString(&cursor))
        case Scalar.openBracket:
            guard allowArrays else {
                throw cursor.error("nested arrays are not supported")
            }
            return try .array(parseArray(&cursor))
        case Scalar.openBrace:
            throw cursor.error("inline tables are not supported")
        default:
            return try parseUnquotedScalar(&cursor)
        }
    }

    private static func parseArray(_ cursor: inout LineCursor) throws(ConfigError) -> [TOMLDocument.Value] {
        cursor.advance()
        var elements: [TOMLDocument.Value] = []
        while true {
            cursor.skipWhitespace()
            if cursor.peek == Scalar.closeBracket {
                cursor.advance()
                return elements
            }
            guard !cursor.isAtEnd else {
                throw cursor.error("unterminated array (expected ']')")
            }
            guard elements.count < Limit.arrayElements else {
                throw cursor.error("array exceeds maximum of \(Limit.arrayElements) elements")
            }
            try elements.append(parseValue(&cursor, allowArrays: false))
            cursor.skipWhitespace()
            if cursor.peek == Scalar.comma {
                cursor.advance()
                continue
            }
            guard cursor.peek == Scalar.closeBracket else {
                throw cursor.error("expected ',' or ']' in array")
            }
        }
    }

    // MARK: - Strings

    private static func parseBasicString(_ cursor: inout LineCursor) throws(ConfigError) -> String {
        if cursor.hasPrefix(Scalar.doubleQuote, count: Scalar.tripleQuoteCount) {
            throw cursor.error("multi-line strings are not supported")
        }
        cursor.advance()
        var output = String.UnicodeScalarView()
        var byteCount = 0
        while let scalar = cursor.peek {
            cursor.advance()
            if scalar == Scalar.doubleQuote {
                return String(output)
            }
            let decoded = scalar == Scalar.backslash ? try parseEscape(&cursor) : scalar
            byteCount += decoded.utf8.count
            guard byteCount <= Limit.stringBytes else {
                throw cursor.error("string exceeds maximum length of \(Limit.stringBytes) bytes")
            }
            output.append(decoded)
        }
        throw cursor.error("unterminated string")
    }

    private static func parseEscape(_ cursor: inout LineCursor) throws(ConfigError) -> Unicode.Scalar {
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
        case "u": return try parseUnicodeEscape(&cursor, digits: Scalar.shortUnicodeDigits)
        case "U": return try parseUnicodeEscape(&cursor, digits: Scalar.longUnicodeDigits)
        default: throw cursor.error("unknown escape sequence '\\\(code)'")
        }
    }

    private static func parseUnicodeEscape(_ cursor: inout LineCursor, digits: Int) throws(ConfigError) -> Unicode.Scalar {
        let start = cursor.position
        for _ in 0 ..< digits {
            guard let digit = cursor.peek, isHexDigit(digit) else {
                throw cursor.error("expected \(digits) hex digits in unicode escape")
            }
            cursor.advance()
        }
        let hex = cursor.slice(from: start)
        guard let codePoint = UInt32(hex, radix: Scalar.hexRadix), let scalar = Unicode.Scalar(codePoint) else {
            throw cursor.error("invalid unicode scalar '\\u\(hex)'")
        }
        return scalar
    }

    private static func isHexDigit(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x30 ... 0x39, 0x41 ... 0x46, 0x61 ... 0x66: true
        default: false
        }
    }

    private static func parseLiteralString(_ cursor: inout LineCursor) throws(ConfigError) -> String {
        if cursor.hasPrefix(Scalar.singleQuote, count: Scalar.tripleQuoteCount) {
            throw cursor.error("multi-line strings are not supported")
        }
        cursor.advance()
        let start = cursor.position
        while let scalar = cursor.peek {
            if scalar == Scalar.singleQuote {
                let value = cursor.slice(from: start)
                cursor.advance()
                guard value.utf8.count <= Limit.stringBytes else {
                    throw cursor.error("string exceeds maximum length of \(Limit.stringBytes) bytes")
                }
                return value
            }
            cursor.advance()
        }
        throw cursor.error("unterminated literal string")
    }

    // MARK: - Booleans & Numbers

    private static func parseUnquotedScalar(_ cursor: inout LineCursor) throws(ConfigError) -> TOMLDocument.Value {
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
        scalar == Scalar.space || scalar == Scalar.tab || scalar == Scalar.hash
            || scalar == Scalar.comma || scalar == Scalar.closeBracket
    }

    private static func parseNumber(_ token: String, line: Int) throws(ConfigError) -> TOMLDocument.Value {
        let scalars = Array(token.unicodeScalars)
        var index = 0
        if scalars.first == Scalar.plus || scalars.first == Scalar.minus {
            index = 1
        }
        guard index < scalars.count else {
            throw ConfigError(line: line, message: "invalid value '\(token)'")
        }
        let body = scalars[index...]
        if body.contains(Scalar.dot) || body.contains("e") || body.contains("E") {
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

    private static func isValidUnsignedInteger(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        guard isValidDigitRun(scalars) else { return false }
        if scalars.count > 1, scalars.first == Scalar.zero {
            return false
        }
        return true
    }

    private static func isValidUnsignedFloat(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        let expSplit = splitOnce(scalars, where: { $0 == "e" || $0 == "E" })
        let mantissa = expSplit.before
        if let exponent = expSplit.after {
            let expDigits = (exponent.first == Scalar.plus || exponent.first == Scalar.minus) ? exponent.dropFirst() : exponent
            guard isValidDigitRun(expDigits) else { return false }
        }
        let dotSplit = splitOnce(mantissa, where: { $0 == Scalar.dot })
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

    private static func isValidDigitRun(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        guard !scalars.isEmpty else { return false }
        var previousWasUnderscore = true
        for scalar in scalars {
            if scalar == Scalar.underscore {
                guard !previousWasUnderscore else { return false }
                previousWasUnderscore = true
            } else if isDigit(scalar) {
                previousWasUnderscore = false
            } else {
                return false
            }
        }
        return !previousWasUnderscore
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x30 && scalar.value <= 0x39
    }

    // MARK: - Line Cursor

    private struct LineCursor {
        let scalars: [Unicode.Scalar]
        let line: Int
        var position = 0

        var isAtEnd: Bool {
            position >= scalars.count
        }

        var peek: Unicode.Scalar? {
            isAtEnd ? nil : scalars[position]
        }

        mutating func advance() {
            position += 1
        }

        mutating func skipWhitespace() {
            while let scalar = peek, scalar == Scalar.space || scalar == Scalar.tab {
                advance()
            }
        }

        func hasPrefix(_ scalar: Unicode.Scalar, count: Int) -> Bool {
            guard position + count <= scalars.count else { return false }
            return (0 ..< count).allSatisfy { scalars[position + $0] == scalar }
        }

        func slice(from start: Int) -> String {
            String(String.UnicodeScalarView(scalars[start ..< position]))
        }

        func error(_ message: String) -> ConfigError {
            ConfigError(line: line, message: message)
        }

        mutating func expectEndOfLine() throws(ConfigError) {
            skipWhitespace()
            guard isAtEnd || peek == Scalar.hash else {
                throw error("unexpected trailing text '\(slice(from: position))'")
            }
        }
    }
}
