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
public enum ConfigFile {
    public static func read(atPath path: String, maxBytes: Int = WMConfig.Limit.fileBytes) throws(ConfigError) -> String? {
        guard (0 ..< Int.max).contains(maxBytes) else {
            throw ConfigError(message: "invalid config size limit")
        }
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
