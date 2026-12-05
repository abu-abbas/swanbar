import Darwin
import Foundation

/// Reader for the stored, regular-file-only ZIP format emitted by pack-ota.py.
public nonisolated enum OTAArchive {
    public enum ArchiveError: Error, Equatable { case invalidArchive, unsafePath, unsafeDestination }

    private struct Entry {
        let path: String
        let checksum: UInt32
        let size: UInt32
        let localOffset: UInt32
        let dataOffset: UInt64
        var mode: mode_t = 0
    }

    /// The caller provides the anonymous verified snapshot and an empty directory that
    /// only this process's user can modify. On failure the caller discards that directory.
    public static func extract(_ file: FileHandle, into directory: URL) throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
            throw ArchiveError.unsafeDestination
        }
        let entries = try readIndex(file)
        var created: Set<String> = []
        for entry in entries {
            let destination = directory.appendingPathComponent(entry.path)
            // A privileged caller may use umask 077. The outer staging directory
            // stays private, while the app's sealed tree must be launchable once moved.
            var parent = directory
            for component in entry.path.split(separator: "/").dropLast() {
                parent.appendPathComponent(String(component), isDirectory: true)
                if created.insert(parent.path).inserted {
                    guard mkdir(parent.path, 0o755) == 0, chmod(parent.path, 0o755) == 0 else {
                        throw ArchiveError.unsafeDestination
                    }
                }
            }
            let descriptor = open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, entry.mode)
            guard descriptor >= 0 else { throw ArchiveError.unsafeDestination }
            let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? output.close() }
            guard fchmod(descriptor, entry.mode) == 0 else { throw ArchiveError.unsafeDestination }
            try file.seek(toOffset: entry.dataOffset)
            var remaining = Int(entry.size)
            while remaining > 0 {
                let block = try read(file, min(remaining, 1 << 20))
                try output.write(contentsOf: Data(block))
                remaining -= block.count
            }
        }
    }

    private static func readIndex(_ file: FileHandle) throws -> [Entry] {
        try file.seek(toOffset: 0)
        var entries: [Entry] = []
        var paths: [String: String] = [:]
        var files: Set<String> = []
        var total: UInt64 = 0
        var centralOffset: UInt64 = 0
        while true {
            let offset = try file.offset()
            let signature = number(try read(file, 4), 0)
            if signature == 0x02014b50 {
                centralOffset = offset
                break
            }
            guard signature == 0x04034b50, entries.count < 8192 else { throw ArchiveError.invalidArchive }
            let header = try read(file, 26)
            let size = number(header, 18)
            let nameLength = Int(number(header, 22, 2))
            guard number(header, 0, 2) <= 20, number(header, 2, 2) == 0, number(header, 4, 2) == 0,
                  size == number(header, 14), number(header, 24, 2) == 0,
                  (1...1024).contains(nameLength), let offset32 = UInt32(exactly: offset) else {
                throw ArchiveError.invalidArchive
            }
            let pathBytes = try read(file, nameLength)
            let path = try validatePath(pathBytes, paths: &paths, files: &files)
            let dataOffset = try file.offset()
            total += UInt64(size)
            guard total <= 500 * 1024 * 1024 else { throw ArchiveError.invalidArchive }
            entries.append(Entry(path: path, checksum: number(header, 10), size: size,
                                 localOffset: offset32, dataOffset: dataOffset))
            try file.seek(toOffset: dataOffset + UInt64(size))
        }
        guard !entries.isEmpty else { throw ArchiveError.invalidArchive }
        for index in entries.indices {
            if index != 0, number(try read(file, 4), 0) != 0x02014b50 { throw ArchiveError.invalidArchive }
            let header = try read(file, 42)
            let entry = entries[index]
            let nameLength = Int(number(header, 24, 2))
            let attributes = number(header, 34)
            let mode = attributes >> 16
            guard number(header, 0, 2) >> 8 == 3, number(header, 2, 2) <= 20,
                  number(header, 4, 2) == 0, number(header, 6, 2) == 0,
                  number(header, 12) == entry.checksum, number(header, 16) == entry.size,
                  number(header, 20) == entry.size, nameLength == entry.path.utf8.count,
                  number(header, 26, 2) == 0, number(header, 28, 2) == 0, number(header, 30, 2) == 0,
                  number(header, 38) == entry.localOffset,
                  attributes & 0xffff == 0, mode == 0o100644 || mode == 0o100755,
                  try read(file, nameLength) == Array(entry.path.utf8) else { throw ArchiveError.invalidArchive }
            entries[index].mode = mode_t(mode & 0o777)
        }
        let centralEnd = try file.offset()
        let end = try read(file, 22)
        guard number(end, 0) == 0x06054b50, number(end, 4) == 0,
              number(end, 8, 2) == UInt32(entries.count), number(end, 10, 2) == UInt32(entries.count),
              UInt64(number(end, 12)) == centralEnd - centralOffset, UInt64(number(end, 16)) == centralOffset,
              number(end, 20, 2) == 0, (try file.read(upToCount: 1) ?? Data()).isEmpty else {
            throw ArchiveError.invalidArchive
        }
        return entries
    }

    private static func validatePath(_ bytes: [UInt8], paths: inout [String: String],
                                     files: inout Set<String>) throws -> String {
        guard bytes.allSatisfy({ (32...126).contains($0) && $0 != 58 && $0 != 92 }) else {
            throw ArchiveError.unsafePath
        }
        let path = String(decoding: bytes, as: UTF8.self)
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 3, components[0] == "SwanBar.app", components[1] == "Contents",
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }) else {
            throw ArchiveError.unsafePath
        }
        var prefix = ""
        for (index, component) in components.enumerated() {
            prefix += index == 0 ? String(component) : "/" + String(component)
            let folded = prefix.lowercased()
            guard !files.contains(folded), paths[folded] == nil || paths[folded] == prefix else {
                throw ArchiveError.unsafePath
            }
            if index == components.count - 1 {
                guard paths[folded] == nil else { throw ArchiveError.unsafePath }
                files.insert(folded)
            }
            paths[folded] = prefix
        }
        return path
    }

    private static func read(_ file: FileHandle, _ count: Int) throws -> [UInt8] {
        guard let data = try file.read(upToCount: count), data.count == count else { throw ArchiveError.invalidArchive }
        return Array(data)
    }

    private static func number(_ bytes: [UInt8], _ offset: Int, _ count: Int = 4) -> UInt32 {
        (0..<count).reduce(0) { $0 | (UInt32(bytes[offset + $1]) << ($1 * 8)) }
    }
}
