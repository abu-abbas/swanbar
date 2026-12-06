//
//  ProcessRunnerTests.swift
//  SwanBarTests
//

import Foundation
import XCTest
@testable import SwanBarCore

final class ProcessRunnerTests: XCTestCase {
    func testCapturesBothStreams() throws {
        let result = try ProcessRunner.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"])
        XCTAssertEqual(result.exitCode, 3)
        XCTAssertEqual(result.stdout, "out\n")
        XCTAssertEqual(result.stderr, "err\n")
    }

    func testCapsOutputButDrainsTheRest() throws {
        // 1 MiB of output with a 64 KiB cap: the command must still finish (not block on a
        // full pipe) and only the cap is kept.
        let result = try ProcessRunner.run("/bin/sh", ["-c", "head -c 1048576 /dev/zero | tr '\\0' a"], timeout: 30, outputLimit: 65_536)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.stdout.hasPrefix(String(repeating: "a", count: 65_536)))
        XCTAssertTrue(result.stdout.contains("more bytes of output dropped"))
        XCTAssertLessThan(result.stdout.utf8.count, 65_536 + 100)
    }

    func testTimesOut() {
        XCTAssertThrowsError(try ProcessRunner.run("/bin/sleep", ["10"], timeout: 1)) { error in
            guard case ProcessRunnerError.timedOut = error else { return XCTFail("\(error)") }
        }
    }

    func testCancellationTerminatesBoundedProcess() {
        XCTAssertThrowsError(try ProcessRunner.run("/bin/sleep", ["10"], timeout: 2, cancellation: { true })) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testRunCheckedThrowsOnFailure() {
        XCTAssertThrowsError(try ProcessRunner.runChecked("/usr/bin/false", []))
    }
}
