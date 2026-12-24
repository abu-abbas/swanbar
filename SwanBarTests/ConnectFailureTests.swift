//
//  ConnectFailureTests.swift
//  SwanBarTests
//

import Foundation
import XCTest
@testable import SwanBarCore

final class ConnectFailureTests: XCTestCase {
    /// A real failure from 23 December 2026 (issue #24), with documentation addresses and a
    /// placeholder username: Phase 1 and XAuth succeed, the gateway never answers the
    /// mode-config request for an address, and swanctl gives up after 20 s.
    static let modeConfigUnanswered = """
        swanctl --initiate failed (exit 1): [IKE] initiating Aggressive Mode IKE_SA swanbar[1] to 203.0.113.10
        [ENC] generating AGGRESSIVE request 0 [ SA KE No ID V V V V V ]
        [NET] sending packet: from 192.0.2.14[500] to 203.0.113.10[500] (538 bytes)
        [NET] received packet: from 203.0.113.10[500] to 192.0.2.14[500] (544 bytes)
        [ENC] parsed AGGRESSIVE response 0 [ FRAG(1) ]
        [ENC] received fragment #1, waiting for complete IKE message
        [NET] received packet: from 203.0.113.10[500] to 192.0.2.14[500] (132 bytes)
        [ENC] parsed AGGRESSIVE response 0 [ FRAG(2/2) ]
        [ENC] received fragment #2, reassembled fragmented IKE message (604 bytes)
        [NET] received packet: from 203.0.113.10[500] to 192.0.2.14[500] (604 bytes)
        [ENC] parsed AGGRESSIVE response 0 [ SA KE No ID HASH V NAT-D NAT-D V V V V V ]
        [IKE] received NAT-T (RFC 3947) vendor ID
        [IKE] received DPD vendor ID
        [IKE] received XAuth vendor ID
        [ENC] received unknown vendor ID: 82:99:03:17:57:a3:60:82:c6:a6:21:de:00:00:00:00
        [IKE] received FRAGMENTATION vendor ID
        [IKE] received FRAGMENTATION vendor ID
        [CFG] selected proposal: IKE:AES_CBC_128/HMAC_SHA2_256_128/PRF_HMAC_SHA2_256/MODP_2048
        [IKE] local host is behind NAT, sending keep alives
        [ENC] generating AGGRESSIVE request 0 [ HASH NAT-D NAT-D ]
        [NET] sending packet: from 192.0.2.14[4500] to 203.0.113.10[4500] (140 bytes)
        [NET] received packet: from 203.0.113.10[500] to 192.0.2.14[500] (132 bytes)
        [ENC] parsed AGGRESSIVE request 0 [ FRAG(2/2) ]
        [ENC] received fragment #2, waiting for complete IKE message
        [NET] received packet: from 203.0.113.10[500] to 192.0.2.14[500] (544 bytes)
        [ENC] parsed AGGRESSIVE request 0 [ FRAG(1) ]
        [ENC] received fragment #1, reassembled fragmented IKE message (604 bytes)
        [NET] received packet: from 203.0.113.10[500] to 192.0.2.14[500] (604 bytes)
        [IKE] received retransmit of response with ID 0, resending last request
        [NET] sending packet: from 192.0.2.14[4500] to 203.0.113.10[4500] (140 bytes)
        [NET] received packet: from 203.0.113.10[4500] to 192.0.2.14[4500] (108 bytes)
        [ENC] parsed INFORMATIONAL_V1 request 649400730 [ HASH N((24576)) ]
        [IKE] received (24576) notify
        [NET] received packet: from 203.0.113.10[4500] to 192.0.2.14[4500] (92 bytes)
        [ENC] parsed TRANSACTION request 452621381 [ HASH CPRQ(X_TYPE X_USER X_PWD) ]
        [ENC] generating TRANSACTION response 452621381 [ HASH CPRP(X_USER X_PWD) ]
        [NET] sending packet: from 192.0.2.14[4500] to 203.0.113.10[4500] (108 bytes)
        [NET] received packet: from 203.0.113.10[4500] to 192.0.2.14[4500] (92 bytes)
        [ENC] parsed TRANSACTION request 1554925107 [ HASH CPS(X_STATUS) ]
        [IKE] XAuth authentication of 'vpnuser' (myself) successful
        [IKE] IKE_SA swanbar[1] established between 192.0.2.14[vpnuser]...203.0.113.10[203.0.113.10]
        [IKE] scheduling rekeying in 78464s
        [IKE] maximum IKE_SA lifetime 87104s
        [ENC] generating TRANSACTION response 1554925107 [ HASH CPA(X_STATUS) ]
        [NET] sending packet: from 192.0.2.14[4500] to 203.0.113.10[4500] (92 bytes)
        [ENC] generating TRANSACTION request 467317426 [ HASH CPRQ(ADDR DNS) ]
        [NET] sending packet: from 192.0.2.14[4500] to 203.0.113.10[4500] (92 bytes)
        [IKE] sending retransmit 1 of request message ID 467317426, seq 3
        [NET] sending packet: from 192.0.2.14[4500] to 203.0.113.10[4500] (92 bytes)

        initiate failed: CHILD_SA 'net' not established after 20000ms
        """

    /// Everything up to and including the address request in the real log.
    private static var throughAddressRequest: String {
        let lines = modeConfigUnanswered.split(separator: "\n", omittingEmptySubsequences: false)
        let request = lines.firstIndex { $0.contains("CPRQ(ADDR DNS)") }!
        return lines[...request].joined(separator: "\n")
    }

    private static let phase1Start = """
        swanctl --initiate failed (exit 1): [IKE] initiating Aggressive Mode IKE_SA swanbar[1] to 203.0.113.10
        [ENC] generating AGGRESSIVE request 0 [ SA KE No ID V V V V V ]
        [NET] sending packet: from 192.0.2.14[500] to 203.0.113.10[500] (538 bytes)
        """

    private static let established = """
        \(phase1Start)
        [NET] received packet: from 203.0.113.10[500] to 192.0.2.14[500] (604 bytes)
        [ENC] parsed AGGRESSIVE response 0 [ SA KE No ID HASH V NAT-D NAT-D V V V V V ]
        [ENC] parsed TRANSACTION request 1554925107 [ HASH CPS(X_STATUS) ]
        [IKE] XAuth authentication of 'vpnuser' (myself) successful
        [IKE] IKE_SA swanbar[1] established between 192.0.2.14[vpnuser]...203.0.113.10[203.0.113.10]
        [ENC] generating TRANSACTION request 467317426 [ HASH CPRQ(ADDR DNS) ]
        [NET] sending packet: from 192.0.2.14[4500] to 203.0.113.10[4500] (92 bytes)
        [NET] received packet: from 203.0.113.10[4500] to 192.0.2.14[4500] (108 bytes)
        [ENC] parsed TRANSACTION response 467317426 [ HASH CPRP(ADDR DNS) ]
        [IKE] installing DNS server 198.51.100.53 via resolvconf
        [IKE] installing new virtual IP 198.51.100.14
        [ENC] generating QUICK_MODE request 2930128563 [ HASH SA No ID ID ]
        [NET] sending packet: from 192.0.2.14[4500] to 203.0.113.10[4500] (204 bytes)
        """

    func testRealModeConfigFailureSaysNoAddressWasAssigned() throws {
        let failure = try XCTUnwrap(ConnectFailure.analyze(Self.modeConfigUnanswered))
        XCTAssertEqual(failure.kind, .noAddressAnswer)
        XCTAssertTrue(failure.summary.hasPrefix("Signed in, but the gateway didn't assign an IP address."))
        XCTAssertEqual(failure.details, Self.modeConfigUnanswered, "the full log stays available unchanged")
    }

    func testSummaryIsShortAndLeaksNothingFromTheLog() throws {
        let failure = try XCTUnwrap(ConnectFailure.analyze(Self.modeConfigUnanswered))
        for kind in ConnectFailure.Kind.allCases {
            let summary = ConnectFailure(kind: kind, details: failure.details).summary
            XCTAssertLessThanOrEqual(summary.count, 200, "\(kind)")
            XCTAssertFalse(summary.contains("\n"), "\(kind)")
            for leak in ["vpnuser", "203.0.113.10", "192.0.2.14", "[IKE]", "CHILD_SA", "swanctl"] {
                XCTAssertFalse(summary.contains(leak), "\(kind) summary contains \(leak)")
            }
        }
    }

    func testGatewayAnsweredWithoutAnAddress() {
        let log = Self.throughAddressRequest + """

            [NET] received packet: from 203.0.113.10[4500] to 192.0.2.14[4500] (76 bytes)
            [ENC] parsed TRANSACTION response 467317426 [ HASH CPRP(DNS) ]

            initiate failed: CHILD_SA 'net' not established after 20000ms
            """
        XCTAssertEqual(ConnectFailure.analyze(log)?.kind, .noAddressAssigned)
    }

    func testGatewayNeverAnswers() {
        let log = Self.phase1Start + """

            [IKE] sending retransmit 1 of request message ID 0, seq 1
            [NET] sending packet: from 192.0.2.14[500] to 203.0.113.10[500] (538 bytes)
            [IKE] sending retransmit 2 of request message ID 0, seq 1
            [NET] sending packet: from 192.0.2.14[500] to 203.0.113.10[500] (538 bytes)

            initiate failed: CHILD_SA 'net' not established after 20000ms
            """
        XCTAssertEqual(ConnectFailure.analyze(log)?.kind, .gatewayNotResponding)
    }

    func testWrongPreSharedKey() {
        let log = Self.phase1Start + """

            [NET] received packet: from 203.0.113.10[500] to 192.0.2.14[500] (604 bytes)
            [ENC] parsed AGGRESSIVE response 0 [ SA KE No ID HASH V NAT-D NAT-D V V V V V ]
            [IKE] calculated HASH does not match HASH payload
            [ENC] generating INFORMATIONAL_V1 request 1960843523 [ N(AUTH_FAILED) ]
            initiate failed: establishing CHILD_SA 'net' failed
            """
        XCTAssertEqual(ConnectFailure.analyze(log)?.kind, .preSharedKeyMismatch)
    }

    func testPhase1ProposalsRejected() {
        let log = Self.phase1Start + """

            [NET] received packet: from 203.0.113.10[500] to 192.0.2.14[500] (40 bytes)
            [ENC] parsed INFORMATIONAL_V1 request 0 [ N(NO_PROP) ]
            [IKE] received NO_PROPOSAL_CHOSEN error notify
            initiate failed: establishing CHILD_SA 'net' failed
            """
        XCTAssertEqual(ConnectFailure.analyze(log)?.kind, .phase1ProposalRejected)
    }

    func testXAuthRejected() {
        let log = Self.phase1Start + """

            [NET] received packet: from 203.0.113.10[500] to 192.0.2.14[500] (604 bytes)
            [ENC] parsed AGGRESSIVE response 0 [ SA KE No ID HASH V NAT-D NAT-D V V V V V ]
            [ENC] parsed TRANSACTION request 452621381 [ HASH CPRQ(X_TYPE X_USER X_PWD) ]
            [ENC] generating TRANSACTION response 452621381 [ HASH CPRP(X_USER X_PWD) ]
            [ENC] parsed TRANSACTION request 1554925107 [ HASH CPS(X_STATUS) ]
            [IKE] XAuth authentication of 'vpnuser' (myself) failed
            initiate failed: establishing CHILD_SA 'net' failed
            """
        XCTAssertEqual(ConnectFailure.analyze(log)?.kind, .xauthRejected)
    }

    func testTunnelRejectedAfterAddress() {
        let log = Self.established + """

            [NET] received packet: from 203.0.113.10[4500] to 192.0.2.14[4500] (92 bytes)
            [ENC] parsed INFORMATIONAL_V1 request 3542174402 [ HASH N(NO_PROP) ]
            [IKE] received NO_PROPOSAL_CHOSEN error notify
            initiate failed: establishing CHILD_SA 'net' failed
            """
        XCTAssertEqual(ConnectFailure.analyze(log)?.kind, .tunnelRejected)
    }

    func testTunnelTimedOutAfterAddress() {
        let log = Self.established + """

            [IKE] sending retransmit 1 of request message ID 2930128563, seq 4

            initiate failed: CHILD_SA 'net' not established after 20000ms
            """
        XCTAssertEqual(ConnectFailure.analyze(log)?.kind, .tunnelTimedOut)
    }

    func testUnknownSwanctlFailureStillGetsAShortSummary() throws {
        let failure = try XCTUnwrap(ConnectFailure.analyze("""
            swanctl --initiate failed (exit 1): [IKE] initiating Aggressive Mode IKE_SA swanbar[1] to 203.0.113.10
            [NET] received packet: from 203.0.113.10[500] to 192.0.2.14[500] (604 bytes)
            initiate failed: something new
            """))
        XCTAssertEqual(failure.kind, .unrecognized)
        XCTAssertEqual(failure.summary, "Couldn't connect. Open Error Details for the engine log.")
    }

    func testOtherErrorsAreLeftAsTheyAre() {
        XCTAssertNil(ConnectFailure.analyze("An existing VPN session is active. Disconnect it before connecting again."))
        XCTAssertNil(ConnectFailure.analyze("SwanBar's helper didn't answer"))
        XCTAssertNil(ConnectFailure.analyze("PSK/XAuth password not set in Settings yet"))
        XCTAssertNil(ConnectFailure.analyze("swanctl --initiate didn't finish within 40 seconds and was stopped"))
        XCTAssertNil(ConnectFailure.analyze("swanctl --load-all failed (exit 1): loading connection 'swanbar' failed"))
    }
}

final class ErrorPresentationTests: XCTestCase {
    func testRecognizedFailureShowsTheSummaryAndKeepsTheLog() {
        let presentation = ErrorPresentation.make(ConnectFailureTests.modeConfigUnanswered)
        XCTAssertTrue(presentation.message.hasPrefix("Signed in, but the gateway didn't assign an IP address."))
        XCTAssertEqual(presentation.details, ConnectFailureTests.modeConfigUnanswered)
    }

    func testShortErrorIsShownWholeWithoutDetails() {
        let presentation = ErrorPresentation.make("SwanBar's helper didn't answer", prefix: "Couldn't disconnect: ")
        XCTAssertEqual(presentation.message, "Couldn't disconnect: SwanBar's helper didn't answer")
        XCTAssertNil(presentation.details)
    }

    func testLongUnknownErrorIsCutToOneLineAndKeptForDetails() throws {
        let long = "swanctl --terminate failed (exit 1): " + String(repeating: "x", count: 400)
            + "\nsecond line\nthird line\nfourth line"
        let presentation = ErrorPresentation.make(long)
        XCTAssertLessThanOrEqual(presentation.message.count, ErrorPresentation.maxInlineCharacters)
        XCTAssertFalse(presentation.message.contains("\n"))
        XCTAssertTrue(presentation.message.hasSuffix("Open Error Details for the rest."))
        XCTAssertEqual(presentation.details, long)
    }

    func testManyShortLinesAlsoGoToDetails() {
        let lines = (1...6).map { "line \($0)" }.joined(separator: "\n")
        let presentation = ErrorPresentation.make(lines)
        XCTAssertEqual(presentation.message, "line 1 Open Error Details for the rest.")
        XCTAssertEqual(presentation.details, lines)
    }
}
