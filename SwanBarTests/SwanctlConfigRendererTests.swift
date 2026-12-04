//
//  SwanctlConfigRendererTests.swift
//  SwanBarTests
//
//  Run with `swift test` from the repository root.
//

import Foundation
import XCTest
@testable import SwanBarCore

final class SwanctlConfigRendererTests: XCTestCase {
    private func makeProfile() -> VPNProfile {
        var profile = VPNProfile.default
        profile.connectionName = "swanbar-test"
        profile.gateway = "vpn.example.com"
        profile.xauthUsername = "alice"
        return profile
    }

    private func base64(_ value: String) -> String {
        "0s" + Data(value.utf8).base64EncodedString()
    }

    func testRendersValidProfile() throws {
        let config = try SwanctlConfigRenderer.render(profile: makeProfile(), psk: "psk", xauthPassword: "pass")
        XCTAssertTrue(config.contains("    swanbar-test {\n"))
        XCTAssertTrue(config.contains("remote_addrs = vpn.example.com\n"))
        XCTAssertTrue(config.contains("proposals = aes128-sha256-modp2048, aes256-sha256-modp2048\n"))
        XCTAssertTrue(config.contains("remote_ts = 0.0.0.0/0\n"))
        XCTAssertTrue(config.contains("id = \"alice\"\n"))
        XCTAssertTrue(config.contains("secret = \(base64("psk"))\n"))
        XCTAssertTrue(config.contains("secret = \(base64("pass"))\n"))
    }

    func testSecretsAreBase64EncodedWhateverTheyContain() throws {
        let psk = "p\"s}k\n}\nsecrets {\\"
        let password = "pä$$ \"word\" #"
        let config = try SwanctlConfigRenderer.render(profile: makeProfile(), psk: psk, xauthPassword: password)
        XCTAssertTrue(config.contains("secret = \(base64(psk))\n"))
        XCTAssertTrue(config.contains("secret = \(base64(password))\n"))
        XCTAssertFalse(config.contains("s}k"))
        XCTAssertFalse(config.contains("word"))
        // Only the two secrets sections the renderer writes, nothing injected.
        XCTAssertEqual(config.components(separatedBy: "secrets {").count, 2)
    }

    func testIdentityIsQuotedAndEscaped() throws {
        var profile = makeProfile()
        profile.xauthUsername = #"a"b\c d"#
        profile.localID = "group@example.com"
        let config = try SwanctlConfigRenderer.render(profile: profile, psk: "psk", xauthPassword: "pass")
        XCTAssertTrue(config.contains(#"id = "a\"b\\c d""# + "\n"))
        XCTAssertTrue(config.contains(#"id = "group@example.com""# + "\n"))
    }

    func testBlankLocalIDFallsBackToUsername() throws {
        var profile = makeProfile()
        profile.localID = "   "
        let config = try SwanctlConfigRenderer.render(profile: profile, psk: "psk", xauthPassword: "pass")
        XCTAssertEqual(config.components(separatedBy: "id = \"alice\"\n").count, 3)
    }

    func testSurroundingWhitespaceIsTrimmed() throws {
        var profile = makeProfile()
        profile.gateway = " vpn.example.com "
        let config = try SwanctlConfigRenderer.render(profile: profile, psk: "psk", xauthPassword: "pass")
        XCTAssertTrue(config.contains("remote_addrs = vpn.example.com\n"))
    }

    func testAcceptsIPv6GatewayAndPortSelector() throws {
        var profile = makeProfile()
        profile.gateway = "2001:db8::1"
        profile.remoteTrafficSelectors = ["10.0.0.0/8", "192.168.1.0/24[tcp/443]"]
        let config = try SwanctlConfigRenderer.render(profile: profile, psk: "psk", xauthPassword: "pass")
        XCTAssertTrue(config.contains("remote_addrs = 2001:db8::1\n"))
        XCTAssertTrue(config.contains("remote_ts = 10.0.0.0/8, 192.168.1.0/24[tcp/443]\n"))
    }

    func testRejectsInjectionInPlainFields() {
        let injections = ["vpn.example.com\n}\nsecrets {", "a b", "a,b", "a=b", "a{", "a\"b", "a#b", "-x"]
        for value in injections {
            var profile = makeProfile()
            profile.gateway = value
            assertInvalid(profile, field: "Remote Gateway", value: value)

            profile = makeProfile()
            profile.connectionName = value
            assertInvalid(profile, field: "Connection name", value: value)

            profile = makeProfile()
            profile.ikeProposals = ["aes128-sha256-modp2048", value]
            assertInvalid(profile, field: "Phase 1 proposals", value: value)

            profile = makeProfile()
            profile.espProposals = [value]
            assertInvalid(profile, field: "Phase 2 proposals", value: value)

            profile = makeProfile()
            profile.remoteTrafficSelectors = [value]
            assertInvalid(profile, field: "Remote subnets", value: value)
        }
    }

    func testRejectsControlCharactersInIdentities() {
        var profile = makeProfile()
        profile.xauthUsername = "alice\n}"
        assertInvalid(profile, field: "XAuth username", value: profile.xauthUsername)

        profile = makeProfile()
        profile.localID = "id\r"
        assertInvalid(profile, field: "Local ID", value: profile.localID)
    }

    func testRejectsEmptyValues() {
        var profile = makeProfile()
        profile.xauthUsername = " "
        assertInvalid(profile, field: "XAuth username", value: "blank")

        profile = makeProfile()
        profile.remoteTrafficSelectors = []
        assertInvalid(profile, field: "Remote subnets", value: "empty list")

        profile = makeProfile()
        profile.ikeLifetimeSeconds = 0
        assertInvalid(profile, field: "Phase 1 key life", value: "0")

        XCTAssertThrowsError(try SwanctlConfigRenderer.render(profile: makeProfile(), psk: "", xauthPassword: "pass"))
        XCTAssertThrowsError(try SwanctlConfigRenderer.render(profile: makeProfile(), psk: "psk", xauthPassword: ""))
    }

    func testRejectsLegacyAlgorithmsUnlessAllowed() throws {
        let legacy: [(ike: [String], esp: [String], field: String)] = [
            (["3des-sha256-modp2048"], ["aes128-sha256"], "Phase 1 proposals"),
            (["aes128-md5-modp2048"], ["aes128-sha256"], "Phase 1 proposals"),
            (["aes128-sha256-modp1024"], ["aes128-sha256"], "Phase 1 proposals"),
            (["aes128-sha256-modp2048"], ["aes128-sha1"], "Phase 2 proposals"),
            (["aes128-sha256-modp2048"], ["aes256-sha256-modp768"], "Phase 2 proposals"),
        ]
        for case let (ike, esp, field) in legacy {
            var profile = makeProfile()
            profile.ikeProposals = ike
            profile.espProposals = esp
            assertInvalid(profile, field: field, value: (ike + esp).joined(separator: ", "))

            profile.allowLegacyAlgorithms = true
            XCTAssertNoThrow(try SwanctlConfigRenderer.render(profile: profile, psk: "psk", xauthPassword: "pass"))
        }
    }

    func testModernProposalsDontCountAsLegacy() {
        XCTAssertFalse(VPNProfile.containsLegacyAlgorithm(["aes256-sha256-modp2048", "aes128-sha512-ecp256", "aes256-sha384"]))
        XCTAssertFalse(VPNProfile.default.usesLegacyAlgorithms)
    }

    func testOlderSavedProfilesKeepTheirLegacyAlgorithms() throws {
        let saved = """
        {"id":"p1","displayName":"Office","connectionName":"swanbar","gateway":"vpn.example.com",
         "xauthUsername":"alice","ikeProposals":["aes128-sha256-modp2048"]}
        """
        let profile = try JSONDecoder().decode(VPNProfile.self, from: Data(saved.utf8))
        // Profiles from before espProposals existed connected with SHA-1 ESP.
        XCTAssertEqual(profile.espProposals, ["aes128-sha1-modp2048", "aes256-sha256-modp2048"])
        XCTAssertTrue(profile.allowLegacyAlgorithms)

        let modern = """
        {"id":"p2","displayName":"Office","connectionName":"swanbar","gateway":"vpn.example.com",
         "xauthUsername":"alice","ikeProposals":["aes128-sha256-modp2048"],"espProposals":["aes256-sha256"]}
        """
        XCTAssertFalse(try JSONDecoder().decode(VPNProfile.self, from: Data(modern.utf8)).allowLegacyAlgorithms)
    }

    private func assertInvalid(_ profile: VPNProfile, field: String, value: String, line: UInt = #line) {
        XCTAssertThrowsError(
            try SwanctlConfigRenderer.render(profile: profile, psk: "psk", xauthPassword: "pass"),
            "expected \(field) = \(value.debugDescription) to be rejected",
            line: line
        ) { error in
            guard case SwanctlConfigError.invalidField(let reportedField, _) = error else {
                return XCTFail("unexpected error \(error)", line: line)
            }
            XCTAssertEqual(reportedField, field, line: line)
        }
    }
}
