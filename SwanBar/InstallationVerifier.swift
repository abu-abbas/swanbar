//
//  InstallationVerifier.swift
//  SwanBar
//
//  Checks that a privileged install can only be changed by root: every file and directory
//  owned by the expected user (root in production), not writable by group or others, with
//  no ACL entries, and every symlink pointing inside the tree being checked. Shared with
//  the app target so it can be unit tested with the test user as the owner.
//

import Foundation

public nonisolated enum InstallationVerifier {
    /// Returns a description of every problem found at and under `path` (empty when it's
    /// sound). Symlinks are allowed only when what they point at stays inside `path`.
    public static func problems(at path: String, owner: uid_t = 0) -> [String] {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return ["\(path) is missing"]
        }
        guard let resolvedRoot = realPath(path) else {
            return ["\(path) can't be resolved"]
        }
        var problems: [String] = []
        check(path, info, owner: owner, containedIn: resolvedRoot, into: &problems)
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return problems }

        guard let enumerator = FileManager.default.enumerator(atPath: path) else {
            return problems + ["\(path) can't be read"]
        }
        while let relative = enumerator.nextObject() as? String {
            let child = "\(path)/\(relative)"
            var childInfo = stat()
            guard lstat(child, &childInfo) == 0 else {
                problems.append("\(child) can't be read")
                continue
            }
            check(child, childInfo, owner: owner, containedIn: resolvedRoot, into: &problems)
            if problems.count > 20 {
                problems.append("…and more")
                break
            }
        }
        return problems
    }

    /// Checks a single file or directory (for example the helper binary), without descending.
    /// A symlink is never accepted here.
    public static func problems(atFile path: String, owner: uid_t = 0) -> [String] {
        var info = stat()
        guard lstat(path, &info) == 0 else { return ["\(path) is missing"] }
        var problems: [String] = []
        check(path, info, owner: owner, containedIn: nil, into: &problems)
        return problems
    }

    private static func check(_ path: String, _ info: stat, owner: uid_t, containedIn root: String?, into problems: inout [String]) {
        if info.st_uid != owner {
            problems.append("\(path) is owned by uid \(info.st_uid)")
        }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK {
            guard let root, let target = realPath(path), target == root || target.hasPrefix(root + "/") else {
                problems.append("\(path) is a symlink that points outside \(root ?? "the install")")
                return
            }
            return
        }
        if info.st_mode & (S_IWGRP | S_IWOTH) != 0 {
            problems.append("\(path) is writable by group or others")
        }
        if type != S_IFDIR && type != S_IFREG {
            problems.append("\(path) isn't a regular file or directory")
        }
        if info.st_mode & (S_ISUID | S_ISGID) != 0 {
            problems.append("\(path) has the setuid or setgid bit")
        }
        if hasACL(path) {
            problems.append("\(path) has ACL entries")
        }
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func hasACL(_ path: String) -> Bool {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == 0
    }
}
