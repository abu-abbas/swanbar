//
//  ConnectFailure.swift
//  SwanBar
//
//  Shared by the app and its tests. Turns the output of a failed `swanctl --initiate`
//  into one short sentence for the popover, and keeps the full log for the details view.
//

import Foundation

/// What a failed connect attempt came down to, read from charon's log as swanctl printed it.
public nonisolated struct ConnectFailure: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable, CaseIterable {
        /// No packet ever came back from the gateway.
        case gatewayNotResponding
        /// The gateway answered but turned down the Phase 1 proposals.
        case phase1ProposalRejected
        /// The gateway's hash didn't match: the pre-shared key or the local ID is wrong.
        case preSharedKeyMismatch
        /// Phase 1 worked, XAuth didn't.
        case xauthRejected
        /// Login worked, then the gateway never answered the request for an IP address.
        case noAddressAnswer
        /// Login worked and the gateway answered the request, but without an IP address.
        case noAddressAssigned
        /// Login and address worked, then the gateway refused the tunnel (Phase 2).
        case tunnelRejected
        /// Login and address worked, then the tunnel wasn't up before swanctl gave up.
        case tunnelTimedOut
        /// The output is from swanctl, but none of the above fits.
        case unrecognized
    }

    public let kind: Kind
    /// The full text of the error, unchanged, for the details view and Copy.
    public let details: String

    /// One or two short sentences for the popover. Never contains the log, a username or
    /// an address.
    public var summary: String {
        switch kind {
        case .gatewayNotResponding:
            return "The gateway didn't answer. Check the gateway address and your internet connection, then try again."
        case .phase1ProposalRejected:
            return "The gateway rejected the Phase 1 settings. Check the Phase 1 proposals with your VPN admin."
        case .preSharedKeyMismatch:
            return "The gateway didn't accept the pre-shared key. Check the PSK and Local ID in Settings."
        case .xauthRejected:
            return "The gateway rejected the username or password. Check them in Settings, then try again."
        case .noAddressAnswer:
            return "Signed in, but the gateway didn't assign an IP address. Try again in a minute. If it keeps failing, check for another active session for this account or ask your VPN admin."
        case .noAddressAssigned:
            return "Signed in, but the gateway answered without an IP address. Ask your VPN admin to check the address pool for this account."
        case .tunnelRejected:
            return "Signed in, but the gateway refused the tunnel. Check the Phase 2 proposals and remote subnets in Settings."
        case .tunnelTimedOut:
            return "Signed in, but the tunnel wasn't set up in time. Try again. If it keeps failing, check the Phase 2 settings."
        case .unrecognized:
            return "Couldn't connect. Open Error Details for the engine log."
        }
    }

    /// Reads a connect error. Returns nil when the text isn't swanctl's initiate output
    /// (a helper or Keychain message, for example): that text is already short and is
    /// shown as it is.
    public static func analyze(_ errorText: String) -> ConnectFailure? {
        let lines = errorText.split(whereSeparator: \.isNewline).map(String.init)
        guard isInitiateOutput(errorText, lines: lines) else { return nil }
        return ConnectFailure(kind: kind(of: lines), details: errorText)
    }

    private static func isInitiateOutput(_ text: String, lines: [String]) -> Bool {
        if text.contains("swanctl --initiate failed") { return true }
        // charon's log lines as swanctl prints them: "[IKE] ...", "[ENC] ...", "[NET] ...".
        let tagged = lines.filter { $0.range(of: #"^\s*(?:swanctl[^:]*:\s*)?\[(?:IKE|ENC|NET|CFG|KNL|LIB|CHD|JOB|MGR)\] "#,
                                             options: .regularExpression) != nil }
        return tagged.count >= 2
    }

    private static func kind(of lines: [String]) -> Kind {
        func has(_ needle: String) -> Bool { lines.contains { $0.contains(needle) } }
        func index(where match: (String) -> Bool) -> Int? { lines.firstIndex(where: match) }

        let ikeEstablished = lines.contains { $0.contains("IKE_SA ") && $0.contains(" established between ") }
        let xauthSucceeded = lines.contains { $0.contains("XAuth authentication of ") && $0.hasSuffix(" successful") }
        let xauthFailed = lines.contains { $0.contains("XAuth authentication of ") && $0.hasSuffix(" failed") }

        if !ikeEstablished {
            if xauthFailed { return .xauthRejected }
            if has("calculated HASH does not match HASH payload")
                || has("AUTHENTICATION_FAILED") || has("INVALID_HASH_INFORMATION") {
                return .preSharedKeyMismatch
            }
            if has("NO_PROPOSAL_CHOSEN") || has("no matching proposal found") {
                return .phase1ProposalRejected
            }
            // Only our own packets: nothing came back from the gateway.
            if !has("received packet: from") { return .gatewayNotResponding }
            return .unrecognized
        }

        if xauthFailed && !xauthSucceeded { return .xauthRejected }

        // Mode-config (pull): we ask for an address with CPRQ(ADDR ...), the gateway
        // answers with CPRP(...), and charon installs the address it got.
        let addressRequest = index { line in
            line.contains("generating TRANSACTION request") && line.contains("CPRQ(") && line.contains("ADDR")
        }
        let installedAddress = has("installing new virtual IP")
        if let addressRequest, !installedAddress {
            let answered = lines[(addressRequest + 1)...].contains { line in
                line.contains("parsed TRANSACTION response") && line.contains("CPRP(")
            }
            return answered ? .noAddressAssigned : .noAddressAnswer
        }

        // Phase 2 (Quick Mode) refused by the gateway.
        if has("NO_PROPOSAL_CHOSEN") || has("INVALID_ID_INFORMATION") || has("TS_UNACCEPTABLE")
            || has("no matching proposal found")
            || lines.contains(where: { $0.contains("establishing CHILD_SA") && $0.hasSuffix("failed") }) {
            return .tunnelRejected
        }
        if has("not established after") { return .tunnelTimedOut }
        return .unrecognized
    }
}

/// What the popover shows for an error: a message short enough for the banner, and, when
/// the error had more to say, the full text for Error Details. A long error must never be
/// put in the banner whole: it grows the popover past the screen and hides Quit.
public nonisolated struct ErrorPresentation: Equatable, Sendable {
    public let message: String
    /// The full text when the banner shows less than all of it; nil when it shows it all.
    public let details: String?

    public static let maxInlineCharacters = 240
    public static let maxInlineLines = 3
    static let truncatedFirstLineCharacters = 160

    /// `prefix` (for example "Couldn't disconnect: ") goes in front of a short error, or of
    /// the shortened first line of a long one, but not in front of a recognized swanctl
    /// failure, whose summary is a sentence of its own.
    public static func make(_ errorText: String, prefix: String = "") -> ErrorPresentation {
        if let failure = ConnectFailure.analyze(errorText) {
            return ErrorPresentation(message: failure.summary, details: failure.details)
        }
        let text = errorText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = text.split(whereSeparator: \.isNewline)
        if text.count <= maxInlineCharacters && lines.count <= maxInlineLines {
            return ErrorPresentation(message: prefix + text, details: nil)
        }
        let first = String(lines.first ?? "")
        let shortened = first.count > truncatedFirstLineCharacters
            ? String(first.prefix(truncatedFirstLineCharacters)).trimmingCharacters(in: .whitespaces) + "…"
            : first
        return ErrorPresentation(message: prefix + shortened + " Open Error Details for the rest.", details: errorText)
    }
}
