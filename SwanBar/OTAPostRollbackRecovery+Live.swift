import Foundation

extension OTAPostRollbackRecovery {
    /// The recovery the app runs after a failed update, wired to the real
    /// helper connection and on-disk identity. `--post-update-recovery` runs
    /// the same instance so CI exercises it against a real rollback.
    nonisolated static func live() -> OTAPostRollbackRecovery {
        OTAPostRollbackRecovery(
            recoveryJobPresent: { FileManager.default.fileExists(atPath: OTAPostRollbackRecovery.recoveryJob) },
            identityProblem: { EngineSetup.postRollbackIdentityProblem() },
            dropConnection: { HelperClient.shared.release() },
            probeHelper: {
                let status = try await HelperClient.shared.status()
                guard status.integrityProblems.isEmpty else {
                    throw HelperFailure(status.integrityProblems.joined(separator: "\n"))
                }
            },
            sleep: { try await Task.sleep(for: $0) }
        )
    }
}
