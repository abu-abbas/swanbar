//
//  HelperClient.swift
//  SwanBar
//
//  The app's side of the XPC connection to the privileged helper. The helper is started by
//  launchd when this connects and exits on its own once no app has been connected for a
//  while, so `release()` is called whenever SwanBar has nothing for it to do.
//

import Foundation

nonisolated final class HelperClient: @unchecked Sendable {
    static let shared = HelperClient()

    private let lock = NSLock()
    private var connection: NSXPCConnection?

    private func currentConnection() -> NSXPCConnection {
        lock.lock()
        defer { lock.unlock() }
        if let connection { return connection }
        let connection = NSXPCConnection(machServiceName: PrivilegedPaths.machServiceName, options: .privileged)
        connection.remoteObjectInterface = SwanBarHelperInterface.make()
        // Only launchd (root) can register this name, but check the signature too so a
        // mixed-up install is reported instead of trusted.
        connection.setCodeSigningRequirement("identifier \"\(PrivilegedPaths.helperSigningIdentifier)\"")
        connection.invalidationHandler = { [weak self] in self?.forget(connection) }
        connection.interruptionHandler = { [weak self] in self?.forget(connection) }
        connection.resume()
        self.connection = connection
        return connection
    }

    private func forget(_ old: NSXPCConnection) {
        lock.lock()
        if connection === old { connection = nil }
        lock.unlock()
    }

    /// Drops the connection so the helper can exit when idle.
    func release() {
        lock.lock()
        let old = connection
        connection = nil
        lock.unlock()
        old?.invalidate()
    }

    /// Calls the helper once and resumes exactly once, with its reply or the XPC error.
    private func call<T>(timeout: TimeInterval = 120, _ body: @escaping (SwanBarHelperProtocol, @escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            let finish: (Result<T, Error>) -> Void = { result in
                if once.claim() { continuation.resume(with: result) }
            }
            let proxy = currentConnection().remoteObjectProxyWithErrorHandler { error in
                finish(.failure(HelperFailure("SwanBar's helper isn't reachable: \(error.localizedDescription)")))
            }
            guard let helper = proxy as? SwanBarHelperProtocol else {
                finish(.failure(HelperFailure("SwanBar's helper isn't reachable")))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(.failure(HelperFailure("SwanBar's helper didn't answer")))
            }
            body(helper, finish)
        }
    }

    private static func check(_ error: String?) throws {
        if let error { throw HelperFailure(error) }
    }

    func status() async throws -> HelperStatus {
        try await call(timeout: 30) { helper, finish in
            helper.status { data, error in
                if let error { return finish(.failure(HelperFailure(error))) }
                do {
                    finish(.success(try JSONDecoder().decode(HelperStatus.self, from: data ?? Data())))
                } catch {
                    finish(.failure(error))
                }
            }
        }
    }

    func confirmOTAStartup(_ transaction: UUID) async throws {
        try await call(timeout: 55) { (helper: SwanBarHelperProtocol, finish: @escaping (Result<Void, Error>) -> Void) in
            helper.confirmOTAStartup(transaction: transaction.uuidString) { error in
                finish(Result { try Self.check(error) })
            }
        }
    }

    func confirmPendingOTAStartup() async throws {
        try await call(timeout: 55) { (helper: SwanBarHelperProtocol, finish: @escaping (Result<Void, Error>) -> Void) in
            helper.confirmPendingOTAStartup { error in
                finish(Result { try Self.check(error) })
            }
        }
    }

    func connect(profile: VPNProfile, psk: String, xauthPassword: String) async throws -> [String] {
        let data = try JSONEncoder().encode(profile)
        return try await call { helper, finish in
            helper.connect(profile: data, psk: psk, xauthPassword: xauthPassword) { servers, error in
                if let error { return finish(.failure(HelperFailure(error))) }
                finish(.success(servers ?? []))
            }
        }
    }

    func disconnect(connectionName: String) async throws {
        try await call { (helper: SwanBarHelperProtocol, finish: @escaping (Result<Void, Error>) -> Void) in
            helper.disconnect(connectionName: connectionName) { error in
                finish(Result { try Self.check(error) })
            }
        }
    }

    func listSAs(connectionName: String) async throws -> String? {
        try await call(timeout: 30) { helper, finish in
            helper.listSAs(connectionName: connectionName) { output, error in
                if let error { return finish(.failure(HelperFailure(error))) }
                finish(.success(output))
            }
        }
    }

    func applySplitDNS(domains: [String], servers: [String]) async throws -> [String] {
        try await call(timeout: 30) { helper, finish in
            helper.applySplitDNS(domains: domains, servers: servers) { failed in finish(.success(failed)) }
        }
    }

    func removeSplitDNS() async throws -> [String] {
        try await call(timeout: 30) { helper, finish in
            helper.removeSplitDNS { failed in finish(.success(failed)) }
        }
    }

    func cleanUpStaleState(connectionName: String) async throws {
        try await call { (helper: SwanBarHelperProtocol, finish: @escaping (Result<Void, Error>) -> Void) in
            helper.cleanUpStaleState(connectionName: connectionName) { error in
                finish(Result { try Self.check(error) })
            }
        }
    }

    func diagnostics(connectionName: String) async throws -> String {
        try await call { helper, finish in
            helper.diagnostics(connectionName: connectionName) { text in finish(.success(text)) }
        }
    }

    func selfTest() async throws -> String {
        try await call { helper, finish in
            helper.selfTest { output, error in
                if let error { return finish(.failure(HelperFailure(error))) }
                finish(.success(output ?? ""))
            }
        }
    }
}

/// A flag that can be claimed once, from any thread.
private nonisolated final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
