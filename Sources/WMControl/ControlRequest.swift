// Request vocabulary for the development control socket; compiled out of Release builds (see ControlWire.swift).
#if DEBUG
    import Foundation

    /// One request on the control socket. Both ends read and write requests through this type,
    /// so the client refuses a request the build would not know, and the two cannot drift.
    public enum ControlRequest: Equatable, Sendable {
        /// A fault a development build acts out, for the checks of what happens after it.
        public enum Fault: String, CaseIterable, Sendable {
            /// The build behaves as if the user took the permission away.
            case permission
            /// The build crashes.
            case crash
            /// The build behaves as if macOS locked the screen.
            case lock
            /// The build receives a display-wake signal (testing wake while still locked).
            case wake
            /// The build behaves as if macOS unlocked the screen.
            case unlock
        }

        /// Reads the current window manager state and every managed window as JSON.
        case query
        /// One model command, as a scenario file writes it. The model reads the text.
        case run(String)
        /// Manage only these processes from the next `on`; nil removes the limit.
        case scope(Set<Int32>?)
        /// Starts tiling for the current app process only, leaving the saved preference untouched.
        case on
        /// Stops tiling for the current app process only, leaving the saved preference untouched.
        case off
        /// Reloads window-manager.toml and swaps bindings atomically.
        case reload
        /// Toggles the launcher open and closed to report its timing in milliseconds.
        case launcher
        /// Triggers a synthetic fault or lock/unlock event so recovery paths can be exercised deterministically.
        case fault(Fault)

        /// Canonical command tokens shared by parsing, formatting, and usage text so the wire format has one owner.
        private enum Word {
            static let query = "query"
            static let run = "do"
            static let scope = "scope"
            static let noScope = "none"
            static let on = "on"
            static let off = "off"
            static let reload = "reload"
            static let launcher = "launcher"
            static let fault = "fault"
        }

        /// One line for each request, for the usage text of the client.
        public static let usage = [
            "\(Word.query)                  the window manager state and every managed window, as JSON",
            "\(Word.run) <command>           one command, as a scenario file writes it (focus left, zoom in)",
            "\(Word.scope) <pid>... | \(Word.noScope)  manage only these processes, from the next `\(Word.on)`",
            "\(Word.on) | \(Word.off)               start or stop tiling, for this run of the app only",
            "\(Word.reload)                 reload window-manager.toml and swap bindings atomically",
            "\(Word.launcher)               open and close the launcher; prints the time it took in ms",
            "\(Word.fault) \(Fault.allCases.map(\.rawValue).joined(separator: "|")) act out a fault or lock/unlock cycle",
        ]

        /// Nil for anything that is not a request: input from outside is checked in full here,
        /// before any of it is used.
        public init?(words: [String]) {
            let arguments = Array(words.dropFirst())
            switch (words.first, arguments.count) {
            case (Word.query, 0): self = .query
            case (Word.run, 1...): self = .run(arguments.joined(separator: " "))
            case (Word.scope, 1) where arguments == [Word.noScope]: self = .scope(nil)
            case (Word.scope, 1...):
                // Reject non-positive PIDs, non-integers, and partial parses so a typo never widens scope.
                let processes = arguments.compactMap { Int32($0) }.filter { $0 > 0 }
                guard processes.count == arguments.count else { return nil }
                self = .scope(Set(processes))
            case (Word.on, 0): self = .on
            case (Word.off, 0): self = .off
            case (Word.reload, 0): self = .reload
            case (Word.launcher, 0): self = .launcher
            case (Word.fault, 1):
                guard let fault = Fault(rawValue: arguments[0]) else { return nil }
                self = .fault(fault)
            default: return nil
            }
        }

        /// A request as it arrives on the socket: one line of words.
        public init?(line: String) {
            self.init(words: line.split(separator: " ", omittingEmptySubsequences: true).map(String.init))
        }

        /// The line that `init(line:)` reads back as this request.
        public var line: String {
            switch self {
            case .query: Word.query
            case let .run(command): "\(Word.run) \(command)"
            case .scope(nil): "\(Word.scope) \(Word.noScope)"
            case let .scope(processes?): "\(Word.scope) \(processes.sorted().map(String.init).joined(separator: " "))"
            case .on: Word.on
            case .off: Word.off
            case .reload: Word.reload
            case .launcher: Word.launcher
            case let .fault(fault): "\(Word.fault) \(fault.rawValue)"
            }
        }
    }
#endif
