// Development tool: runs the window manager model with no real window and no permission, so
// scenario checks can prove layout rules in milliseconds. It is built beside the app and never
// copied into `SweetMX.app` (`make bundle` refuses a bundle that holds it).

import Foundation
import WMCore

/// The whole command line in one place, so the usage text and the parser cannot drift apart.
private enum Invocation {
    static let toolName = "wm-sim"
    static let versionFlag = "--version"
    static let fuzzFlag = "--fuzz"
    static let fuzzConfigFlag = "--fuzz-config"
    static let fuzzGestureFlag = "--fuzz-gesture"
    static let fuzzSessionFlag = "--fuzz-session"
    static let checkConfigFlag = "--check-config"
    static let checkDefaultsFlag = "--check-defaults"
    static let replayGestureFlag = "--replay-gesture"
    static let seedFlag = "--seed"
    /// A scenario file may not start with this, so a mistyped flag is never read as a file name.
    static let flagPrefix = "-"
    static let usage = "usage: \(toolName) \(versionFlag) | <scenario-file> | \(checkConfigFlag) <config-file> "
        + "| \(checkDefaultsFlag) | \(replayGestureFlag) <recording-file> "
        + "| \(fuzzFlag) <steps> [\(seedFlag) <number>] | \(fuzzConfigFlag) <steps> [\(seedFlag) <number>] "
        + "| \(fuzzGestureFlag) <steps> [\(seedFlag) <number>] | \(fuzzSessionFlag) <steps> [\(seedFlag) <number>]"

    /// Prints the shared `WMCore` version so scripts can confirm the simulator matches the app model.
    case version
    /// Executes one deterministic `.scn` file and emits state/effect blocks for byte-for-byte diffing.
    case scenario(path: String)
    /// Validates one TOML config file against default reserved shortcuts and prints its normalized summary.
    case checkConfig(path: String)
    /// Validates the built-in default config through the real parser so regressions fail before shipping.
    case checkDefaults
    /// Replays a recorded JSONL trackpad touch stream through `GestureRecognizer` with no hardware.
    case replayGesture(path: String)
    /// Runs seeded model property checks across `StateRule` invariants, effect replay, and session round-trips.
    case fuzz(steps: Int, seed: UInt64)
    /// Runs seeded random and adversarial TOML inputs through `WMConfig.parse` and verifies output invariants.
    case fuzzConfig(steps: Int, seed: UInt64)
    /// Runs seeded synthetic and chaotic touch frames through `GestureRecognizer` invariant checks.
    case fuzzGesture(steps: Int, seed: UInt64)
    /// Runs seeded malformed JSON, broken snapshot, and valid round-trip session persistence checks.
    case fuzzSession(steps: Int, seed: UInt64)

    /// Anything but a known form is nil and fails with the usage text: a scenario check must never
    /// pass because the tool ignored an argument it did not understand.
    static func parse(_ arguments: [String]) -> Invocation? {
        switch arguments.first {
        case versionFlag where arguments.count == 1:
            .version
        case checkDefaultsFlag where arguments.count == 1:
            .checkDefaults
        case checkConfigFlag where arguments.count == 2 && !arguments[1].isEmpty:
            .checkConfig(path: arguments[1])
        case replayGestureFlag where arguments.count == 2 && !arguments[1].isEmpty:
            .replayGesture(path: arguments[1])
        case fuzzFlag:
            parseFuzz(arguments, stepCount: Fuzzer.stepCount).map { .fuzz(steps: $0.steps, seed: $0.seed) }
        case fuzzConfigFlag:
            parseFuzz(arguments, stepCount: ConfigCheck.stepCount).map { .fuzzConfig(steps: $0.steps, seed: $0.seed) }
        case fuzzGestureFlag:
            parseFuzz(arguments, stepCount: GestureCheck.stepCount).map { .fuzzGesture(steps: $0.steps, seed: $0.seed) }
        case fuzzSessionFlag:
            parseFuzz(arguments, stepCount: SessionCheck.stepCount).map { .fuzzSession(steps: $0.steps, seed: $0.seed) }
        case let path? where arguments.count == 1 && !path.hasPrefix(flagPrefix) && !path.isEmpty:
            .scenario(path: path)
        default:
            nil
        }
    }

    /// Accepts only exact 2-arg (default seed) or 4-arg (`--seed <n>`) forms so mistyped flags fail closed.
    private static func parseFuzz(_ arguments: [String], stepCount: (String) -> Int?) -> (steps: Int, seed: UInt64)? {
        switch arguments.count {
        case 2:
            return stepCount(arguments[1]).map { ($0, SeededGenerator.defaultSeed) }
        case 4 where arguments[2] == seedFlag:
            guard let steps = stepCount(arguments[1]), let seed = UInt64(arguments[3]) else { return nil }
            return (steps, seed)
        default:
            return nil
        }
    }

    /// Dispatches the parsed mode and surfaces structured `sysexits.h` failures to `main`.
    func run() throws(SimulatorFailure) -> String {
        switch self {
        case .version: "\(Invocation.toolName) \(WMVersion.current)\n"
        case let .scenario(path): try ScenarioFile.run(path: path)
        case let .checkConfig(path): try ConfigCheck.checkFile(path: path)
        case .checkDefaults: try ConfigCheck.checkDefaults()
        case let .replayGesture(path): try GestureCheck.replayFile(path: path)
        case let .fuzz(steps, seed): try Fuzzer.run(steps: steps, seed: seed)
        case let .fuzzConfig(steps, seed): try ConfigCheck.fuzz(steps: steps, seed: seed)
        case let .fuzzGesture(steps, seed): try GestureCheck.fuzz(steps: steps, seed: seed)
        case let .fuzzSession(steps, seed): try SessionCheck.fuzz(steps: steps, seed: seed)
        }
    }
}

/// Writes a diagnostic line to stderr and exits with a `sysexits.h` status for scriptable checks.
private func stop(_ message: String, status: Int32) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(status)
}

guard let invocation = Invocation.parse(Array(CommandLine.arguments.dropFirst())) else {
    stop(Invocation.usage, status: EX_USAGE)
}

do {
    // The output is written once, at the end: a run that fails prints no partial result that a
    // reader could take for a pass.
    try FileHandle.standardOutput.write(contentsOf: Data(invocation.run().utf8))
} catch let failure as SimulatorFailure {
    stop("\(Invocation.toolName): \(failure.message)", status: failure.status)
} catch {
    stop("\(Invocation.toolName): cannot write the result: \(error.localizedDescription)", status: EX_IOERR)
}
