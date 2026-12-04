//
//  SecretFile.swift
//  SwanBar
//

import Foundation

public nonisolated enum SecretFileError: Error, CustomStringConvertible {
    case couldNotWrite(path: String, errorCode: Int32)

    public var description: String {
        switch self {
        case .couldNotWrite(let path, let errorCode):
            return "Couldn't write \(path): \(String(cString: strerror(errorCode)))"
        }
    }
}

/// Files that hold secrets (the swanctl config with the PSK and XAuth password).
public nonisolated enum SecretFile {
    /// Writes `contents` to a freshly created file that only the current user can read
    /// (mode 0600). Any previous file is removed first, because the mode given to
    /// `open(O_CREAT)` only applies to new files, and `O_EXCL` refuses to follow a symlink
    /// someone may have put in its place. The file is never readable by others, not even
    /// for a moment.
    public static func store(_ contents: String, atPath path: String) throws {
        if unlink(path) != 0 && errno != ENOENT {
            throw SecretFileError.couldNotWrite(path: path, errorCode: errno)
        }
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw SecretFileError.couldNotWrite(path: path, errorCode: errno)
        }
        var succeeded = false
        defer {
            close(descriptor)
            if !succeeded {
                unlink(path)
            }
        }
        // umask can only narrow the mode, but set it explicitly so it's exactly 0600.
        guard fchmod(descriptor, 0o600) == 0 else {
            throw SecretFileError.couldNotWrite(path: path, errorCode: errno)
        }

        let bytes = Array(contents.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBufferPointer { buffer in
                write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw SecretFileError.couldNotWrite(path: path, errorCode: errno)
            }
            offset += written
        }
        succeeded = true
    }

    /// Removes the file if it exists.
    public static func remove(atPath path: String) {
        unlink(path)
    }
}
