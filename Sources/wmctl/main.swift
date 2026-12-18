// Development tool: sends one request to a development build of SweetMX over the control socket
// and prints the reply. It deliberately avoids depending on `WMCore` or `WMPlatform` so the client
// cannot run the model or reach a window by itself, and it is never copied into `SweetMX.app`.

import Foundation

#if DEBUG
    import WMControl

    /// CLI formatting and `sysexits.h` failure reporting for the debug control client.
    private enum Tool {
        /// Program name prefix used in usage lines and error diagnostics.
        static let name = "wmctl"
        /// Indentation anchor aligning subsequent usage lines beneath the first.
        private static let usageLabel = "usage: "
        /// One line for each request, lined up under the first as `wm-sim` prints its usage.
        static let usage = usageLabel + ControlRequest.usage.map { "\(name) \($0)" }
            .joined(separator: "\n" + String(repeating: " ", count: usageLabel.count))

        /// Exit statuses from `sysexits.h`, so a check can tell "no build is listening" from
        /// "the build said no".
        static func fail(_ message: String, status: Int32) -> Never {
            FileHandle.standardError.write(Data("\(name): \(message)\n".utf8))
            exit(status)
        }
    }

    private let words = Array(CommandLine.arguments.dropFirst())
    guard !words.isEmpty else { Tool.fail("no request\n\(Tool.usage)", status: EX_USAGE) }
    guard let request = ControlRequest(words: words) else {
        Tool.fail("not a request: \(words.joined(separator: " "))\n\(Tool.usage)", status: EX_USAGE)
    }

    guard let path = ControlWire.socketPath() else { Tool.fail("this system has no temporary folder for the user", status: EX_OSERR) }
    guard let descriptor = ControlWire.makeSocket() else { Tool.fail("cannot make a socket: \(String(cString: strerror(errno)))", status: EX_OSERR) }

    guard let connected = ControlWire.withAddress(of: path, { connect(descriptor, $0, $1) == 0 }) else {
        Tool.fail("the socket path is too long: \(path)", status: EX_USAGE)
    }

    guard connected else { Tool.fail("no development build of SweetMX is listening at \(path)", status: EX_UNAVAILABLE) }
    guard ControlWire.writeRequest(request.line, to: descriptor),
          let reply = ControlWire.readReply(from: descriptor)
    else { Tool.fail("SweetMX gave no complete reply within \(ControlWire.timeoutSeconds) s", status: EX_PROTOCOL) }

    guard reply.ok else { Tool.fail(reply.body, status: EXIT_FAILURE) }
    FileHandle.standardOutput.write(Data(reply.body.utf8))
#else
    // A release build of the package still compiles this tool. It has no socket code then, and
    // it says so instead of exiting 0.
    FileHandle.standardError.write(Data("wmctl: built without the control socket; use a debug build\n".utf8))
    exit(EX_UNAVAILABLE)
#endif
