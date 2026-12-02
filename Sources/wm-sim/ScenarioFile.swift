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
        let text = try readUTF8(path: path, limit: ScenarioParser.Limit.fileBytes)
        let lines: [ScenarioLine]
        do {
            lines = try ScenarioParser.parse(text)
        } catch {
            throw SimulatorFailure(message: "\(path):\(error.message)", status: EX_DATAERR)
        }
        var simulation = Simulation(state: WMState(screen: defaultScreen))
        // One empty line between blocks and none after the last: the result is committed as an
        // expected file, and the commit check refuses a file that ends in an empty line.
        return lines.map { simulation.run($0) }.joined(separator: "\n")
    }

    /// Reads at most `limit` plus one byte from a regular file so a huge file or FIFO is refused
    /// without being loaded or blocking. Shared by scenario and config checks.
    static func readUTF8(path: String, limit: Int) throws(SimulatorFailure) -> String {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            // A fixed text: the system's own message changes with the language of the Mac, and a
            // scenario check compares this line.
            throw SimulatorFailure(message: "\(path): cannot read the file", status: EX_NOINPUT)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw SimulatorFailure(message: "\(path): cannot read the file", status: EX_NOINPUT)
        }
        let data: Data
        do {
            data = try handle.read(upToCount: limit + 1) ?? Data()
        } catch {
            throw SimulatorFailure(message: "\(path): cannot read the file", status: EX_NOINPUT)
        }
        guard data.count <= limit else {
            throw SimulatorFailure(message: "\(path): larger than \(limit) bytes", status: EX_DATAERR)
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
            case let .createOnDisplay(display):
                windowsOpened += 1
                input = .event(.createdOnDisplay(WindowID(windowsOpened), display))
            case let .createInWorkspace(coord, display):
                windowsOpened += 1
                input = .event(.createdInWorkspace(WindowID(windowsOpened), coord, display: display))
            case let .input(given):
                input = given
            }
            let result = reduce(state, input)
            state = result.state
            return result.effects
        }
    }
}
