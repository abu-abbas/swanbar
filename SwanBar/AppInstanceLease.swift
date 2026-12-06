import Darwin
import Foundation

/// A per-user kernel lease. Keep its inode in place across launches so a
/// predecessor cannot release a different lock from the one a successor sees.
final nonisolated class AppInstanceLease {
    private let descriptor: Int32

    enum Purpose: Equatable { case interface, handover }

    static func acquire(in directory: URL = FileManager.default.temporaryDirectory,
                        purpose: Purpose = .interface) throws -> AppInstanceLease? {
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { _ = close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        let name = purpose == .interface ? "io.github.abu-abbas.SwanBar.gui.lock" : "io.github.abu-abbas.SwanBar.handover.lock"
        let fd = openat(dir, name,
                        O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0 else {
            close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return AppInstanceLease(descriptor: fd)
    }

    private init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { close(descriptor) }
}
