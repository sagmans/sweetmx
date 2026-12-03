import Foundation
import WMCore

// Development tool: runs the window manager model with no real window and no permission, so
// scenario checks can prove layout rules in milliseconds. It is built beside the app and never
// copied into `SweetMX.app` (`make bundle` refuses a bundle that holds it).

/// A reason to stop with a message and an exit status. Every failure of the tool is one of these,
/// so a scenario check can tell a bad command line from a bad file from a broken model.
struct SimulatorFailure: Error {
    let message: String
    let status: Int32
}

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

    case version
    case scenario(path: String)
    case checkConfig(path: String)
    case checkDefaults
    case replayGesture(path: String)
    case fuzz(steps: Int, seed: UInt64)
    case fuzzConfig(steps: Int, seed: UInt64)
    case fuzzGesture(steps: Int, seed: UInt64)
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

    private static func parseFuzz(_ arguments: [String], stepCount: (String) -> Int?) -> (steps: Int, seed: UInt64)? {
        switch arguments.count {
        case 2:
            return stepCount(arguments[1]).map { ($0, Fuzzer.defaultSeed) }
        case 4 where arguments[2] == seedFlag:
            guard let steps = stepCount(arguments[1]), let seed = UInt64(arguments[3]) else { return nil }
            return (steps, seed)
        default:
            return nil
        }
    }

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
