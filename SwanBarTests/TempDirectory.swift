//
//  TempDirectory.swift
//  SwanBarTests
//

import Foundation

/// A fresh directory under the temporary folder, removed by `remove()`.
struct TempDirectory {
    let url: URL
    var path: String { url.path }

    init() throws {
        // Resolve /var -> /private/var so paths compare equal to resolved ones.
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
        url = base.appendingPathComponent("swanbar-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func file(_ name: String, _ contents: String = "", mode: Int = 0o644) throws -> String {
        let path = url.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try contents.write(toFile: path, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        return path
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
