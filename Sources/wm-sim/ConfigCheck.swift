import Foundation
import WMCore

// Config validation and fuzzing commands for `wm-sim`.
//
// Proves the TOML reader, key-name allowlist, duplicate detection, and SweetMX shortcut conflict
// checks offline with no window and no permissions, using the exact same `WMCore.WMConfig` loader
// that the shipped app runs.

/// Offline `WMConfig` validator and seeded fuzzer for `wm-sim`.
enum ConfigCheck {
    /// Bounds keeping config fuzz runs fast while covering multi-line and raw-token edge cases.
    private enum FuzzLimit {
        static let maximumSteps = 1_000_000
        static let maxLines = 12
        static let maxTokens = 8
    }

    /// Precomputed allowlists and default reserved chords checked against every accepted parse.
    private static let knownKeys = Set(KeyNames.all)
    private static let knownGestures = Set(TrackpadGesture.allCases)
    private static let reservedChords = Set(ReservedShortcut.defaults.map(\.chord))

    /// Parses a fuzz step count in `1 ... FuzzLimit.maximumSteps`; nil otherwise so bad bounds fail closed.
    static func stepCount(_ text: String) -> Int? {
        Int(text).flatMap { (1 ... FuzzLimit.maximumSteps).contains($0) ? $0 : nil }
    }

    /// Validates one TOML config file against SweetMX's default reserved shortcuts and prints its
    /// normalized summary line by line.
    static func checkFile(path: String) throws(SimulatorFailure) -> String {
        let text = try readUTF8(path: path, limit: WMConfig.Limit.fileBytes)
        return try formatParsed(text, label: path)
    }

    /// Validates the built-in default config through the real binding parser and prints every
    /// workspace and binding so scenario checks can verify them line by line.
    static func checkDefaults() throws(SimulatorFailure) -> String {
        do {
            let config = try WMConfig.defaults(reserved: ReservedShortcut.defaults)
            return config.summaryLines().joined(separator: "\n") + "\n"
        } catch {
            throw SimulatorFailure(message: error.formatted(file: "defaults"), status: EX_SOFTWARE)
        }
    }

    /// Runs `steps` seeded random and adversarial TOML/config inputs through `WMConfig.parse` and
    /// verifies that no input crashes or produces an invalid config.
    static func fuzz(steps: Int, seed: UInt64) throws(SimulatorFailure) -> String {
        var generator = SeededGenerator(seed: seed)
        var accepted = 0
        var rejected = 0

        for step in 1 ... steps {
            let sample = makeSample(&generator)
            let config: WMConfig
            do {
                config = try WMConfig.parse(sample, reserved: ReservedShortcut.defaults)
            } catch {
                rejected += 1
                continue
            }
            accepted += 1
            // Checked outside the parse `do/catch` so an invariant failure always aborts the run.
            if let problem = verifyInvariants(config) {
                throw SimulatorFailure(
                    message: "config fuzz failed at step \(step) of \(steps), seed \(seed): \(problem)",
                    status: EX_SOFTWARE
                )
            }
        }
        return "config fuzz ok: steps=\(steps) seed=\(seed) accepted=\(accepted) rejected=\(rejected)\n"
    }

    /// Parses TOML against default reserved shortcuts and maps parser/policy errors to `EX_DATAERR`.
    private static func formatParsed(_ text: String, label: String) throws(SimulatorFailure) -> String {
        do {
            let config = try WMConfig.parse(text, reserved: ReservedShortcut.defaults)
            return config.summaryLines().joined(separator: "\n") + "\n"
        } catch {
            throw SimulatorFailure(message: error.formatted(file: label), status: EX_DATAERR)
        }
    }

    /// Verifies that no accepted `WMConfig` bypasses gap, binding, workspace, or app-rule guards.
    private static func verifyInvariants(_ config: WMConfig) -> String? {
        verifyGapInvariants(config.gaps)
            ?? verifyBindingInvariants(config.bindings)
            ?? verifyWorkspaceInvariants(config.workspaces)
            ?? verifyRuleInvariants(config.rules, workspaces: config.workspaces)
    }

    /// Confirms gaps stay finite and within `0 ... WMConfig.Limit.maxGap` so layout math never overflows.
    private static func verifyGapInvariants(_ gaps: Gaps) -> String? {
        guard gaps.inner.isFinite, gaps.outer.isFinite,
              gaps.inner >= 0, gaps.outer >= 0,
              gaps.inner <= WMConfig.Limit.maxGap, gaps.outer <= WMConfig.Limit.maxGap
        else { return "gaps out of bounds" }
        return nil
    }

    /// Confirms chords/gestures stay allowlisted, unique, non-reserved, and never hijack bare typing keys.
    private static func verifyBindingInvariants(_ bindings: BindingTable) -> String? {
        var seenChords: Set<KeyChord> = []
        for binding in bindings.keyEntries {
            guard knownKeys.contains(binding.chord.key) else { return "binding key not in fixed allowlist" }
            guard !reservedChords.contains(binding.chord) else { return "binding collided with reserved shortcut" }
            guard seenChords.insert(binding.chord).inserted else { return "duplicate chord survived validation" }
            if !binding.chord.key.isFunctionKey, binding.chord.modifiers.isDisjoint(with: .primary) {
                return "non-function key bound without primary modifier"
            }
        }
        var seenGestures: Set<TrackpadGesture> = []
        for binding in bindings.gestureEntries {
            guard knownGestures.contains(binding.gesture) else { return "binding gesture not in fixed allowlist" }
            guard seenGestures.insert(binding.gesture).inserted else { return "duplicate gesture survived validation" }
        }
        return nil
    }

    /// Confirms workspace names are valid and neither names nor coordinates collide.
    private static func verifyWorkspaceInvariants(_ workspaces: WorkspaceMap) -> String? {
        var seenNames: Set<String> = []
        var seenCoords: Set<Coord> = []
        for workspace in workspaces.entries {
            guard WorkspaceMap.isValidName(workspace.name) else { return "invalid workspace name survived" }
            guard seenNames.insert(workspace.name).inserted else { return "duplicate workspace name survived" }
            guard seenCoords.insert(workspace.coord).inserted else { return "duplicate workspace coordinate survived" }
        }
        return nil
    }

    /// Confirms app rules respect count, bundle-ID syntax, uniqueness, and workspace-map consistency.
    private static func verifyRuleInvariants(_ rules: AppRuleTable, workspaces: WorkspaceMap) -> String? {
        guard rules.count <= AppRuleTable.Limit.maxRules else { return "rule count exceeded limit" }
        var seenApps: Set<String> = []
        for rule in rules.entries {
            guard AppRuleTable.isValidAppID(rule.appID) else { return "invalid app_id survived" }
            guard seenApps.insert(rule.appID.lowercased()).inserted else { return "duplicate app_id rule survived" }
            if case let .workspace(name, coord) = rule.action, workspaces.coord(for: name) != coord {
                return "rule workspace disagrees with workspace map"
            }
        }
        return nil
    }

    // MARK: - Seeded Adversarial Sample Generator

    /// Sample pools mixing valid syntax, reserved chords, boundary integers, surrogate/control escapes,
    /// locale-folding lookalikes (`I`/`ı`), and BOM/NUL bytes to stress both lexer and policy checks.
    private static let sectionHeaders = [
        "[gaps]", "[workspaces]", "[bindings]", "[[rules]]", "[rules]", "[unknown]", "[[bindings]]", "[[unknown]]",
        "[a.b]", "[[a.b]]", "[\"\"]", "[]", "[[]]", "[gaps] # ok", "[bindings] extra", "[[rules]] # ok",
    ]
    private static let keySamples = [
        "ctrl+opt+h", "opt+ctrl+h", "cmd+space", "opt+space", "ctrl+opt+=", "ctrl+opt+-", "ctrl+opt+\\\\",
        "ctrl+opt+return", "ctrl+opt+]", "ctrl+opt+[", "ctrl+opt+shift+]", "ctrl+opt+shift+[",
        "cmd+1", "cmd+opt+1", "cmd+opt+0", "opt+w", "f13", "a", "shift+a", "ctrl+ctrl+h", "ctrl+opt+nope", "ctrl+opt+0x31",
        "swipe-left-4", "Swipe Right 4", "swipe-up-4", "swipe-down-4", "pinch-in-4", "pinch-out-4",
        "swipe-left-3", "swipe-diagonal-4", "pinch-twist-4", "ctrl+swipe-left-4",
        "inner", "outer", "W", "1", "bad name", "", "ctrl+opt+I",
        "app_id", "float", "workspace", "exec",
    ]
    private static let valueSamples = [
        "\"focus left\"", "\"focus display next\"", "\"focus display prev\"", "\"focus display left\"", "\"focus display bad\"",
        "\"move up\"", "\"move display right\"", "\"move display next\"", "\"move display\"",
        "\"grid right\"", "\"zoom in\"", "\"zoom out\"", "\"split horizontal\"", "\"split vertical\"",
        "\"resize left 0.1\"", "\"goto 1\"", "\"goto W\"", "\"goto 0 0\"", "\"send 1\"", "\"reload config\"",
        "\"goto -9223372036854775808 0\"", "\"fly away\"", "\"goto MISSING\"", "'focus right'",
        "\"com.apple.TextEdit\"", "\"com.mitchellh.ghostty\"", "\"COM.APPLE.TEXTEDIT\"", "\"bad\"", "\"com..bad\"",
        "\".com.bad\"", "\"com.bad*\"", "\"1\"", "\"W\"", "\"MISSING\"",
        "[0, 1]", "[1, 2, 3]", "[-99999, 0]", "[-9223372036854775808, 0]", "[]",
        "0", "8", "-1", "1001", "01", "1_000", "1__0", "0.5", "inf", "nan", "true", "false",
        "\"unterminated", "\"bad\\qescape\"", "\"\\u0041\"", "\"\\u001b[31m\"", "\"\\uD800\"", "\"\\UFFFFFFFF\"", "\"\"\"multi\"\"\"", "{}",
    ]
    private static let garbageChunks = [
        "\u{00}", "\r", "\r\n", "\t", "#", "=", "[", "]", "\"", "'", "\\", "I", "ı", "€", "\u{FEFF}",
    ]

    /// Generates line-structured TOML 75% of the time and raw concatenated chaos 25% of the time
    /// so both semantic validation and low-level tokenization receive heavy coverage.
    private static func makeSample(_ generator: inout SeededGenerator) -> String {
        if generator.index(below: 4) == 0 {
            return makeRawChaos(&generator)
        }
        let lineCount = 1 + generator.index(below: FuzzLimit.maxLines)
        var lines: [String] = []
        lines.reserveCapacity(lineCount)
        for _ in 0 ..< lineCount {
            switch generator.index(below: 5) {
            case 0:
                lines.append(pick(sectionHeaders, &generator))
            case 1, 2:
                let key = pick(keySamples, &generator)
                let value = pick(valueSamples, &generator)
                let quote = generator.index(below: 3) == 0 ? "'" : "\""
                lines.append("\(quote)\(key)\(quote) = \(value)")
            case 3:
                let key = pick(keySamples, &generator)
                let value = pick(valueSamples, &generator)
                lines.append("\(key) = \(value)")
            default:
                lines.append("# comment \(pick(garbageChunks, &generator))")
            }
        }
        let separator = generator.index(below: 5) == 0 ? "\r\n" : "\n"
        return lines.joined(separator: separator)
    }

    /// Concatenates tokens without line framing to stress delimiter and escape recovery paths.
    private static func makeRawChaos(_ generator: inout SeededGenerator) -> String {
        let tokenCount = 1 + generator.index(below: FuzzLimit.maxTokens)
        return (0 ..< tokenCount).map { _ in
            switch generator.index(below: 3) {
            case 0: pick(garbageChunks, &generator)
            case 1: pick(keySamples, &generator)
            default: pick(valueSamples, &generator)
            }
        }.joined()
    }

    private static func pick<Value>(_ list: [Value], _ generator: inout SeededGenerator) -> Value {
        list[generator.index(below: list.count)]
    }
}
