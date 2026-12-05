import Darwin
import Foundation

/// Root-owned anti-rollback and recovery journal. Every transition is serialized
/// with a kernel lock, which is released automatically when the process exits.
public nonisolated struct OTAInstallState {
    public enum JournalError: Error, Equatable {
        case unsafeStorage, invalidJournal, inProgress, staleBuild, wrongTransaction, invalidPhase, persistence
    }

    public enum Phase: String, Codable, Sendable {
        case prepared, replacing, awaitingHealth, healthy, recovering, committedCleanup, restoredCleanup
    }

    public struct Pending: Codable, Equatable, Sendable {
        public let id: UUID
        public let build: UInt64
        public fileprivate(set) var phase: Phase
    }

    private struct Journal: Codable {
        var acceptedBuild: UInt64 = 0
        var pending: Pending?
    }

    private let directory: URL
    private let owner: uid_t

    public static var system: Self {
        Self(directory: URL(fileURLWithPath: PrivilegedPaths.updates, isDirectory: true), owner: 0)
    }

    // Isolated test instances exercise the same filesystem path and transition logic.
    init(directory: URL, owner: uid_t) {
        self.directory = directory
        self.owner = owner
    }

    public func pending() throws -> Pending? {
        try locked { $0.pending }
    }

    public func floor(installedBuild: UInt64) throws -> UInt64 {
        try locked { max(installedBuild, $0.acceptedBuild) }
    }

    public func begin(build: UInt64, installedBuild: UInt64, id: UUID = UUID()) throws -> Pending {
        try locked { journal in
            guard journal.pending == nil else { throw JournalError.inProgress }
            guard build > max(journal.acceptedBuild, installedBuild) else { throw JournalError.staleBuild }
            let pending = Pending(id: id, build: build, phase: .prepared)
            journal.pending = pending
            try persist(journal)
            return pending
        }
    }

    public func beginReplacement(_ transaction: Pending) throws -> Pending {
        try advance(transaction, from: .prepared, to: .replacing)
    }

    public func awaitHealth(_ transaction: Pending) throws -> Pending {
        try advance(transaction, from: .replacing, to: .awaitingHealth)
    }

    public func recordHealthy(_ transaction: Pending) throws -> Pending {
        try advance(transaction, from: .awaitingHealth, to: .healthy)
    }

    public func beginRecovery(_ transaction: Pending) throws -> Pending {
        try locked { journal in
            guard journal.pending == transaction else { throw JournalError.wrongTransaction }
            guard transaction.phase != .healthy && transaction.phase != .committedCleanup && transaction.phase != .restoredCleanup else { throw JournalError.invalidPhase }
            var next = transaction
            next.phase = .recovering
            journal.pending = next
            try persist(journal)
            return next
        }
    }

    private func advance(_ transaction: Pending, from: Phase, to: Phase) throws -> Pending {
        try locked { journal in
            guard journal.pending == transaction else { throw JournalError.wrongTransaction }
            guard transaction.phase == from else { throw JournalError.invalidPhase }
            var next = transaction
            next.phase = to
            journal.pending = next
            try persist(journal)
            return next
        }
    }

    /// Called by the privileged coordinator after the new application and engine
    /// prove healthy. Commit the new floor and clear pending in a single rename.
    public func commitHealthy(_ transaction: Pending) throws {
        try retainForCleanup(transaction, commit: true)
    }

    /// Called after the privileged coordinator verifies restoration of the saved
    /// application and engine. Recovery leaves the committed floor intact.
    public func recordRecovery(_ transaction: Pending) throws {
        try retainForCleanup(transaction, commit: false)
    }

    private func retainForCleanup(_ transaction: Pending, commit: Bool) throws {
        try locked { journal in
            guard journal.pending == transaction else { throw JournalError.wrongTransaction }
            if commit {
                guard transaction.phase == .healthy else { throw JournalError.invalidPhase }
                journal.acceptedBuild = max(journal.acceptedBuild, transaction.build)
            } else {
                guard transaction.phase == .recovering else { throw JournalError.invalidPhase }
            }
            var next = transaction
            next.phase = commit ? .committedCleanup : .restoredCleanup
            journal.pending = next
            try persist(journal)
        }
    }

    public func completeCleanup(_ transaction: Pending) throws {
        try locked { journal in
            guard journal.pending == transaction else { throw JournalError.wrongTransaction }
            guard transaction.phase == .committedCleanup || transaction.phase == .restoredCleanup else {
                throw JournalError.invalidPhase
            }
            journal.pending = nil
            try persist(journal)
        }
    }

    private func locked<T>(_ operation: (inout Journal) throws -> T) throws -> T {
        var info = stat()
        guard geteuid() == owner, lstat(directory.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0,
              InstallationVerifier.problems(atFile: directory.path, owner: owner).isEmpty else {
            throw JournalError.unsafeStorage
        }
        let lock = directory.appendingPathComponent("ota-journal.lock")
        let descriptor = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw JournalError.unsafeStorage }
        defer { _ = close(descriptor) }
        try validateFile(descriptor)
        guard flock(descriptor, LOCK_EX) == 0 else { throw JournalError.persistence }
        var journal = try load()
        return try operation(&journal)
    }

    private var stateFile: URL { directory.appendingPathComponent("ota-journal.plist") }

    private func load() throws -> Journal {
        let descriptor = open(stateFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0, errno == ENOENT { return Journal() }
        guard descriptor >= 0 else { throw JournalError.unsafeStorage }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        try validateFile(descriptor)
        guard let data = try file.read(upToCount: 4097), data.count <= 4096,
              let journal = try? PropertyListDecoder().decode(Journal.self, from: data),
              journal.pending.map({ $0.phase == .committedCleanup ? $0.build == journal.acceptedBuild : $0.build > journal.acceptedBuild }) ?? true else {
            throw JournalError.invalidJournal
        }
        return journal
    }

    private func validateFile(_ descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == owner, info.st_nlink == 1, info.st_mode & 0o7777 == 0o600 else {
            throw JournalError.unsafeStorage
        }
    }

    private func persist(_ journal: Journal) throws {
        let temporary = directory.appendingPathComponent("ota-journal.\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw JournalError.persistence }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? file.close()
            unlink(temporary.path)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        try file.write(contentsOf: encoder.encode(journal))
        guard fsync(descriptor) == 0, rename(temporary.path, stateFile.path) == 0 else {
            throw JournalError.persistence
        }
        let parent = open(directory.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw JournalError.persistence }
        defer { _ = close(parent) }
        guard fsync(parent) == 0 else { throw JournalError.persistence }
    }
}
