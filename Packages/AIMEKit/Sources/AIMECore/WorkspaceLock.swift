public import Foundation

/// Advisory cross-process lock (flock) guarding writes to one AIME user directory.
/// The input method and every `aime` CLI command that deploys, imports, syncs or
/// installs take it, so there is only ever one writer of `build/` and the userdb.
public final class WorkspaceLock: @unchecked Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    /// Best-effort acquisition for callers that do not need to distinguish errors from contention.
    public static func acquire(_ paths: AIMEPaths, wait: Bool = false) -> WorkspaceLock? {
        try? acquireChecked(paths, wait: wait)
    }

    /// Only contention returns nil. Invalid paths must not trigger retries.
    public static func acquireChecked(_ paths: AIMEPaths, wait: Bool = false) throws -> WorkspaceLock? {
        let relative = "aime/.lock"
        let lock = try PathSafety.checkedURL(relative, in: paths.userDataDir)
        try FileManager.default.createDirectory(at: lock.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw PathSafety.posixError(errno, relative: relative) }
        guard flock(fd, LOCK_EX | (wait ? 0 : LOCK_NB)) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK { return nil }
            throw PathSafety.posixError(code, relative: relative)
        }
        return WorkspaceLock(descriptor: fd)
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
