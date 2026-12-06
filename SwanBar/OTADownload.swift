import Foundation

public nonisolated enum OTADownload {
    public enum DownloadError: Error { case rejectedResponse, sizeLimit, missingReleaseAsset, incompleteRelease, noPublishedRelease }

    public struct Candidate: Sendable {
        public let release: OTARelease
        public let manifest: Data
        public let signature: Data
    }

    private static let releaseBase = "https://github.com/abu-abbas/swanbar/releases/latest/download"

    public static func latest(installedBuild: UInt64, installedVersion: String) async throws -> Candidate {
        let key = try OTAReleaseTrust.productionKey()
        let manifest: Data
        do {
            manifest = try await smallAsset("manifest.json", limit: 65_536)
        } catch DownloadError.missingReleaseAsset {
            if try await hasPublishedRelease() { throw DownloadError.incompleteRelease }
            throw DownloadError.noPublishedRelease
        }
        let signature: Data
        do {
            signature = try await smallAsset("manifest.sig", limit: 64)
        } catch DownloadError.missingReleaseAsset {
            throw DownloadError.incompleteRelease
        }
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "unsupported"
        #endif
        let release = try OTARelease.authenticate(
            manifest, signature: signature, key: key, buildFloor: installedBuild, installedVersion: installedVersion, architecture: architecture,
            osVersion: ProcessInfo.processInfo.operatingSystemVersion
        )
        return Candidate(release: release, manifest: manifest, signature: signature)
    }

    /// The caller owns the returned authenticated snapshot. The download pathname
    /// is discarded whether the transfer succeeds, fails, or is cancelled.
    public static func artifact(_ release: OTARelease, progress: @Sendable (Double) async -> Void) async throws -> FileHandle {
        guard let url = URL(string: release.artifactURL) else { throw DownloadError.rejectedResponse }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("download")
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        var total: UInt64 = 0
        try await read(url, limit: release.artifactSize) { data in
            try handle.write(contentsOf: data)
            total += UInt64(data.count)
            await progress(Double(total) / Double(release.artifactSize))
        }
        return try release.verifiedArtifact(copying: handle)
    }

    // The metadata response only distinguishes missing assets from an empty release
    // feed. It grants no authority to present or install a candidate.
    private static func hasPublishedRelease() async throws -> Bool {
        let url = URL(string: "https://api.github.com/repos/abu-abbas/swanbar/releases/latest")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: RedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (_, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.url == url else {
            throw DownloadError.rejectedResponse
        }
        switch response.statusCode {
        case 200: return true
        case 404: return false
        default: throw DownloadError.rejectedResponse
        }
    }

    private static func smallAsset(_ filename: String, limit: UInt64) async throws -> Data {
        guard let url = URL(string: "\(releaseBase)/\(filename)") else { throw DownloadError.rejectedResponse }
        var data = Data()
        try await read(url, limit: limit) { data.append($0) }
        return data
    }

    private static func read(_ url: URL, limit: UInt64, receive: (Data) async throws -> Void) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 300
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: RedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard RedirectPolicy.allows(url) else { throw DownloadError.rejectedResponse }
        let (bytes, response) = try await session.bytes(from: url)
        if let response = response as? HTTPURLResponse, response.statusCode == 404 {
            throw DownloadError.missingReleaseAsset
        }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              let finalURL = response.url, RedirectPolicy.allows(finalURL) else {
            throw DownloadError.rejectedResponse
        }
        if response.expectedContentLength >= 0, UInt64(response.expectedContentLength) > limit {
            throw DownloadError.sizeLimit
        }
        var total: UInt64 = 0
        var block = Data()
        for try await byte in bytes {
            guard total < limit else { throw DownloadError.sizeLimit }
            total += 1
            block.append(byte)
            if block.count == 65_536 {
                try Task.checkCancellation()
                try await receive(block)
                block.removeAll(keepingCapacity: true)
            }
        }
        try Task.checkCancellation()
        if !block.isEmpty { try await receive(block) }
    }

    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        static func allows(_ url: URL) -> Bool {
            guard url.scheme == "https", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443 else { return false }
            switch url.host {
            case "github.com":
                return url.path.hasPrefix("/abu-abbas/swanbar/releases/")
            case "release-assets.githubusercontent.com", "objects.githubusercontent.com":
                return true
            default:
                return false
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(request.url.map(Self.allows) == true ? request : nil)
        }
    }
}
