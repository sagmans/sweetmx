import Foundation
import WMCore

// Layer-0 shared primitives for `wm-sim`: structured tool failure, deterministic PRNG, bounded
// regular-file UTF-8 reader, and workspace oracle helpers.
//
// Kept below every simulator subcommand (`ScenarioFile`, `ConfigCheck`, `GestureCheck`, `Fuzzer`,
// `SessionRoundTrip`, `SessionCheck`, and `main`) so `wm-sim` compiles as a strict DAG with zero
// cross-file cycles.

/// A reason to stop with a message and an exit status. Every failure of the tool is one of these,
/// so a scenario check can tell a bad command line from a bad file from a broken model.
struct SimulatorFailure: Error {
    let message: String
    let status: Int32
}

/// SplitMix64: a small generator with a fixed, public algorithm, so one seed gives the same inputs
/// on every machine and toolchain. The system generator cannot be seeded, and the standard
/// library may change how it turns random bits into a choice, so the choice is made here too.
struct SeededGenerator {
    /// Fixed fallback seed when CLI callers omit `--seed`, ensuring reproducible runs by default.
    static let defaultSeed: UInt64 = 1

    // Standard SplitMix64 Weyl increment and finalizer mixing multipliers.
    private static let increment: UInt64 = 0x9E37_79B9_7F4A_7C15
    private static let mixMultiplier1: UInt64 = 0xBF58_476D_1CE4_E5B9
    private static let mixMultiplier2: UInt64 = 0x94D0_49BB_1331_11EB

    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    /// Advances the SplitMix64 state using wrapping arithmetic and returns the mixed 64-bit output.
    mutating func next() -> UInt64 {
        state &+= Self.increment
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* Self.mixMultiplier1
        mixed = (mixed ^ (mixed >> 27)) &* Self.mixMultiplier2
        return mixed ^ (mixed >> 31)
    }

    /// A number from 0 up to, not including, `count`. The small bias of the remainder does not
    /// matter for picking test inputs.
    mutating func index(below count: Int) -> Int {
        Int(next() % UInt64(max(count, 1)))
    }
}

/// Reads at most `limit` plus one byte from a regular file so a huge file or FIFO is refused
/// without being loaded or blocking. Shared by scenario, config, and gesture checks.
func readUTF8(path: String, limit: Int) throws(SimulatorFailure) -> String {
    // O_NONBLOCK prevents hanging on a FIFO before fstat rejects non-regular files; O_CLOEXEC avoids FD leaks.
    let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
        // A fixed text: the system's own message changes with the language of the Mac, and a
        // scenario check compares this line.
        throw SimulatorFailure(message: "\(path): cannot read the file", status: EX_NOINPUT)
    }
    // Ensures the descriptor closes on every return or thrown failure.
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var info = stat()
    guard fstat(descriptor, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
        throw SimulatorFailure(message: "\(path): cannot read the file", status: EX_NOINPUT)
    }
    let data: Data
    do {
        // Read one byte past `limit` to detect oversized inputs without buffering the entire file.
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

extension WMState {
    /// Deterministic ordered list of every window currently belonging to `currentCoord` across all
    /// connected displays' trees plus native full-screen slots for `currentCoord`.
    var activeWorkspaceWindows: [WindowID] {
        let fullScreen = fullScreenWindows.filter { fullScreenWorkspace(of: $0) == currentCoord }
        return grid.cell(at: currentCoord).windows + fullScreen
    }

    /// A workspace coordinate guaranteed distinct from `currentCoord` without overflowing `Int`.
    var alternateRuleWorkspace: Coord {
        Coord(x: currentCoord.x == 0 ? 1 : 0, y: currentCoord.y)
    }
}
