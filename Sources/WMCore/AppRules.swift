// Declarative per-app placement and floating rules parsed from `[[rules]]` in `window-manager.toml`.
//
// Rules match strictly by macOS bundle identifier (`app_id`) with an ASCII reverse-DNS allowlist
// and no regexes, wildcards, or shell commands. Each bundle identifier may appear at most once
// (case-insensitively) and must choose either `float = true` or a valid named workspace.

import Foundation

/// Action a validated per-app rule applies to windows of a matching application.
public enum AppRuleAction: Equatable, Sendable {
    /// Leave all windows of the matching app floating and unmanaged by tiling.
    case float
    /// Prefer keeping newly discovered windows in the active workspace when it already holds a
    /// managed window of the same app; otherwise route them to the named workspace.
    case workspace(name: String, coord: Coord)

    /// Configured target workspace coordinate for `.workspace` rules, or nil for `.float`.
    public var workspaceCoord: Coord? {
        switch self {
        case .float:
            nil
        case let .workspace(_, coord):
            coord
        }
    }

    /// Canonical text suffix used by `WMConfig.summaryLines()`.
    var summaryText: String {
        switch self {
        case .float:
            "float"
        case let .workspace(name, coord):
            "workspace \(name) \(coord.x),\(coord.y)"
        }
    }
}

/// One validated per-app rule from `[[rules]]`.
public struct AppRule: Equatable, Sendable {
    public let appID: String
    public let action: AppRuleAction
}

/// Normalized application identity used to recognize sibling windows of the same app without
/// storing bundle tables or process IDs inside `WMState`.
///
/// Valid bundle identifiers (per `SessionValidation.isValidBundleIdentifier`) fold ASCII
/// case-insensitively to match macOS LaunchServices and `AppRuleTable`, so multi-process instances
/// of one app share an identity. Absent or malformed bundle identifiers fail closed to `processID`
/// so unrelated bundleless processes never collide and untrusted strings cannot forge keys.
public struct AppIdentity: Hashable, Sendable {
    private enum Key: Hashable, Sendable {
        case bundle(String)
        case process(Int32)
    }

    private let key: Key

    public init(bundleIdentifier: String?, processID: Int32) {
        if let bundleIdentifier, SessionValidation.isValidBundleIdentifier(bundleIdentifier) {
            key = .bundle(bundleIdentifier.asciiLowercased)
        } else {
            key = .process(processID)
        }
    }
}

/// Validated lookup table of per-app rules keyed case-insensitively by bundle identifier.
///
/// Initializers are internal so callers outside `WMCore` only obtain validated tables from
/// `WMConfig.parse` or `empty`.
public struct AppRuleTable: Equatable, Sendable {
    public enum Limit {
        public static let maxRules = 256
        /// Matches POSIX/DNS maximum length for reverse-DNS bundle identifiers.
        public static let maxAppIDLength = 255
    }

    private enum Key {
        static let appID = "app_id"
        static let float = "float"
        static let workspace = "workspace"
    }

    private static let dot: Unicode.Scalar = "."

    public static let empty = AppRuleTable(entries: [])

    public let entries: [AppRule]
    private let actionsByLowerID: [String: AppRuleAction]

    init(entries: [AppRule]) {
        self.entries = entries
        actionsByLowerID = Dictionary(
            entries.map { ($0.appID.asciiLowercased, $0.action) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    public var count: Int {
        entries.count
    }

    public var isEmpty: Bool {
        entries.isEmpty
    }

    /// Returns the configured rule action for `bundleID`, matching ASCII case-insensitively as
    /// macOS LaunchServices compares bundle identifiers.
    public func action(forBundleID bundleID: String?) -> AppRuleAction? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        return actionsByLowerID[bundleID.asciiLowercased]
    }

    /// Validates an ASCII reverse-DNS bundle identifier: at least two non-empty segments joined by
    /// `.`, containing only `[A-Za-z0-9_-]` inside each segment, within `Limit.maxAppIDLength`.
    public static func isValidAppID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= Limit.maxAppIDLength else { return false }
        let scalars = value.unicodeScalars
        var segmentCount = 0
        var segmentLength = 0
        for scalar in scalars {
            if scalar == dot {
                guard segmentLength > 0 else { return false }
                segmentCount += 1
                segmentLength = 0
            } else if ASCIIScalar.isIdentifier(scalar) {
                segmentLength += 1
            } else {
                return false
            }
        }
        guard segmentLength > 0 else { return false }
        segmentCount += 1
        return segmentCount >= 2
    }

    /// Parses and validates all `[[rules]]` sections against `workspaces`.
    static func parse(
        _ sections: [TOMLDocument.Section],
        workspaces: WorkspaceMap
    ) throws(ConfigError) -> AppRuleTable {
        guard sections.count <= Limit.maxRules else {
            throw ConfigError(
                line: sections[Limit.maxRules].line,
                message: "config exceeds maximum of \(Limit.maxRules) app rules"
            )
        }
        var entries: [AppRule] = []
        entries.reserveCapacity(sections.count)
        var seenApps: [String: Int] = [:]

        for section in sections {
            let parsed = try parseRule(section, workspaces: workspaces)
            let normalizedID = parsed.rule.appID.asciiLowercased
            if let firstLine = seenApps[normalizedID] {
                throw ConfigError(
                    line: parsed.appIDLine,
                    message: "duplicate rule for app_id '\(parsed.rule.appID)' (first defined on line \(firstLine))"
                )
            }
            seenApps[normalizedID] = parsed.appIDLine
            entries.append(parsed.rule)
        }
        return AppRuleTable(entries: entries)
    }

    private struct RawRuleFields {
        var appID: (value: String, line: Int)?
        var floatFlag: (value: Bool, line: Int)?
        var workspace: (name: String, coord: Coord, line: Int)?
    }

    private static func parseRule(
        _ section: TOMLDocument.Section,
        workspaces: WorkspaceMap
    ) throws(ConfigError) -> (rule: AppRule, appIDLine: Int) {
        var fields = RawRuleFields()
        var seenKeys: [String: Int] = [:]

        for entry in section.entries {
            if let firstLine = seenKeys[entry.key] {
                throw ConfigError(
                    line: entry.line,
                    message: "duplicate setting '\(entry.key)' in [[rules]] (first defined on line \(firstLine))"
                )
            }
            seenKeys[entry.key] = entry.line
            try applyField(entry, to: &fields, workspaces: workspaces)
        }

        guard let appID = fields.appID else {
            throw ConfigError(line: section.line, message: "[[rules]] entry is missing required '\(Key.appID)'")
        }
        let action = try resolveAction(for: appID.value, floatFlag: fields.floatFlag, workspace: fields.workspace, sectionLine: section.line)
        return (AppRule(appID: appID.value, action: action), appID.line)
    }

    private static func applyField(
        _ entry: TOMLDocument.Entry,
        to fields: inout RawRuleFields,
        workspaces: WorkspaceMap
    ) throws(ConfigError) {
        switch entry.key {
        case Key.appID:
            guard case let .string(rawID) = entry.value else {
                throw ConfigError(line: entry.line, message: "'\(Key.appID)' must be a string, not \(entry.value.kindDescription)")
            }
            guard isValidAppID(rawID) else {
                throw ConfigError(line: entry.line, message: "invalid bundle identifier '\(rawID)' for '\(Key.appID)'")
            }
            fields.appID = (rawID, entry.line)
        case Key.float:
            guard case let .bool(flag) = entry.value else {
                throw ConfigError(line: entry.line, message: "'\(Key.float)' must be a boolean, not \(entry.value.kindDescription)")
            }
            fields.floatFlag = (flag, entry.line)
        case Key.workspace:
            guard case let .string(name) = entry.value else {
                throw ConfigError(line: entry.line, message: "'\(Key.workspace)' must be a string, not \(entry.value.kindDescription)")
            }
            guard let coord = workspaces.coord(for: name) else {
                throw ConfigError(line: entry.line, message: "unknown workspace '\(name)'")
            }
            fields.workspace = (name, coord, entry.line)
        default:
            throw ConfigError(line: entry.line, message: "unknown setting '\(entry.key)' in [[rules]]")
        }
    }

    private static func resolveAction(
        for appID: String,
        floatFlag: (value: Bool, line: Int)?,
        workspace: (name: String, coord: Coord, line: Int)?,
        sectionLine: Int
    ) throws(ConfigError) -> AppRuleAction {
        if let floatFlag, floatFlag.value {
            if let workspace {
                let conflictLine = max(floatFlag.line, workspace.line)
                throw ConfigError(
                    line: conflictLine,
                    message: "rule for '\(appID)' cannot combine '\(Key.float) = true' with '\(Key.workspace)'"
                )
            }
            return .float
        }
        if let workspace {
            return .workspace(name: workspace.name, coord: workspace.coord)
        }
        let line = floatFlag?.line ?? sectionLine
        throw ConfigError(
            line: line,
            message: "rule for '\(appID)' must set '\(Key.float) = true' or '\(Key.workspace)'"
        )
    }
}
