import XCTest
@testable import SwanBarCore

final class OTABaselineTests: XCTestCase {
    func testIncompleteRecordsFailClosed() throws {
        let hash = String(repeating: "a", count: 40)
        let record = "101\n2.1.0\n\(hash)\n"
        let baseline = try OTAPrivilegedStaging.Baseline(record: record)
        XCTAssertEqual(baseline.build, 101)
        XCTAssertEqual(baseline.version, "2.1.0")
        XCTAssertEqual(baseline.cdhash, hash)
        for length in 0..<record.count {
            XCTAssertThrowsError(try OTAPrivilegedStaging.Baseline(record: String(record.prefix(length))))
        }
    }
}
