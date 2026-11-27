// The whole file is for development builds. A release build compiles it to nothing, so the
// shipped app cannot be driven from outside; `scripts/check-release-binary.sh` proves that on the
// built program.
#if DEBUG
    import Foundation
    import OSLog
    import WMControl

    /// Lets `wmctl` drive the window manager of a development build, so a live check can send a
    /// command and read the state without a key press.
    ///
    /// The socket moves windows on request, so it trusts nothing: it sits in a folder that only
    /// this user can enter, it answers only a peer with this user's ID, a request is one short
    /// line, and every read and write has a time limit.
    final nonisolated class ControlSocket: @unchecked Sendable {
        struct Reply {
            let ok: Bool
            let body: String

            static func ok(_ body: String = "") -> Reply {
                Reply(ok: true, body: body)
            }

            static func failed(_ reason: String) -> Reply {
                Reply(ok: false, body: "\(reason)\n")
            }
        }

        enum Failure: Error {
            case noPath
            case pathTooLong(String)
            /// The folder is not a folder of this user that others cannot enter.
            case unsafeFolder(String)
            /// Another development build is answering on this path.
            case inUse(String)
            case system(operation: String, code: Int32)
        }

        typealias Handler = @Sendable (String) async -> Reply

        private enum Limit {
            static let folderMode: mode_t = 0o700
            static let socketMode: mode_t = 0o600
            /// Access bits of anyone but the owner; all of them must be clear on the folder.
            static let othersMask: mode_t = 0o077
            /// `wmctl` sends one request at a time; a few may wait while one is answered.
            static let backlog: Int32 = 4
        }

        private let path: String
        private let descriptor: Int32
        private let source: DispatchSourceRead
        private let queue = DispatchQueue(label: "com.sagmans.sweetmx.control-socket")
        private let logger = Logger(subsystem: LogSubsystem.name, category: "control-socket")

        /// Starts to listen. `handler` gets each request and returns its reply.
        init(handler: @escaping Handler) throws(Failure) {
            guard let path = ControlWire.socketPath() else { throw .noPath }
            self.path = path
            try Self.prepareFolder(for: path)
            try Self.removeStaleSocket(at: path)
            guard let descriptor = ControlWire.makeSocket() else { throw .system(operation: "socket", code: errno) }
            do {
                try Self.listen(on: descriptor, at: path)
            } catch {
                close(descriptor)
                throw error
            }
            self.descriptor = descriptor
            source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler { [weak self] in self?.accept(handler) }
            source.setCancelHandler {
                close(descriptor)
                unlink(path)
            }
            source.resume()
            logger.info("Control socket listening: path=\(path, privacy: .public)")
        }

        func stop() {
            source.cancel()
        }

        private static func prepareFolder(for path: String) throws(Failure) {
            let folder = (path as NSString).deletingLastPathComponent
            if mkdir(folder, Limit.folderMode) != 0, errno != EEXIST {
                throw .system(operation: "mkdir", code: errno)
            }
            var status = stat()
            // `lstat`, so a link that someone put in place of the folder is refused, not followed.
            guard lstat(folder, &status) == 0 else { throw .system(operation: "lstat", code: errno) }
            guard status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid(), status.st_mode & Limit.othersMask == 0 else {
                throw .unsafeFolder(folder)
            }
        }

        /// A socket file outlives a build that was killed. It is removed only when nothing
        /// answers on it, so a second build never takes the socket from a running one.
        private static func removeStaleSocket(at path: String) throws(Failure) {
            guard let probe = ControlWire.makeSocket() else { throw .system(operation: "socket", code: errno) }
            defer { close(probe) }
            guard let answered = ControlWire.withAddress(of: path, { connect(probe, $0, $1) == 0 }) else { throw .pathTooLong(path) }
            guard !answered else { throw .inUse(path) }
            if unlink(path) != 0, errno != ENOENT {
                throw .system(operation: "unlink", code: errno)
            }
        }

        private static func listen(on descriptor: Int32, at path: String) throws(Failure) {
            guard let bound = ControlWire.withAddress(of: path, { bind(descriptor, $0, $1) == 0 }) else { throw .pathTooLong(path) }
            guard bound else { throw .system(operation: "bind", code: errno) }
            guard chmod(path, Limit.socketMode) == 0 else { throw .system(operation: "chmod", code: errno) }
            guard Darwin.listen(descriptor, Limit.backlog) == 0 else { throw .system(operation: "listen", code: errno) }
        }

        private func accept(_ handler: @escaping Handler) {
            let client = Darwin.accept(descriptor, nil, nil)
            guard client >= 0 else { return }
            guard ControlWire.configure(client), isOwnUser(client), let request = ControlWire.readLine(from: client) else {
                logger.error("Control request refused: operation=accept cause=peer-or-request-not-valid")
                close(client)
                return
            }
            Task {
                let reply = await handler(request)
                if !ControlWire.writeReply(ok: reply.ok, body: reply.body, to: client) {
                    self.logger.error("Control reply not sent: operation=reply code=\(errno, privacy: .public)")
                }
                close(client)
            }
        }

        /// The folder already keeps other users out; the peer check holds even if that is undone.
        private func isOwnUser(_ client: Int32) -> Bool {
            var user: uid_t = 0
            var group: gid_t = 0
            return getpeereid(client, &user, &group) == 0 && user == geteuid()
        }
    }
#endif
