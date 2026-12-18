// The whole file is for development builds. A release build compiles it to nothing, so the
// shipped app holds no code that can open, find or speak on the control socket;
// `scripts/check-release-binary.sh` proves that on the built program.
#if DEBUG
    import Foundation

    /// What the control client and a development build of SweetMX agree on: where the socket is
    /// and how a request and its reply look on it. One owner for both ends, so they cannot drift.
    ///
    /// A request is one line of text. A reply is one status line, `ok` or `error`, and then a
    /// body: the answer, or the reason.
    public enum ControlWire {
        /// Names another socket path. For a check that needs a socket no build listens on, and
        /// for two development builds side by side.
        public static let pathVariable = "SWEETMX_WM_SOCKET"
        /// Reply status line indicating the request succeeded.
        public static let ok = "ok"
        /// Reply status line indicating the request failed; the body carries the reason.
        public static let failed = "error"
        /// A request is a few words; anything longer is not one.
        public static let requestLimit = 1024
        /// A reply holds a line for each window; this is far above any real one and still bounds
        /// what a client reads from a peer that never stops.
        public static let replyLimit = 1 << 20
        /// Long enough for a command that has to wait for apps to answer, short enough that a
        /// check never hangs on a build that stopped.
        public static let timeoutSeconds = 10

        /// Its own folder, so the folder's mode guards the socket, whatever the socket's mode.
        private static let folderName = "sweetmx-wm"
        /// Socket filename inside `folderName`, protected by the parent folder's mode.
        private static let socketName = "control.sock"
        /// Terminates single-line requests so the server stops reading without waiting for client EOF.
        private static let terminator = UInt8(ascii: "\n")
        /// Incremental read buffer size keeping reads bounded while streaming up to `replyLimit`.
        private static let chunkSize = 4096

        /// The socket path: the one the environment names, or one in the user's own temporary
        /// folder, which no other user can enter. Nil when the system has no such folder.
        public static func socketPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
            if let path = environment[pathVariable], !path.isEmpty {
                return path
            }
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 else { return nil }
            let folder = URL(fileURLWithFileSystemRepresentation: buffer, isDirectory: true, relativeTo: nil)
            return folder.appendingPathComponent(folderName, isDirectory: true).appendingPathComponent(socketName).path
        }

        /// Calls `body` with the address of `path`. Nil when the path is too long for a socket
        /// address; the system gives it about a hundred bytes.
        public static func withAddress<Result>(of path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result? {
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            // Strict `<` reserves at least one trailing zero byte from zero-initialized `sun_path`.
            guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            return withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
        }

        /// A stream socket that gives up on a silent peer and never raises SIGPIPE: a peer that
        /// went away must be an error to handle, not the end of the process.
        public static func makeSocket() -> Int32? {
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else { return nil }
            // Close immediately on configure failure so a half-initialized socket never leaks an FD.
            return configure(descriptor) ? descriptor : { close(descriptor); return nil }()
        }

        /// Gives an accepted connection the same limits as `makeSocket`.
        public static func configure(_ descriptor: Int32) -> Bool {
            var limit = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
            var on: Int32 = 1
            let limitSize = socklen_t(MemoryLayout<timeval>.size)
            return setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, limitSize) == 0
                && setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &limit, limitSize) == 0
                // macOS uses per-socket `SO_NOSIGPIPE` because `MSG_NOSIGNAL` is unavailable on `send`.
                && setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
        }

        /// Reads one line, without its end. Nil when the peer sends more than `requestLimit`
        /// bytes, no line end, or bytes that are not text.
        public static func readLine(from descriptor: Int32) -> String? {
            guard let data = read(from: descriptor, limit: requestLimit, stopAtLineEnd: true), data.last == terminator else { return nil }
            return String(data: data.dropLast(), encoding: .utf8)
        }

        /// Reads a reply to its end. Nil when it has no status line or passes `replyLimit`.
        public static func readReply(from descriptor: Int32) -> (ok: Bool, body: String)? {
            guard let data = read(from: descriptor, limit: replyLimit, stopAtLineEnd: false),
                  let text = String(data: data, encoding: .utf8),
                  let lineEnd = text.firstIndex(of: "\n")
            else { return nil }
            let status = text[..<lineEnd]
            guard status == ok || status == failed else { return nil }
            return (status == ok, String(text[text.index(after: lineEnd)...]))
        }

        /// Frames one request with the line terminator expected by `readLine(from:)`.
        public static func writeRequest(_ request: String, to descriptor: Int32) -> Bool {
            write(Data("\(request)\n".utf8), to: descriptor)
        }

        /// Writes the status header followed by `body` verbatim; callers own any trailing newline.
        public static func writeReply(ok succeeded: Bool, body: String, to descriptor: Int32) -> Bool {
            write(Data("\(succeeded ? ok : failed)\n\(body)".utf8), to: descriptor)
        }

        /// Reads incrementally until EOF (or line terminator when `stopAtLineEnd` is true), failing
        /// once the payload exceeds `limit` or a socket error occurs.
        private static func read(from descriptor: Int32, limit: Int, stopAtLineEnd: Bool) -> Data? {
            var data = Data()
            var chunk = [UInt8](repeating: 0, count: chunkSize)
            while true {
                let count = recv(descriptor, &chunk, chunk.count, 0)
                // Retry only syscall interruption; any other negative return signals timeout or peer failure.
                if count < 0, errno == EINTR {
                    continue
                }
                guard count >= 0 else { return nil }
                if count == 0 {
                    return data
                }
                data.append(contentsOf: chunk[..<count])
                guard data.count <= limit else { return nil }
                if stopAtLineEnd, data.last == terminator {
                    return data
                }
            }
        }

        /// Loops until all bytes are sent because stream sockets may accept partial writes, retrying only `EINTR`.
        private static func write(_ data: Data, to descriptor: Int32) -> Bool {
            var sent = 0
            while sent < data.count {
                let count = data.withUnsafeBytes { send(descriptor, $0.baseAddress?.advanced(by: sent), data.count - sent, 0) }
                if count < 0, errno == EINTR {
                    continue
                }
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }
#endif
