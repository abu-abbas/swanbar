//
//  ProcessRunner.swift
//  SwanBar
//
//  Shared by the app and the privileged helper.
//

import Foundation

public nonisolated enum ProcessRunnerError: Error, CustomStringConvertible {
    case timedOut(command: String, seconds: Int)
    case failed(command: String, exitCode: Int32, output: String)

    public var description: String {
        switch self {
        case .timedOut(let command, let seconds):
            return "\(command) didn't finish within \(seconds) seconds and was stopped"
        case .failed(let command, let exitCode, let output):
            return "\(command) failed (exit \(exitCode))" + (output.isEmpty ? "" : ": \(output)")
        }
    }
}

public nonisolated struct ProcessResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    /// Everything for a human to read (error messages, logs).
    public var combinedOutput: String {
        stderr.isEmpty ? stdout : stdout + (stdout.isEmpty ? "" : "\n") + stderr
    }
}

/// Runs a command by absolute path with an argument array (never through a shell).
public nonisolated enum ProcessRunner {
    /// stdout and stderr are captured on separate pipes and drained at the same time, so a
    /// command that fills one pipe's buffer while we wait on the other can't deadlock, and a
    /// command that hangs is stopped after `timeout` seconds instead of blocking forever.
    /// `environment` replaces the inherited one when given. Each stream keeps at most
    /// `outputLimit` bytes; the rest is read and dropped, so a chatty command can't grow
    /// the app's or the helper's memory without bound.
    public static let defaultOutputLimit = 4 << 20

    public static func run(_ executablePath: String, _ arguments: [String], timeout: TimeInterval = 30, environment: [String: String]? = nil, outputLimit: Int = defaultOutputLimit, cancellation: (@Sendable () -> Bool)? = nil, terminationGrace: TimeInterval = 2) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        let stdout = PipeReader(stdoutPipe.fileHandleForReading, limit: outputLimit)
        let stderr = PipeReader(stderrPipe.fileHandleForReading, limit: outputLimit)
        try process.run()

        let deadline = DispatchTime.now() + timeout
        var finished = false
        repeat {
            let next = cancellation == nil ? deadline : min(deadline, .now() + .milliseconds(100))
            finished = exited.wait(timeout: next) == .success
        } while !finished && DispatchTime.now() < deadline && cancellation?() != true

        if !finished {
            process.terminate()
            if exited.wait(timeout: .now() + terminationGrace) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + terminationGrace)
            }
            stdout.finish(waitingUpTo: min(1, terminationGrace))
            stderr.finish(waitingUpTo: min(1, terminationGrace))
            if cancellation?() == true { throw CancellationError() }
            throw ProcessRunnerError.timedOut(command: commandName(executablePath, arguments), seconds: Int(timeout))
        }
        // A child the command left running can keep the pipe open; don't wait on it forever.
        let stdoutData = stdout.finish(waitingUpTo: 5)
        let stderrData = stderr.finish(waitingUpTo: 5)
        return ProcessResult(
            exitCode: process.terminationStatus,
            stdout: String(data: stdoutData, encoding: .utf8) ?? "",
            stderr: String(data: stderrData, encoding: .utf8) ?? ""
        )
    }

    /// Like `run`, but a non-zero exit status is an error instead of something every caller
    /// has to remember to check. Returns the combined output.
    @discardableResult
    public static func runChecked(_ executablePath: String, _ arguments: [String], timeout: TimeInterval = 30, environment: [String: String]? = nil) throws -> String {
        let result = try run(executablePath, arguments, timeout: timeout, environment: environment)
        let output = result.combinedOutput
        guard result.exitCode == 0 else {
            throw ProcessRunnerError.failed(
                command: commandName(executablePath, arguments),
                exitCode: result.exitCode,
                output: output.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return output
    }

    /// The command and its first argument, e.g. "swanctl --initiate", for error messages.
    public static func commandName(_ executablePath: String, _ arguments: [String]) -> String {
        ([URL(fileURLWithPath: executablePath).lastPathComponent] + arguments.prefix(1)).joined(separator: " ")
    }
}

/// Drains a pipe on a background queue so reading it never blocks reading another one.
/// Keeps the first `limit` bytes and drops the rest while still draining, so the writer
/// never blocks on a full pipe.
nonisolated final class PipeReader: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var data = Data()
    private var droppedBytes = 0

    init(_ handle: FileHandle, limit: Int) {
        DispatchQueue.global(qos: .utility).async { [self] in
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                lock.lock()
                let room = max(0, limit - data.count)
                if room > 0 { data.append(chunk.prefix(room)) }
                droppedBytes += max(0, chunk.count - room)
                lock.unlock()
            }
            done.signal()
        }
    }

    /// Returns what was read, waiting up to `seconds` for the writer to close the pipe.
    @discardableResult
    func finish(waitingUpTo seconds: TimeInterval) -> Data {
        _ = done.wait(timeout: .now() + seconds)
        lock.lock()
        defer { lock.unlock() }
        guard droppedBytes > 0 else { return data }
        return data + Data("\n[\(droppedBytes) more bytes of output dropped]\n".utf8)
    }
}
