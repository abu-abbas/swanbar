import Foundation

/// Brings a predecessor app back to a verified helper connection after an OTA
/// transaction failed and was restored. Each step is injected so the ordering,
/// bounds and outcomes are tested without a privileged install.
///
/// The physical v1.2.2 → v1.2.3 failure left the predecessor unable to reach the
/// helper until it was reopened. Three mechanisms fit that evidence: a stale
/// cached connection, stale state from the window in which the helper trusted
/// the candidate's CDHash, and the running process no longer validating after
/// its bundle was replaced by a restored copy. The outcome names which branch
/// was taken so a later physical run can attribute the cause.
public nonisolated struct OTAPostRollbackRecovery: Sendable {
    public enum Outcome: Equatable, Sendable {
        /// A fresh connection was authenticated by the helper on this attempt.
        case recovered(attempt: Int)
        /// The root recovery job still exists. Its transaction is not settled.
        case recoveryPending
        /// What is installed is not this process's build. Reopening cannot help.
        case identityMismatch(String)
        /// Installed identity matches this process, but fresh connections keep
        /// failing. Only a new process can present a valid code identity.
        case relaunchRequired
    }

    public static let recoveryJob = "/Library/LaunchDaemons/io.github.abu-abbas.SwanBar.ota-recovery.plist"

    public var recoveryJobPresent: @Sendable () -> Bool
    public var identityProblem: @Sendable () -> String?
    public var dropConnection: @Sendable () -> Void
    public var probeHelper: @Sendable () async throws -> Void
    public var sleep: @Sendable (Duration) async throws -> Void
    public var barrierLimit: Duration
    public var attempts: Int

    public init(recoveryJobPresent: @escaping @Sendable () -> Bool,
                identityProblem: @escaping @Sendable () -> String?,
                dropConnection: @escaping @Sendable () -> Void,
                probeHelper: @escaping @Sendable () async throws -> Void,
                sleep: @escaping @Sendable (Duration) async throws -> Void,
                barrierLimit: Duration = .seconds(150),
                attempts: Int = 4) {
        self.recoveryJobPresent = recoveryJobPresent
        self.identityProblem = identityProblem
        self.dropConnection = dropConnection
        self.probeHelper = probeHelper
        self.sleep = sleep
        self.barrierLimit = barrierLimit
        self.attempts = max(1, attempts)
    }

    public func run() async throws -> Outcome {
        // Nothing opened during the transaction is reused, whatever happens next.
        dropConnection()
        let step = Duration.milliseconds(500)
        var waited = Duration.zero
        while recoveryJobPresent() {
            guard waited < barrierLimit else { return .recoveryPending }
            try await sleep(step)
            waited += step
        }
        if let problem = identityProblem() { return .identityMismatch(problem) }
        for attempt in 1...attempts {
            try Task.checkCancellation()
            dropConnection()
            do {
                try await probeHelper()
                return .recovered(attempt: attempt)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt < attempts else { break }
                try await sleep(.seconds(1 << (attempt - 1)))
            }
        }
        dropConnection()
        return .relaunchRequired
    }
}
