import Foundation
import XCTest
@testable import SwanBarCore

final class OTAArchiveTests: XCTestCase {
    // Generated with tools/pack-ota.py from SwanBar.app/Contents/Info.plist.
    private let fixture = Data(base64Encoded:
        "UEsDBBQAAAAAAAAAIQDuQOUFBwAAAAcAAAAfAAAAU3dhbkJhci5hcHAvQ29udGVudHMvSW5mby5wbGlzdGZpeHR1cmVQSwECFAMUAAAAAAAAACEA7kDlBQcAAAAHAAAAHwAAAAAAAAAAAAAApIEAAAAAU3dhbkJhci5hcHAvQ29udGVudHMvSW5mby5wbGlzdFBLBQYAAAAAAQABAE0AAABEAAAAAAA="
    )!

    func testExtractsStoredRegularFile() throws {
        try withArchive(fixture) { archive, destination in
            try OTAArchive.extract(archive, into: destination)
            let plist = destination.appendingPathComponent("SwanBar.app/Contents/Info.plist")
            XCTAssertEqual(try String(contentsOf: plist, encoding: .utf8), "fixture")
            let directory = try FileManager.default.attributesOfItem(atPath: plist.deletingLastPathComponent().path)
            let file = try FileManager.default.attributesOfItem(atPath: plist.path)
            XCTAssertEqual(directory[.posixPermissions] as? Int, 0o755)
            XCTAssertEqual(file[.posixPermissions] as? Int, 0o644)
        }
    }

    func testRejectsTraversalBeforeWriting() throws {
        var archive = fixture
        let path = Data("SwanBar.app/Contents/Info.plist".utf8)
        let traversal = Data("SwanBar.app/Contents/../x.plist".utf8)
        XCTAssertEqual(path.count, traversal.count)
        let range = try XCTUnwrap(archive.range(of: path))
        archive.replaceSubrange(range, with: traversal)
        try assertRejected(archive, as: .unsafePath)
    }

    func testRejectsSymlinkModeAndTrailingBytesBeforeWriting() throws {
        var archive = fixture
        // Central-directory Unix mode, high byte. 0xa1 identifies a symbolic link.
        archive[68 + 41] = 0xa1
        try assertRejected(archive, as: .invalidArchive)
        try assertRejected(fixture + Data([0]), as: .invalidArchive)
    }

    private func assertRejected(_ bytes: Data, as reason: OTAArchive.ArchiveError) throws {
        try withArchive(bytes) { archive, destination in
            XCTAssertThrowsError(try OTAArchive.extract(archive, into: destination)) {
                XCTAssertEqual($0 as? OTAArchive.ArchiveError, reason)
            }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        }
    }

    private func withArchive(_ bytes: Data, _ body: (FileHandle, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let staging = root.appendingPathComponent("staging")
        try FileManager.default.createDirectory(
            at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("archive.zip")
        try bytes.write(to: source)
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        try body(file, staging)
    }
}
