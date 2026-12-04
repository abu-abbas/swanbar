//
//  SplitDNSTests.swift
//  SwanBarTests
//

import Foundation
import XCTest
@testable import SwanBarCore

final class SplitDNSTests: XCTestCase {
    private var temp: TempDirectory!
    private var dns: SplitDNS!

    override func setUpWithError() throws {
        temp = try TempDirectory()
        dns = SplitDNS(directory: temp.path)
    }

    override func tearDown() {
        temp.remove()
    }

    func testWritesMarkedFilesAndRemovesOnlyThose() throws {
        let foreign = try temp.file("other.example", "nameserver 192.0.2.1\n")
        XCTAssertEqual(dns.apply(domains: ["corp.example", "Lab.Example"], servers: ["10.0.0.53", "not-an-ip"]), [])
        let written = try String(contentsOfFile: temp.url.appendingPathComponent("corp.example").path, encoding: .utf8)
        XCTAssertEqual(written, "\(SplitDNS.marker)\nnameserver 10.0.0.53\n")
        XCTAssertEqual(dns.managedDomains(), ["corp.example", "lab.example"])

        XCTAssertEqual(dns.removeAll(), [])
        XCTAssertEqual(dns.managedDomains(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign))
    }

    func testLeavesAnotherToolsFileAlone() throws {
        let foreign = try temp.file("corp.example", "nameserver 192.0.2.1\n")
        XCTAssertEqual(dns.apply(domains: ["corp.example"], servers: ["10.0.0.53"]), ["corp.example"])
        XCTAssertEqual(try String(contentsOfFile: foreign, encoding: .utf8), "nameserver 192.0.2.1\n")
    }

    func testRejectsInvalidDomainsAndServers() {
        XCTAssertEqual(dns.apply(domains: ["../etc/passwd"], servers: ["10.0.0.53"]), ["../etc/passwd"])
        XCTAssertEqual(dns.apply(domains: ["corp.example"], servers: ["nope"]), ["corp.example"])
        XCTAssertTrue(SplitDNS.isValidServer("fd00::53"))
        XCTAssertFalse(SplitDNS.isValidServer("10.0.0.53; rm -rf /"))
    }

    func testDoesNotWriteThroughASymlink() throws {
        let target = try temp.file("target", "keep\n")
        try FileManager.default.createSymbolicLink(atPath: temp.url.appendingPathComponent("corp.example").path, withDestinationPath: target)
        XCTAssertEqual(dns.apply(domains: ["corp.example"], servers: ["10.0.0.53"]), ["corp.example"])
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "keep\n")
    }
}
