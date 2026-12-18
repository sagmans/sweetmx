// Strict, zero-dependency TOML 1.0 subset reader for the window manager config.
//
// Third-party Swift TOML packages (`TOMLDecoder`, `swift-toml`, `TOMLKit`) discard per-entry
// source line numbers after parsing and report only one line on duplicate keys, which cannot meet
// SweetMX's config diagnostic contract (line numbers for every bad command, bad key name, shortcut
// conflict, and both lines for duplicate bindings). Keeping a small, strict reader in `WMCore`
// preserves exact line numbers, avoids adding a C++ parser or external dependency, and bounds
// untrusted input tightly. AST types, cursor, and scalar lexers live in `TOMLPrimitives.swift`.

import Foundation

/// Strict TOML 1.0 subset parser supporting single-segment `[section]` headers, single-segment
/// `[[section]]` array tables, bare and quoted keys, single-line strings, integers, finite floats,
/// booleans, single-line scalar arrays, and `#` comments. Unsupported TOML constructs fail closed
/// with the offending line number.
enum TOMLReader {
    typealias Limit = TOMLLimit

    /// Parses UTF-8 TOML text into an ordered, line-numbered `TOMLDocument`.
    static func parse(_ text: String) throws(ConfigError) -> TOMLDocument {
        guard text.utf8.count <= Limit.fileBytes else {
            throw ConfigError(message: "config exceeds maximum size of \(Limit.fileBytes) bytes")
        }
        let scalars = Array(text.unicodeScalars)
        let lines = try splitAndValidateLines(scalars)
        var rootEntries: [TOMLDocument.Entry] = []
        var sections: [TOMLDocument.Section] = []
        var regularSectionLines: [String: Int] = [:]
        var arraySectionLines: [String: Int] = [:]
        var totalArrayTables = 0
        var totalEntries = 0

        for (offset, slice) in lines.enumerated() {
            let lineNumber = offset + 1
            var cursor = TOMLLineCursor(scalars: slice, line: lineNumber)
            cursor.skipWhitespace()
            if cursor.isAtEnd || cursor.peek == TOMLScalar.hash {
                continue
            }
            if cursor.peek == TOMLScalar.openBracket {
                let header = try parseSectionHeader(&cursor)
                try recordSectionHeader(
                    header,
                    line: lineNumber,
                    regular: &regularSectionLines,
                    arrays: &arraySectionLines,
                    totalArrays: &totalArrayTables
                )
                sections.append(TOMLDocument.Section(name: header.name, line: lineNumber, isArrayTable: header.isArrayTable, entries: []))
                continue
            }
            totalEntries += 1
            guard totalEntries <= Limit.entries else {
                throw ConfigError(line: lineNumber, message: "config exceeds maximum of \(Limit.entries) entries")
            }
            let entry = try parseEntry(&cursor)
            if sections.isEmpty {
                rootEntries.append(entry)
            } else {
                sections[sections.count - 1].entries.append(entry)
            }
        }
        return TOMLDocument(rootEntries: rootEntries, sections: sections)
    }

    /// Tracks regular `[section]` and `[[section]]` names separately so table kinds never mix while
    /// repeated `[[rules]]` blocks remain valid.
    private static func recordSectionHeader(
        _ header: (name: String, isArrayTable: Bool),
        line: Int,
        regular: inout [String: Int],
        arrays: inout [String: Int],
        totalArrays: inout Int
    ) throws(ConfigError) {
        if header.isArrayTable {
            if let firstLine = regular[header.name] {
                throw ConfigError(line: line, message: "section '[\(header.name)]' on line \(firstLine) cannot also be an array table '[[\(header.name)]]'")
            }
            totalArrays += 1
            guard totalArrays <= Limit.arrayTables else {
                throw ConfigError(line: line, message: "config exceeds maximum of \(Limit.arrayTables) array table entries")
            }
            if arrays[header.name] == nil {
                arrays[header.name] = line
            }
        } else {
            if let firstLine = regular[header.name] {
                throw ConfigError(line: line, message: "duplicate section '[\(header.name)]' (first defined on line \(firstLine))")
            }
            if let firstLine = arrays[header.name] {
                throw ConfigError(line: line, message: "array table '[[\(header.name)]]' on line \(firstLine) cannot also be a section '[\(header.name)]'")
            }
            regular[header.name] = line
        }
    }

    // MARK: - Line Splitting & Control-Character Validation

    /// Slices `scalars` into lines on `\n` or `\r\n` without per-line copies, rejecting bare `\r`
    /// and disallowed control scalars. A trailing newline ends the last line without adding an extra one.
    private static func splitAndValidateLines(_ scalars: [Unicode.Scalar]) throws(ConfigError) -> [ArraySlice<Unicode.Scalar>] {
        var lines: [ArraySlice<Unicode.Scalar>] = []
        var lineStart = 0
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == ASCIIScalar.lineFeed || scalar == ASCIIScalar.carriageReturn {
                let step: Int
                if scalar == ASCIIScalar.carriageReturn {
                    guard index + 1 < scalars.count, scalars[index + 1] == ASCIIScalar.lineFeed else {
                        throw ConfigError(line: lines.count + 1, message: "bare carriage return is not allowed")
                    }
                    step = 2
                } else {
                    step = 1
                }
                lines.append(scalars[lineStart ..< index])
                guard lines.count <= Limit.lines else {
                    throw ConfigError(line: lines.count, message: "config exceeds maximum of \(Limit.lines) lines")
                }
                index += step
                lineStart = index
            } else {
                if ASCIIScalar.isDisallowedControl(scalar) {
                    throw ConfigError(line: lines.count + 1, message: "disallowed control character in config")
                }
                index += 1
            }
        }
        if lineStart < scalars.count {
            lines.append(scalars[lineStart ..< scalars.count])
            guard lines.count <= Limit.lines else {
                throw ConfigError(line: lines.count, message: "config exceeds maximum of \(Limit.lines) lines")
            }
        }
        return lines
    }

    // MARK: - Headers & Entries

    private static func parseSectionHeader(_ cursor: inout TOMLLineCursor) throws(ConfigError) -> (name: String, isArrayTable: Bool) {
        cursor.advance()
        let isArrayTable = cursor.peek == TOMLScalar.openBracket
        if isArrayTable {
            cursor.advance()
        }
        cursor.skipWhitespace()
        let name = try parseKey(&cursor)
        guard !name.isEmpty else {
            throw cursor.error("section name cannot be empty")
        }
        cursor.skipWhitespace()
        // Dotted headers are rejected so configs cannot introduce implicit nested tables.
        if cursor.peek == TOMLScalar.dot {
            throw cursor.error("dotted section names are not supported")
        }
        guard cursor.peek == TOMLScalar.closeBracket else {
            throw cursor.error("expected ']' to close section header")
        }
        cursor.advance()
        if isArrayTable {
            guard cursor.peek == TOMLScalar.closeBracket else {
                throw cursor.error("expected ']]' to close array table header")
            }
            cursor.advance()
        }
        try cursor.expectEndOfLine()
        return (name, isArrayTable)
    }

    private static func parseEntry(_ cursor: inout TOMLLineCursor) throws(ConfigError) -> TOMLDocument.Entry {
        let key = try parseKey(&cursor)
        cursor.skipWhitespace()
        // Dotted keys are rejected to keep every section flat and prevent implicit sub-tables.
        if cursor.peek == TOMLScalar.dot {
            throw cursor.error("dotted keys are not supported")
        }
        guard cursor.peek == TOMLScalar.equals else {
            throw cursor.error("expected '=' after key '\(key)'")
        }
        cursor.advance()
        cursor.skipWhitespace()
        let value = try parseValue(&cursor, allowArrays: true)
        try cursor.expectEndOfLine()
        return TOMLDocument.Entry(key: key, value: value, line: cursor.line)
    }

    // MARK: - Keys

    /// Parses bare `[A-Za-z0-9_-]` keys or quoted keys (needed for binding chords like `"ctrl+opt+="`).
    private static func parseKey(_ cursor: inout TOMLLineCursor) throws(ConfigError) -> String {
        guard let first = cursor.peek else {
            throw cursor.error("expected a key")
        }
        if first == TOMLScalar.doubleQuote {
            return try TOMLScalarLexer.parseBasicString(&cursor)
        }
        if first == TOMLScalar.singleQuote {
            return try TOMLScalarLexer.parseLiteralString(&cursor)
        }
        let start = cursor.position
        while let scalar = cursor.peek, ASCIIScalar.isIdentifier(scalar) {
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

    // MARK: - Values

    /// Parses a single TOML value; clearing `allowArrays` on recursion keeps arrays single-level.
    private static func parseValue(_ cursor: inout TOMLLineCursor, allowArrays: Bool) throws(ConfigError) -> TOMLDocument.Value {
        guard let first = cursor.peek else {
            throw cursor.error("expected a value")
        }
        switch first {
        case TOMLScalar.doubleQuote:
            return try .string(TOMLScalarLexer.parseBasicString(&cursor))
        case TOMLScalar.singleQuote:
            return try .string(TOMLScalarLexer.parseLiteralString(&cursor))
        case TOMLScalar.openBracket:
            guard allowArrays else {
                throw cursor.error("nested arrays are not supported")
            }
            return try .array(parseArray(&cursor))
        case TOMLScalar.openBrace:
            throw cursor.error("inline tables are not supported")
        default:
            return try TOMLScalarLexer.parseUnquotedScalar(&cursor)
        }
    }

    /// Parses a bounded single-line scalar array, allowing an optional trailing comma per TOML 1.0.
    private static func parseArray(_ cursor: inout TOMLLineCursor) throws(ConfigError) -> [TOMLDocument.Value] {
        cursor.advance()
        var elements: [TOMLDocument.Value] = []
        while true {
            cursor.skipWhitespace()
            if cursor.peek == TOMLScalar.closeBracket {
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
            if cursor.peek == TOMLScalar.comma {
                cursor.advance()
                continue
            }
            guard cursor.peek == TOMLScalar.closeBracket else {
                throw cursor.error("expected ',' or ']' in array")
            }
        }
    }
}
