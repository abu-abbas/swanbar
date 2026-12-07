import CryptoKit
import Darwin
import Foundation
import Security

public nonisolated enum OTADownload {
    public enum DownloadError: Error { case rejectedResponse, sizeLimit, missingReleaseAsset, incompleteRelease, noPublishedRelease, missingLocalAsset }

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
        return try authenticate(manifest, signature: signature, key: key,
                                installedBuild: installedBuild, installedVersion: installedVersion)
    }

    private static func authenticate(_ manifest: Data, signature: Data, key: Curve25519.Signing.PublicKey,
                                     installedBuild: UInt64, installedVersion: String) throws -> Candidate {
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

    /// Release assets the owner downloaded themselves, for example from an
    /// unpublished draft: `manifest.json`, `manifest.sig` and the archive the
    /// manifest names, in one folder. They pass the same production key,
    /// build floor, size and SHA-256 checks as a published update, and the
    /// privileged installer verifies them again. There is no trust override.
    public static func local(_ directory: URL, installedBuild: UInt64, installedVersion: String) throws -> (Candidate, FileHandle) {
        try local(directory, installedBuild: installedBuild, installedVersion: installedVersion,
                  key: OTAReleaseTrust.productionKey())
    }

    static func local(_ directory: URL, installedBuild: UInt64, installedVersion: String,
                      key: Curve25519.Signing.PublicKey) throws -> (Candidate, FileHandle) {
        func open(_ name: String) throws -> FileHandle {
            let fd = Darwin.open(directory.appendingPathComponent(name).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw DownloadError.missingLocalAsset }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw DownloadError.rejectedResponse }
            return handle
        }
        func small(_ name: String, limit: Int) throws -> Data {
            let handle = try open(name)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
                throw DownloadError.sizeLimit
            }
            return data
        }
        let candidate = try authenticate(small("manifest.json", limit: 65_536), signature: small("manifest.sig", limit: 64),
                                         key: key, installedBuild: installedBuild, installedVersion: installedVersion)
        let archive = try open(candidate.release.artifactFilename)
        defer { try? archive.close() }
        return (candidate, try candidate.release.verifiedArtifact(copying: archive))
    }

    public struct Progress: Sendable {
        public let received: UInt64
        public let total: UInt64
        public let bytesPerSecond: Double
        public let verifying: Bool
        public var retrying = false
    }

    public struct Failure: Error, CustomStringConvertible, Sendable {
        public let stage: String
        public let code: String
        public let status: Int?
        public let host: String
        public let attempt: Int
        public let elapsedSeconds: Int
        public let received: UInt64
        public let expected: UInt64
        fileprivate let transient: Bool

        public var description: String {
            let http = status.map { " · HTTP \($0)" } ?? ""
            return "\(stage) · \(code)\(http) · \(host) · attempt \(attempt) · \(elapsedSeconds)s · \(received)/\(expected) bytes"
        }
    }

    public static func artifact(_ release: OTARelease, progress: @Sendable @escaping (Progress) -> Void) async throws -> FileHandle {
        guard let url = URL(string: release.artifactURL) else { throw DownloadError.rejectedResponse }
        return try await artifact(release, from: url, allows: RedirectPolicy.allows, progress: progress)
    }

    // The caller owns the authenticated snapshot. Each attempt uses a fresh
    // request and staging file, with no pathname surviving success or failure.
    // The budget covers network attempts and backoff. Local verification
    // cooperates with cancellation at each snapshot chunk.
    static func artifact(_ release: OTARelease, from url: URL, allows: @Sendable @escaping (URL) -> Bool,
                         root: URL = FileManager.default.temporaryDirectory,
                         budget: TimeInterval = 120, idleTimeout: TimeInterval = 25, trustAnchor: Data? = nil,
                         progress: @Sendable @escaping (Progress) -> Void = { _ in }) async throws -> FileHandle {
        let started = ContinuousClock.now
        let deadline = started.advanced(by: .seconds(budget))
        for attempt in 1...3 {
            try Task.checkCancellation()
            let remaining = seconds(ContinuousClock.now.duration(to: deadline))
            guard remaining > 0 else {
                throw Failure(stage: "Download", code: "deadline", status: nil, host: safeHost(url),
                              attempt: attempt, elapsedSeconds: Int(budget), received: 0,
                              expected: release.artifactSize, transient: false)
            }
            do {
                let directory = root.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                let file = directory.appendingPathComponent("download")
                guard FileManager.default.createFile(atPath: file.path, contents: nil,
                                                     attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let handle = try FileHandle(forUpdating: file)
                defer { try? handle.close() }
                progress(Progress(received: 0, total: release.artifactSize, bytesPerSecond: 0, verifying: false))
                let transfer = ChunkTransfer(url: url, allows: allows, limit: release.artifactSize,
                                             attempt: attempt, file: handle, anchor: trustAnchor, progress: progress)
                do {
                    try await transfer.run(idle: min(idleTimeout, remaining), resource: remaining)
                } catch {
                    try Task.checkCancellation()
                    throw error
                }
                try Task.checkCancellation()
                progress(Progress(received: release.artifactSize, total: release.artifactSize,
                                  bytesPerSecond: 0, verifying: true))
                do {
                    return try release.verifiedArtifact(copying: handle) {
                        try Task.checkCancellation()
                    }
                } catch let cancellation as CancellationError {
                    throw cancellation
                } catch {
                    let code: String
                    switch error {
                    case OTARelease.VerificationError.artifactSizeMismatch: code = "size-mismatch"
                    case OTARelease.VerificationError.artifactDigestMismatch: code = "hash-mismatch"
                    default: code = "snapshot-failed"
                    }
                    throw Failure(stage: "Verification", code: code, status: nil, host: safeHost(url),
                                  attempt: attempt, elapsedSeconds: Int(seconds(started.duration(to: .now))),
                                  received: transfer.received, expected: release.artifactSize, transient: false)
                }
            } catch let failure as Failure where failure.transient && attempt < 3 {
                let delay = Double(attempt)
                try Task.checkCancellation()
                guard ContinuousClock.now.advanced(by: .seconds(delay)) < deadline else { throw failure }
                progress(Progress(received: 0, total: release.artifactSize, bytesPerSecond: 0,
                                  verifying: false, retrying: true))
                try await Task.sleep(for: .seconds(delay))
            }
        }
        preconditionFailure("Final attempt either returns or throws")
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private static func safeHost(_ url: URL) -> String {
        switch url.host {
        case "github.com", "api.github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com":
            return url.host ?? "update-server"
        default:
            return "update-server"
        }
    }

    private final class ChunkTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let url: URL
        private let allows: @Sendable (URL) -> Bool
        private let limit: UInt64
        private let attempt: Int
        private let file: FileHandle
        private let anchor: Data?
        private let progress: @Sendable (Progress) -> Void

        // URLSession dispatches all callbacks onto the serial delegate queue.
        private let completionLock = NSLock()
        private var completion: CheckedContinuation<Void, Error>?
        private var terminal: Result<Void, Error>?
        private var failure: Failure?
        private var finalURL: URL
        private var status: Int?
        private var redirects = 0
        private let started = ContinuousClock.now
        private var lastProgress = ContinuousClock.now
        private(set) var received: UInt64 = 0

        init(url: URL, allows: @Sendable @escaping (URL) -> Bool, limit: UInt64, attempt: Int,
             file: FileHandle, anchor: Data?, progress: @Sendable @escaping (Progress) -> Void) {
            self.url = url
            self.finalURL = url
            self.allows = allows
            self.limit = limit
            self.attempt = attempt
            self.file = file
            self.anchor = anchor
            self.progress = progress
        }

        func run(idle: TimeInterval, resource: TimeInterval) async throws {
            guard allows(url) else { throw problem("redirect-policy") }
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = idle
            config.timeoutIntervalForResource = resource
            config.httpShouldSetCookies = false
            config.urlCache = nil
            config.urlCredentialStorage = nil
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: idle)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let task = session.dataTask(with: request)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                    let result: Result<Void, Error>? = completionLock.withLock {
                        if let terminal { return terminal }
                        self.completion = completion
                        return nil
                    }
                    if let result {
                        completion.resume(with: result)
                    } else {
                        task.resume()
                    }
                }
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
        }

        private func problem(_ code: String, transient: Bool = false) -> Failure {
            Failure(stage: "Download", code: code, status: status, host: safeHost(finalURL),
                    attempt: attempt, elapsedSeconds: Int(seconds(started.duration(to: .now))),
                    received: received, expected: limit, transient: transient)
        }

        // The published app always uses the system trust store. The loopback
        // integration fixture can supply its isolated CA without changing it.
        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard let anchor, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let trust = challenge.protectionSpace.serverTrust else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            guard let certificate = SecCertificateCreateWithData(nil, anchor as CFData),
                  SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else {
                failure = problem("fixture-trust-configuration")
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            var trustError: CFError?
            guard SecTrustEvaluateWithError(trust, &trustError) else {
                failure = problem("fixture-trust-\(trustError.map { CFErrorGetCode($0) } ?? 0)")
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            redirects += 1
            guard redirects <= 8, let target = request.url, allows(target) else {
                failure = problem("redirect-policy")
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard failure == nil, let http = response as? HTTPURLResponse, let destination = http.url,
                  allows(destination) else {
                failure = failure ?? problem("redirect-policy")
                completionHandler(.cancel)
                return
            }
            finalURL = destination
            status = http.statusCode
            guard http.statusCode == 200 else {
                failure = problem("http-response", transient: [408, 429, 500, 502, 503, 504].contains(http.statusCode))
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength >= 0 && UInt64(http.expectedContentLength) != limit {
                failure = problem("size-mismatch")
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard failure == nil else { return }
            guard UInt64(data.count) <= limit - received else {
                failure = problem("size-limit")
                dataTask.cancel()
                return
            }
            do {
                try file.write(contentsOf: data)
            } catch {
                failure = problem("staging-write")
                dataTask.cancel()
                return
            }
            received += UInt64(data.count)
            let now = ContinuousClock.now
            guard lastProgress.duration(to: now) >= .milliseconds(200) || received == limit else { return }
            lastProgress = now
            progress(Progress(received: received, total: limit,
                              bytesPerSecond: Double(received) / max(0.001, seconds(started.duration(to: now))),
                              verifying: false))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let result: Result<Void, Error>
            if let failure {
                result = .failure(failure)
            } else if let error {
                let raw = error as NSError
                let code = raw.domain == NSURLErrorDomain ? raw.code : 0
                let transient = [-1001, -1003, -1004, -1005, -1009].contains(code)
                result = .failure(problem("network-\(code)", transient: transient))
            } else if received != limit {
                result = .failure(problem("size-mismatch"))
            } else {
                result = .success(())
            }
            let waiting = completionLock.withLock {
                terminal = result
                let waiting = completion
                completion = nil
                return waiting
            }
            waiting?.resume(with: result)
        }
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
