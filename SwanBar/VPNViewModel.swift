//
//  VPNViewModel.swift
//  SwanBar
//

import Foundation
import Observation
import AppKit

enum VPNConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case disconnecting
}

struct TrafficSample: Identifiable {
    let id = UUID()
    let time: Date
    let uploadBytesPerSecond: Double
    let downloadBytesPerSecond: Double
}

struct ConnectStep: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let isWarning: Bool
}

@Observable
@MainActor
final class VPNViewModel {
    var profiles: [VPNProfile]
    var activeProfileID: String
    var state: VPNConnectionState = .disconnected
    var uploadBytesPerSecond: Double = 0
    var downloadBytesPerSecond: Double = 0
    var trafficHistory: [TrafficSample] = []
    var lastErrorMessage: String?
    var connectSteps: [ConnectStep] = []
    var connectionDetails: VPNConnectionDetails?

    var kernelVersionInfo: StrongSwanVersionInfo?
    var isCheckingForKernelUpdate = false
    var isUpgradingKernel = false
    var kernelStatusMessage: String?

    private let maxSamples = 60
    private let controller = StrongSwanController()
    private var pollingTask: Task<Void, Never>?
    private var lastCounters: VPNTrafficCounters?
    private var lastCountersTime: Date?

    init() {
        let loaded = VPNProfileStore.load()
        // Round-trip proposals through the picker model to drop invalid entries (e.g. "modp14")
        // that an earlier parser bug could have saved.
        profiles = loaded.profiles.map { profile in
            var profile = profile
            let ike = ProposalRow.parse(profile.ikeProposals)
            let esp = ProposalRow.parse(profile.espProposals)
            profile.ikeProposals = ProposalRow.build(rows: ike.rows, dhGroups: ike.dhGroups)
            profile.espProposals = ProposalRow.build(rows: esp.rows, dhGroups: esp.dhGroups)
            return profile
        }
        activeProfileID = loaded.activeProfileID
        adoptExistingTunnel()
    }

    /// charon keeps the tunnel up when the app quits, so on launch pick up an already
    /// established SA instead of showing "Disconnected" and initiating a duplicate.
    private func adoptExistingTunnel() {
        let profile = activeProfile
        Task {
            await controller.removeLeftoverConfig()
            guard await controller.fetchCounters(profile: profile) != nil else { return }
            state = .connected
            connectSteps = [ConnectStep(text: "Reattached to running tunnel", isWarning: false)]
            startPolling()
            connectionDetails = await controller.fetchConnectionDetails(profile: profile)
        }
    }

    var isConnected: Bool { state == .connected }
    var activeProfile: VPNProfile {
        profiles.first(where: { $0.id == activeProfileID }) ?? profiles.first ?? .default
    }
    var profileName: String { activeProfile.displayName }

    var statusText: String {
        switch state {
        case .disconnected: return lastErrorMessage ?? "Disconnected"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .disconnecting: return "Disconnecting…"
        }
    }

    /// Switching the active profile mid-connection would be confusing (which one is live?),
    /// so this only takes effect while disconnected.
    func selectProfile(_ id: String) {
        guard state == .disconnected, profiles.contains(where: { $0.id == id }) else { return }
        activeProfileID = id
        persistProfiles()
    }

    @discardableResult
    func addProfile() -> VPNProfile {
        var newProfile = VPNProfile.default
        let shortID = UUID().uuidString.prefix(8).lowercased()
        newProfile.id = String(shortID)
        newProfile.displayName = "New Profile"
        newProfile.connectionName = "swanbar-\(shortID)"
        profiles.append(newProfile)
        persistProfiles()
        return newProfile
    }

    func updateProfile(_ profile: VPNProfile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        persistProfiles()
    }

    func deleteProfile(_ id: String) {
        profiles.removeAll { $0.id == id }
        if profiles.isEmpty {
            profiles = [.default]
        }
        if activeProfileID == id {
            activeProfileID = profiles[0].id
        }
        persistProfiles()
    }

    private func persistProfiles() {
        try? VPNProfileStore.save(profiles: profiles, activeProfileID: activeProfileID)
    }

    /// Captures SAs, policies, interfaces, and routes to a log file and reveals it in
    /// Finder, for diagnosing the "connects but no internal access" issue.
    func saveDiagnosticLog() {
        let profile = activeProfile
        Task {
            let contents = await controller.captureDiagnostics(profile: profile)
            do {
                let url = try DiagnosticsLogger.write(contents)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                lastErrorMessage = "Couldn't save diagnostic log: \(error)"
            }
        }
    }

    /// Checks the installed strongSwan "kernel" (same idea as ClashX checking its mihomo
    /// kernel) against what Homebrew has available.
    func checkForKernelUpdate() {
        isCheckingForKernelUpdate = true
        kernelStatusMessage = nil
        Task {
            defer { isCheckingForKernelUpdate = false }
            do {
                kernelVersionInfo = try await controller.checkForUpdate()
            } catch {
                kernelStatusMessage = "Couldn't check for updates: \(error)"
            }
        }
    }

    func upgradeKernel() {
        guard !isConnected else {
            kernelStatusMessage = "Disconnect first — upgrading restarts the VPN service."
            return
        }
        isUpgradingKernel = true
        kernelStatusMessage = nil
        Task {
            defer { isUpgradingKernel = false }
            do {
                try await controller.upgradeStrongSwan()
                kernelVersionInfo = try? await controller.checkForUpdate()
                kernelStatusMessage = "Upgraded to \(kernelVersionInfo?.installedVersion ?? "latest")."
            } catch {
                kernelStatusMessage = "Upgrade failed: \(error)"
            }
        }
    }

    func toggleConnection() {
        switch state {
        case .disconnected:
            connect()
        case .connected:
            disconnect()
        case .connecting, .disconnecting:
            break
        }
    }

    private func connect() {
        lastErrorMessage = nil
        connectionDetails = nil
        connectSteps = []
        state = .connecting
        let profile = activeProfile
        Task {
            let reachable = await controller.isGatewayReachable(profile: profile)
            connectSteps.append(reachable
                ? ConnectStep(text: "Gateway reachable", isWarning: false)
                : ConnectStep(text: "Gateway didn't answer ping (some gateways block ICMP — may still connect)", isWarning: true))

            do {
                let dnsServers = try await controller.connect(profile: profile)
                connectSteps.append(ConnectStep(text: "Authentication successful", isWarning: false))
                connectSteps.append(ConnectStep(text: "VPN tunnel established", isWarning: false))
                if !profile.splitDNSDomains.isEmpty {
                    await controller.applySplitDNS(domains: profile.splitDNSDomains, servers: dnsServers)
                    connectSteps.append(dnsServers.isEmpty
                        ? ConnectStep(text: "Gateway pushed no DNS servers — split DNS skipped", isWarning: true)
                        : ConnectStep(text: "Split DNS active for \(profile.splitDNSDomains.joined(separator: ", "))", isWarning: false))
                }
                state = .connected
                lastCounters = nil
                lastCountersTime = nil
                startPolling()
                var details = await controller.fetchConnectionDetails(profile: profile)
                // Show the servers the VPN pushed, not every resolver macOS has configured.
                if !dnsServers.isEmpty {
                    details.dnsServers = dnsServers
                }
                connectionDetails = details
            } catch {
                lastErrorMessage = "\(error)"
                state = .disconnected
            }
        }
    }

    private func disconnect() {
        state = .disconnecting
        pollingTask?.cancel()
        pollingTask = nil
        let profile = activeProfile
        Task {
            try? await controller.disconnect(profile: profile)
            await controller.removeSplitDNS()
            state = .disconnected
            uploadBytesPerSecond = 0
            downloadBytesPerSecond = 0
            trafficHistory.removeAll()
            connectSteps = []
            connectionDetails = nil
        }
    }

    private func startPolling() {
        let profile = activeProfile
        pollingTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                guard let counters = await controller.fetchCounters(profile: profile) else {
                    await controller.removeSplitDNS()
                    lastErrorMessage = "Tunnel dropped"
                    state = .disconnected
                    uploadBytesPerSecond = 0
                    downloadBytesPerSecond = 0
                    connectSteps = []
                    connectionDetails = nil
                    return
                }
                recordCounters(counters)
            }
        }
    }

    private func recordCounters(_ counters: VPNTrafficCounters) {
        defer {
            lastCounters = counters
            lastCountersTime = Date()
        }
        guard let previous = lastCounters, let previousTime = lastCountersTime else { return }
        let elapsed = Date().timeIntervalSince(previousTime)
        guard elapsed > 0 else { return }
        // Clamp to 0 instead of underflowing: SA rekeys can reset strongSwan's cumulative counters.
        downloadBytesPerSecond = Double(counters.bytesIn - min(counters.bytesIn, previous.bytesIn)) / elapsed
        uploadBytesPerSecond = Double(counters.bytesOut - min(counters.bytesOut, previous.bytesOut)) / elapsed

        let sample = TrafficSample(
            time: Date(),
            uploadBytesPerSecond: uploadBytesPerSecond,
            downloadBytesPerSecond: downloadBytesPerSecond
        )
        trafficHistory.append(sample)
        if trafficHistory.count > maxSamples {
            trafficHistory.removeFirst(trafficHistory.count - maxSamples)
        }
    }
}
