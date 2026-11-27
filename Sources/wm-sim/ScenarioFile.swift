import Foundation
import WMCore

// Runs one scenario file through the model and prints, after each line, what a user would see:
// where they are, the tree, the frame of each visible window, the hidden windows, and the effects
// the line caused. The output is compared with a committed expected file, byte for byte, so it
// uses whole numbers and one fixed order.

enum ScenarioFile {
    /// The display a scenario starts on, unless its first lines say otherwise. A common size, so
    /// the expected frames are easy to check by hand.
    private static let defaultScreen = Rect(x: 0, y: 0, width: 1920, height: 1080)

    static func run(path: String) throws(SimulatorFailure) -> String {
        let lines: [ScenarioLine]
        do {
            lines = try ScenarioParser.parse(read(path))
        } catch let error as TextSyntaxError {
            throw SimulatorFailure(message: "\(path):\(error.message)", status: EX_DATAERR)
        } catch let failure as SimulatorFailure {
            throw failure
        } catch {
            // A fixed text: the system's own message changes with the language of the Mac, and a
            // scenario check compares this line.
            throw SimulatorFailure(message: "\(path): cannot read the file", status: EX_NOINPUT)
        }
        var simulation = Simulation(state: WMState(screen: defaultScreen))
        // One empty line between blocks and none after the last: the result is committed as an
        // expected file, and the commit check refuses a file that ends in an empty line.
        return lines.map { simulation.run($0) }.joined(separator: "\n")
    }

    /// Reads at most the size limit plus one byte, so a huge file is refused without being loaded.
    private static func read(_ path: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let data = try handle.read(upToCount: ScenarioParser.Limit.fileBytes + 1) ?? Data()
        guard data.count <= ScenarioParser.Limit.fileBytes else {
            throw SimulatorFailure(message: "\(path): larger than \(ScenarioParser.Limit.fileBytes) bytes", status: EX_DATAERR)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw SimulatorFailure(message: "\(path): not UTF-8 text", status: EX_DATAERR)
        }
        return text
    }
}

/// The model plus the one thing a scenario needs that the model does not hold: the number of the
/// next window to open.
struct Simulation {
    private(set) var state: WMState
    private var windowsOpened: UInt32 = 0

    init(state: WMState) {
        self.state = state
    }

    /// Runs one line and returns its result block.
    mutating func run(_ line: ScenarioLine) -> String {
        var report = ["> \(line.text)"]
        switch line.action {
        case let .gaps(gaps):
            // The parser accepts gaps only before any other line, so this is still the start.
            state = WMState(screen: state.screen, gaps: gaps)
            report += StateText.lines(state) + ["effects 0"]
        case let .steps(steps):
            let effects = apply(steps)
            report += StateText.lines(state) + ["effects \(effects.count)"] + effects.map { "  \(StateText.effect($0))" }
        case let .repeated(steps, times):
            // The count only: a long run would print thousands of effect lines that no reader
            // checks. The state after the run is what the scenario is about.
            let count = (0 ..< times).reduce(0) { total, _ in total + apply(steps).count }
            report += StateText.lines(state) + ["effects \(count)"]
        }
        return report.joined(separator: "\n") + "\n"
    }

    private mutating func apply(_ steps: [ScenarioStep]) -> [Effect] {
        steps.flatMap { step -> [Effect] in
            let input: Input
            switch step {
            case .create:
                windowsOpened += 1
                input = .event(.created(WindowID(windowsOpened)))
            case let .input(given):
                input = given
            }
            let result = reduce(state, input)
            state = result.state
            return result.effects
        }
    }
}
