// Safe POSIX reader for user-edited window manager configuration files.
//
// Lives in `WMPlatform` so `WMCore` stays free of filesystem syscalls. Opens non-blocking with
// `O_CLOEXEC`, checks `lstat` on `ENOENT` so broken dotfiles symlinks fail closed instead of
// silently falling back to defaults, and validates file type, ownership, permissions, and byte
// bounds on the opened descriptor before reading.

import Darwin
import Foundation
import WMCore

/// Reads `window-manager.toml` safely from disk, returning `nil` only when no file or link exists.
///
/// Deliberately omits `O_NOFOLLOW` so dotfiles managers can symlink the config file; if the target
/// is missing, `lstat` still distinguishes a broken symlink from an unconfigured user.
public enum ConfigFile {
    /// Reads UTF-8 configuration text from `path` after verifying the opened descriptor.
    ///
    /// - Parameter path: Filesystem path to the user's configuration file.
    /// - Parameter maxBytes: Upper bound strictly below `Int.max` so the overflow read check fits.
    /// - Returns: File contents as UTF-8, or `nil` when neither a file nor symlink exists at `path`.
    /// - Throws: `ConfigError` when the path is a broken symlink, non-regular file, foreign-owned,
    ///   world-writable, oversized, unreadable, or invalid UTF-8.
    public static func read(atPath path: String, maxBytes: Int = WMConfig.Limit.fileBytes) throws(ConfigError) -> String? {
        // Reserve room for `maxBytes + 1` below to detect growth past the cap after `fstat`.
        guard (0 ..< Int.max).contains(maxBytes) else {
            throw ConfigError(message: "invalid config size limit")
        }
        // `O_NONBLOCK` prevents blocking if a FIFO replaces the config; `O_CLOEXEC` avoids leaking
        // the descriptor across child process spawns.
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT {
                var linkInfo = stat()
                if lstat(path, &linkInfo) == 0, (linkInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK) {
                    throw ConfigError(message: "config file is a broken symbolic link")
                }
                return nil
            }
            throw ConfigError(message: "cannot read config file")
        }
        // Inspect the opened descriptor rather than `path` so checks cannot race a path swap.
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw ConfigError(message: "cannot inspect config file")
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw ConfigError(message: "config path must be a regular file")
        }
        guard info.st_uid == geteuid() else {
            throw ConfigError(message: "config file must be owned by the current user")
        }
        guard (info.st_mode & mode_t(S_IWOTH)) == 0 else {
            throw ConfigError(message: "config file must not be world-writable")
        }
        guard (0 ... Int64(maxBytes)).contains(info.st_size) else {
            throw ConfigError(message: "config exceeds maximum size of \(maxBytes) bytes")
        }
        let data: Data
        do {
            data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        } catch {
            throw ConfigError(message: "cannot read config file")
        }
        guard data.count <= maxBytes else {
            throw ConfigError(message: "config exceeds maximum size of \(maxBytes) bytes")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ConfigError(message: "config file is not valid UTF-8 text")
        }
        return text
    }
}
