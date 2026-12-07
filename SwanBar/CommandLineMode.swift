//
//  CommandLineMode.swift
//  SwanBar
//
//  A few flags for checking an install from Terminal or CI, handled before any UI starts:
//
//    SwanBar --engine-status      prints whether the helper and engine match this build
//    SwanBar --helper-self-test   asks the helper to start charon, check it, and stop it
//    SwanBar --post-update-recovery  connects to the helper, waits for stdin to close
//                                   (CI fails an update meanwhile), then runs the app's
//                                   post-rollback recovery on that same process
//    SwanBar --legacy-cleanup     removes swanbar.conf older versions left in Homebrew's folder
//
//  Each exits 0 on success and 1 otherwise. They go through the same helper connection and
//  signature checks as the app.
//

import Foundation

nonisolated enum CommandLineMode {
    static func runIfRequested() {
        let arguments = Set(CommandLine.arguments.dropFirst())
        if arguments.contains("--engine-status") {
            exit(engineStatus())
        }
        if arguments.contains("--helper-self-test") {
            exit(helperSelfTest())
        }
        if arguments.contains("--post-update-recovery") {
            exit(postUpdateRecovery())
        }
        if arguments.contains("--legacy-cleanup") {
            exit(legacyCleanup())
        }
    }

    private static func engineStatus() -> Int32 {
        let state = EngineSetup.state()
        print("engine: \(state)")
        guard state == .ready else { return 1 }
        switch wait({ try await HelperClient.shared.status() }) {
        case .success(let status):
            print("engine id: \(status.engineID ?? "none")")
            print("charon running: \(status.charonRunning)")
            status.integrityProblems.forEach { print("integrity: \($0)") }
            status.portConflicts.forEach { print("port conflict: \($0)") }
            return status.integrityProblems.isEmpty ? 0 : 1
        case .failure(let error):
            print("helper: \(error)")
            return 1
        }
    }

    private static func helperSelfTest() -> Int32 {
        let state = EngineSetup.state()
        guard state == .ready else {
            print("engine: \(state)")
            return 1
        }
        switch wait({ try await HelperClient.shared.selfTest() }) {
        case .success(let report):
            print(report)
            return 0
        case .failure(let error):
            print("self-test failed: \(error)")
            return 1
        }
    }

    /// Holds a connection opened before a failed update, then proves this
    /// same process reconnects after rollback without a restart.
    private static func postUpdateRecovery() -> Int32 {
        switch wait({ try await HelperClient.shared.status() }) {
        case .success:
            print("connected")
            fflush(stdout)
        case .failure(let error):
            print("helper: \(error)")
            return 1
        }
        _ = FileHandle.standardInput.readDataToEndOfFile()
        switch wait({ try await OTAPostRollbackRecovery.live().run() }) {
        case .success(let outcome):
            print("recovery: \(outcome)")
            if case .recovered = outcome { return 0 }
            return 1
        case .failure(let error):
            print("recovery failed: \(error)")
            return 1
        }
    }

    private static func legacyCleanup() -> Int32 {
        let legacy = LegacyStrongSwan()
        let failed = legacy.removeLeftoverConnectionConfigs()
        failed.forEach { print("not removed: \($0)") }
        return failed.isEmpty ? 0 : 1
    }

    /// Runs async work from the synchronous start of the process. Nothing in it needs the
    /// main actor, so blocking the main thread here can't deadlock.
    private static func wait<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
        let box = ResultBox<T>()
        Task.detached {
            do {
                box.result = .success(try await work())
            } catch {
                box.result = .failure(error)
            }
            box.semaphore.signal()
        }
        box.semaphore.wait()
        return box.result
    }

    /// Written once by the task before it signals, read once after the wait.
    private final class ResultBox<T>: @unchecked Sendable {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<T, Error> = .failure(CancellationError())
    }
}
