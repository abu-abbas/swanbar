//
//  SplitDNS.swift
//  SwanBar
//
//  Used by the privileged helper, which owns /etc/resolver. Shared with the app target so
//  it can be unit tested against a temporary directory.
//

import Foundation

/// Points internal domains at the VPN's DNS servers through `<directory>/<domain>` files.
public nonisolated struct SplitDNS {
    /// First line of every resolver file SwanBar writes, so cleanup never deletes files
    /// created by other tools.
    public static let marker = "# managed by SwanBar"

    public let directory: String

    public init(directory: String = "/etc/resolver") {
        self.directory = directory
    }

    /// Whether `name` is a plain domain name that can't escape the resolver directory.
    public static func isValidDomain(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 253 && !name.hasPrefix(".") && !name.contains("..")
            && name.range(of: #"^[a-z0-9.-]+$"#, options: .regularExpression) != nil
    }

    public static func isValidServer(_ address: String) -> Bool {
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        return inet_pton(AF_INET, address, &ipv4) == 1 || inet_pton(AF_INET6, address, &ipv6) == 1
    }

    /// Writes one resolver file per domain. Returns the domains that couldn't be set up
    /// (invalid names, files owned by another tool, write errors).
    public func apply(domains: [String], servers: [String]) -> [String] {
        let servers = servers.filter(Self.isValidServer)
        guard !servers.isEmpty else { return domains }
        var failed: [String] = []
        let contents = ([Self.marker] + servers.map { "nameserver \($0)" }).joined(separator: "\n") + "\n"
        for domain in domains {
            let name = domain.trimmingCharacters(in: .whitespaces).lowercased()
            guard Self.isValidDomain(name) else {
                failed.append(domain)
                continue
            }
            let path = "\(directory)/\(name)"
            if let existing = try? String(contentsOfFile: path, encoding: .utf8), !existing.hasPrefix(Self.marker) {
                // Another tool owns this domain's resolver file; leave it alone.
                failed.append(domain)
                continue
            }
            if isSymlink(path) {
                failed.append(domain)
                continue
            }
            do {
                try contents.write(toFile: path, atomically: true, encoding: .utf8)
                chmod(path, 0o644)
            } catch {
                failed.append(domain)
            }
        }
        return failed
    }

    /// Removes only resolver files SwanBar wrote. Returns the names whose file couldn't be
    /// removed, which would keep sending those lookups to the VPN's DNS servers.
    @discardableResult
    public func removeAll() -> [String] {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory) else { return [] }
        var failed: [String] = []
        for name in names {
            let path = "\(directory)/\(name)"
            guard !isSymlink(path),
                  let contents = try? String(contentsOfFile: path, encoding: .utf8),
                  contents.hasPrefix(Self.marker) else { continue }
            do {
                try fileManager.removeItem(atPath: path)
            } catch {
                failed.append(name)
            }
        }
        return failed
    }

    /// Domains that currently have a SwanBar resolver file.
    public func managedDomains() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { name in
            let path = "\(directory)/\(name)"
            return !isSymlink(path) && ((try? String(contentsOfFile: path, encoding: .utf8))?.hasPrefix(Self.marker) ?? false)
        }.sorted()
    }

    private func isSymlink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }
}
