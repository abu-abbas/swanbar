//
//  LegacyStrongSwan.swift
//  SwanBar
//
//  What older SwanBar versions left behind when they drove Homebrew's strongSwan, and what
//  of it still matters after moving to the bundled engine. Shared by the app (which asks
//  the user before anything running is stopped) and the helper (which refuses to connect
//  while another IKE daemon holds the VPN ports).
//
//  Nothing here runs Homebrew's code or changes Homebrew's files. The one thing removed is
//  swanbar.conf, which older SwanBar versions wrote into Homebrew's swanctl directory and
//  which can hold the PSK and XAuth password; only the copy owned by the current user is
//  removed, by the app, never by root.
//

import Darwin
import Foundation

public nonisolated struct LegacyStrongSwan: Sendable {
    /// Where Homebrew installs on Apple silicon and on Intel.
    public var homebrewPrefixes = ["/opt/homebrew", "/usr/local"]
    public var launchDaemonsDirectory = "/Library/LaunchDaemons"
    public var resolverDirectory = "/etc/resolver"
    /// The group older SwanBar versions gave /etc/resolver (admin).
    public var adminGroupID: gid_t = 80

    public init() {}

    /// Homebrew prefixes with strongSwan installed. Only reported; never uninstalled.
    public func installedFormulae() -> [String] {
        homebrewPrefixes.filter { FileManager.default.fileExists(atPath: "\($0)/opt/strongswan") }
    }

    /// Connection configs older SwanBar versions wrote for Homebrew's swanctl.
    public func leftoverConnectionConfigs() -> [String] {
        homebrewPrefixes
            .map { "\($0)/etc/swanctl/conf.d/swanbar.conf" }
            .filter { path in
                var info = stat()
                return lstat(path, &info) == 0
            }
    }

    /// Removes the leftover configs that are regular files owned by the current user.
    /// Returns those that couldn't be removed, or are owned by someone else.
    @discardableResult
    public func removeLeftoverConnectionConfigs() -> [String] {
        var failed: [String] = []
        for path in leftoverConnectionConfigs() {
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else {
                failed.append(path)
                continue
            }
            if unlink(path) != 0 { failed.append(path) }
        }
        return failed
    }

    /// True when Homebrew's strongSwan runs as a system service (`brew services`), which
    /// restarts its charon and so can't be migrated without the user stopping it.
    public var hasBrewService: Bool {
        FileManager.default.fileExists(atPath: "\(launchDaemonsDirectory)/homebrew.mxcl.strongswan.plist")
    }

    /// /etc/resolver still opened to the admin group the way older SwanBar versions did.
    public var resolverOpenedByOldSwanBar: Bool {
        var info = stat()
        guard lstat(resolverDirectory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        return info.st_uid == 0 && info.st_gid == adminGroupID && info.st_mode & 0o777 == 0o775
    }

    /// charon and starter processes that aren't SwanBar's own engine, by executable path.
    public func runningForeignEngines(ownRoot: String = PrivilegedPaths.root) -> [ForeignProcess] {
        ["charon", "starter"].flatMap { name -> [ForeignProcess] in
            guard let result = try? ProcessRunner.run("/usr/bin/pgrep", ["-x", name], timeout: 10) else { return [] }
            return result.stdout.split(whereSeparator: \.isNewline).compactMap { line in
                guard let pid = Int32(line.trimmingCharacters(in: .whitespaces)) else { return nil }
                let path = ProcessPath.of(pid) ?? ""
                return path.hasPrefix(ownRoot + "/") ? nil : ForeignProcess(pid: pid, name: name, path: path)
            }
        }
    }

    public struct ForeignProcess: Equatable, Sendable, CustomStringConvertible {
        public var pid: Int32
        public var name: String
        public var path: String
        public var description: String { "\(name) (pid \(pid)\(path.isEmpty ? "" : ", \(path)"))" }
    }

    /// Whether the user has anything from the Homebrew setup that the installer migrates.
    public var needsMigration: Bool {
        !runningForeignEngines().isEmpty || resolverOpenedByOldSwanBar || !leftoverConnectionConfigs().isEmpty
    }
}

/// A process's executable path from the kernel, not its (settable) name.
public nonisolated enum ProcessPath {
    public static func of(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }
}

/// Processes holding the IKE ports (UDP 500 and 4500).
public nonisolated enum IKEPortHolders {
    public struct Holder: Equatable, Sendable, CustomStringConvertible {
        public var pid: Int32
        public var command: String
        public var description: String { "\(command) (pid \(pid))" }
    }

    /// Parses `lsof -nP -iUDP:500 -iUDP:4500 -Fpc` output ("p123", "ccharon" lines).
    public static func parse(_ output: String) -> [Holder] {
        var holders: [Holder] = []
        var pid: Int32?
        for line in output.split(whereSeparator: \.isNewline) {
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            switch tag {
            case "p":
                pid = Int32(value)
            case "c":
                if let pid, !holders.contains(where: { $0.pid == pid }) {
                    holders.append(Holder(pid: pid, command: value))
                }
            default:
                break
            }
        }
        return holders
    }

    /// Only meaningful as root; other users' sockets aren't visible to lsof.
    public static func current() -> [Holder] {
        guard let result = try? ProcessRunner.run("/usr/sbin/lsof", ["-nP", "-iUDP:500", "-iUDP:4500", "-Fpc"], timeout: 15) else {
            return []
        }
        return parse(result.stdout)
    }
}
