//
//  HelperProtocol.swift
//  SwanBar
//
//  The XPC interface between SwanBar and its privileged helper. Shared by both targets.
//  The helper only offers these narrow operations; the app never gets the VICI socket,
//  /etc/resolver or the engine directory itself.
//

import Foundation

/// Where the privileged parts of SwanBar live. Everything under `root` is owned by
/// root:wheel and not writable by anyone else.
public nonisolated enum PrivilegedPaths {
    public static let machServiceName = "io.github.abu-abbas.SwanBar.helper"
    public static let charonLabel = "io.github.abu-abbas.SwanBar.charon"
    public static let appBundleIdentifier = "io.github.abu-abbas.SwanBar"
    /// Raised when the XPC interface changes, so the app knows to reinstall the helper.
    public static let protocolVersion = 3

    public static let root = "/Library/SwanBar"
    public static let engineVersions = "\(root)/engine/versions"
    public static let engineCurrent = "\(root)/engine/current"
    public static let config = "\(root)/config"
    /// root:wheel 0700: charon's VICI socket and the short-lived connection config.
    public static let state = "\(root)/state"
    /// root:wheel 0700: where updates are staged and verified (used by the updater).
    public static let updates = "\(root)/updates"
    public static let viciSocket = "\(state)/charon.vici"
    public static let connectionConfig = "\(state)/swanbar.conf"
    /// cdhash of the one SwanBar.app build the helper accepts connections from.
    public static let trustedClient = "\(config)/trusted-client"
    /// The engine's list of charon plugins SwanBar needs, one per line.
    public static let requiredPlugins = "\(engineCurrent)/share/required-plugins"
    /// Signing identifier the helper is signed with (checked by the app).
    public static let helperSigningIdentifier = machServiceName

    public static let helperExecutable = "/Library/PrivilegedHelperTools/\(machServiceName)"
    public static let helperPlist = "/Library/LaunchDaemons/\(machServiceName).plist"
    public static let charonPlist = "/Library/LaunchDaemons/\(charonLabel).plist"
    public static let installedApp = "/Applications/SwanBar.app"

    public static func swanctl(in engine: String = engineCurrent) -> String { "\(engine)/sbin/swanctl" }
    public static func charon(in engine: String = engineCurrent) -> String { "\(engine)/libexec/ipsec/charon" }
}

/// Raised to the app when a helper call fails; `message` is ready to show.
public nonisolated struct HelperFailure: Error, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Every reply carries an error message (nil on success) so failures reach the UI
/// instead of being swallowed.
@objc(SwanBarHelperProtocol)
public nonisolated protocol SwanBarHelperProtocol {
    /// Helper version, engine ID and whether charon is running, as JSON (`HelperStatus`).
    func status(reply: @escaping (Data?, String?) -> Void)

    /// Confirms startup of the new trusted app and runs a privileged engine health check.
    func confirmOTAStartup(transaction: String, reply: @escaping (String?) -> Void)

    /// Confirms startup of the trusted candidate when it was opened without the
    /// coordinator's launch argument (Finder, Dock, or macOS after Open Anyway).
    /// The helper requires the candidate's CDHash, a transaction awaiting health,
    /// and the macOS user who authorized that transaction.
    func confirmPendingOTAStartup(reply: @escaping (String?) -> Void)

    /// Loads the profile (JSON-encoded `VPNProfile`) with its secrets into charon and brings
    /// the tunnel up. Replies with the DNS servers the gateway pushed.
    func connect(profile: Data, psk: String, xauthPassword: String, reply: @escaping ([String]?, String?) -> Void)

    /// Takes the tunnel down (SAs, policies, routes and virtual IP go with it), removes
    /// SwanBar's split DNS files, then stops charon, which drops every credential it held.
    /// Replies with what couldn't be cleaned up, or nil.
    func disconnect(connectionName: String, reply: @escaping (String?) -> Void)

    /// `swanctl --list-sas` output for the connection, or nil when charon isn't running.
    func listSAs(connectionName: String, reply: @escaping (String?, String?) -> Void)

    /// Replies with the domains that couldn't be set up.
    func applySplitDNS(domains: [String], servers: [String], reply: @escaping ([String]) -> Void)

    /// Replies with the resolver files that couldn't be removed.
    func removeSplitDNS(reply: @escaping ([String]) -> Void)

    /// When no tunnel is up: stops charon and removes leftover split DNS files and config.
    func cleanUpStaleState(connectionName: String, reply: @escaping (String?) -> Void)

    /// SAs and policies for the diagnostic log.
    func diagnostics(connectionName: String, reply: @escaping (String) -> Void)

    /// Starts charon, checks it answers on VICI, runs the installed engine, loaded every
    /// plugin SwanBar needs and opened nothing outside the engine, and stops it again (used
    /// by CI and by Settings' "Check engine").
    func selfTest(reply: @escaping (String?, String?) -> Void)
}

/// The XPC interface, with the element types of the array arguments spelled out so both
/// sides decode exactly what they expect.
public nonisolated enum SwanBarHelperInterface {
    public static func make() -> NSXPCInterface {
        let interface = NSXPCInterface(with: SwanBarHelperProtocol.self)
        let strings = NSSet(array: [NSArray.self, NSString.self]) as! Set<AnyHashable>
        interface.setClasses(strings, for: #selector(SwanBarHelperProtocol.connect(profile:psk:xauthPassword:reply:)), argumentIndex: 0, ofReply: true)
        interface.setClasses(strings, for: #selector(SwanBarHelperProtocol.applySplitDNS(domains:servers:reply:)), argumentIndex: 0, ofReply: false)
        interface.setClasses(strings, for: #selector(SwanBarHelperProtocol.applySplitDNS(domains:servers:reply:)), argumentIndex: 1, ofReply: false)
        interface.setClasses(strings, for: #selector(SwanBarHelperProtocol.applySplitDNS(domains:servers:reply:)), argumentIndex: 0, ofReply: true)
        interface.setClasses(strings, for: #selector(SwanBarHelperProtocol.removeSplitDNS(reply:)), argumentIndex: 0, ofReply: true)
        return interface
    }
}

public nonisolated struct HelperStatus: Codable, Equatable, Sendable {
    public var helperVersion: String
    public var engineID: String?
    public var charonRunning: Bool
    /// Problems found checking ownership, permissions and ACLs of the privileged install.
    public var integrityProblems: [String]
    /// Other programs holding UDP 500/4500 (e.g. a Homebrew charon), which would keep
    /// SwanBar's charon from negotiating.
    public var portConflicts: [String]

    public init(helperVersion: String, engineID: String?, charonRunning: Bool, integrityProblems: [String], portConflicts: [String]) {
        self.helperVersion = helperVersion
        self.engineID = engineID
        self.charonRunning = charonRunning
        self.integrityProblems = integrityProblems
        self.portConflicts = portConflicts
    }
}
