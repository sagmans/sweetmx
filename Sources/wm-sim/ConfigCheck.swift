import Foundation
import WMCore

// Config validation and fuzzing commands for `wm-sim`.
//
// Proves the TOML reader, key-name allowlist, duplicate detection, and SweetMX shortcut conflict
// checks offline with no window and no permissions, using the exact same `WMCore.WMConfig` loader
// that the shipped app runs.

enum ConfigCheck {
    private enum FuzzLimit {
        static let maximumSteps = 1_000_000
        static let maxLines = 12
        static let maxTokens = 8
    }

    static func stepCount(_ text: String) -> Int? {
        Int(text).flatMap { (1 ... FuzzLimit.maximumSteps).contains($0) ? $0 : nil }
    }

    /// Validates one TOML config file against SweetMX's default reserved shortcuts and prints its
    /// normalized summary line by line.
    static func checkFile(path: String) throws(SimulatorFailure) -> String {
        let text: String
        do {
            switch try WMConfig.readFile(atPath: path, requireSafeOwnership: false) {
            case .missing:
                throw SimulatorFailure(message: "\(path): cannot read the file", status: EX_NOINPUT)
            case let .contents(loaded):
                text = loaded
            }
        } catch let failure as SimulatorFailure {
            throw failure
        } catch let error as ConfigError {
            let status: Int32 = error.message.hasPrefix("cannot read") ? EX_NOINPUT : EX_DATAERR
            throw SimulatorFailure(message: "\(path):\(error.formatted)", status: status)
        } catch {
            throw SimulatorFailure(message: "\(path): cannot read the file", status: EX_NOINPUT)
        }
        return try formatParsed(text, label: path)
    }

    /// Validates the built-in default config through the real binding parser and prints every
    /// workspace and binding so scenario checks can verify them line by line.
    static func checkDefaults() throws(SimulatorFailure) -> String {
        do {
            let config = try WMConfig.defaults(reserved: ReservedShortcut.defaults)
            return config.summaryLines().joined(separator: "\n") + "\n"
        } catch {
            throw SimulatorFailure(message: "defaults:\(error.formatted)", status: EX_SOFTWARE)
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
            do {
                let config = try WMConfig.parse(sample, reserved: ReservedShortcut.defaults)
                accepted += 1
                if let problem = verifyInvariants(config) {
                    throw SimulatorFailure(
                        message: "config fuzz failed at step \(step) of \(steps), seed \(seed): \(problem)",
                        status: EX_SOFTWARE
                    )
                }
            } catch {
                rejected += 1
            }
        }
        return "config fuzz ok: steps=\(steps) seed=\(seed) accepted=\(accepted) rejected=\(rejected)\n"
    }

    private static func formatParsed(_ text: String, label: String) throws(SimulatorFailure) -> String {
        do {
            let config = try WMConfig.parse(text, reserved: ReservedShortcut.defaults)
            return config.summaryLines().joined(separator: "\n") + "\n"
        } catch {
            throw SimulatorFailure(message: "\(label):\(error.formatted)", status: EX_DATAERR)
        }
    }

    private static func verifyInvariants(_ config: WMConfig) -> String? {
        guard config.gaps.inner.isFinite, config.gaps.outer.isFinite,
              config.gaps.inner >= 0, config.gaps.outer >= 0,
              config.gaps.inner <= WMConfig.Limit.maxGap, config.gaps.outer <= WMConfig.Limit.maxGap
        else { return "gaps out of bounds" }

        let knownKeys = Set(KeyNames.all)
        let reservedChords = Set(ReservedShortcut.defaults.map(\.chord))
        var seenChords: Set<KeyChord> = []
        for binding in config.bindings.entries {
            guard knownKeys.contains(binding.chord.key) else { return "binding key not in fixed allowlist" }
            guard !reservedChords.contains(binding.chord) else { return "binding collided with reserved shortcut" }
            guard seenChords.insert(binding.chord).inserted else { return "duplicate chord survived validation" }
            if !binding.chord.key.isFunctionKey, binding.chord.modifiers.isDisjoint(with: .primary) {
                return "non-function key bound without primary modifier"
            }
        }
        var seenNames: Set<String> = []
        var seenCoords: Set<Coord> = []
        for workspace in config.workspaces.entries {
            guard WorkspaceMap.isValidName(workspace.name) else { return "invalid workspace name survived" }
            guard seenNames.insert(workspace.name).inserted else { return "duplicate workspace name survived" }
            guard seenCoords.insert(workspace.coord).inserted else { return "duplicate workspace coordinate survived" }
        }
        return nil
    }

    // MARK: - Seeded Adversarial Sample Generator

    private static let sectionHeaders = [
        "[gaps]", "[workspaces]", "[bindings]", "[unknown]", "[[bindings]]", "[a.b]", "[\"\"]", "[]", "[gaps] # ok", "[bindings] extra",
    ]
    private static let keySamples = [
        "ctrl+opt+h", "opt+ctrl+h", "cmd+space", "opt+space", "ctrl+opt+=", "ctrl+opt+-", "ctrl+opt+\\\\",
        "ctrl+opt+return", "cmd+1", "opt+w", "f13", "a", "shift+a", "ctrl+ctrl+h", "ctrl+opt+nope", "ctrl+opt+0x31",
        "inner", "outer", "W", "1", "bad name", "", "ctrl+opt+I",
    ]
    private static let valueSamples = [
        "\"focus left\"", "\"grid right\"", "\"zoom in\"", "\"zoom out\"", "\"split horizontal\"", "\"split vertical\"",
        "\"move up\"", "\"resize left 0.1\"", "\"goto 1\"", "\"goto W\"", "\"goto 0 0\"", "\"send 1\"", "\"reload config\"",
        "\"fly away\"", "\"goto MISSING\"", "'focus right'", "[0, 1]", "[1, 2, 3]", "[-99999, 0]", "[]",
        "0", "8", "-1", "1001", "01", "1_000", "1__0", "0.5", "inf", "nan", "true", "false",
        "\"unterminated", "\"bad\\qescape\"", "\"\\u0041\"", "\"\\uD800\"", "\"\"\"multi\"\"\"", "{}",
    ]
    private static let garbageChunks = [
        "\u{00}", "\r", "\r\n", "\t", "#", "=", "[", "]", "\"", "'", "\\", "I", "ı", "€", "\u{FEFF}",
    ]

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
