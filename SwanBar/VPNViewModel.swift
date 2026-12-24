//
//  VPNViewModel.swift
//  SwanBar
//

import Foundation
import Observation
import AppKit
import OSLog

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
    private(set) var connectedSince: Date?
    var state: VPNConnectionState = .disconnected {
        didSet {
            if state == .connected && connectedSince == nil { connectedSince = Date() }
            if state == .disconnected { connectedSince = nil }
        }
    }
    var uploadBytesPerSecond: Double = 0
    var downloadBytesPerSecond: Double = 0
    var trafficHistory: [TrafficSample] = []
    /// Short enough for the popover banner. Setting it clears `lastErrorDetails`; use
    /// `showError(_:prefix:)` for an error whose full text may be long.
    var lastErrorMessage: String? {
        didSet { lastErrorDetails = nil; lastErrorLogURL = nil }
    }
    /// The full text of the last error when the banner shows only a summary of it,
    /// shown by Error Details. Usernames, local ID and gateway are redacted.
    private(set) var lastErrorDetails: String?
    /// Where that full text was saved, under ~/Library/Logs/SwanBar.
    private(set) var lastErrorLogURL: URL?
    var connectSteps: [ConnectStep] = []
    var softwareUpdateNavigationRequest = UUID()
    var verifiedUpdate: OTADownload.Candidate?
    var connectionDetails: VPNConnectionDetails?

    /// Whether SwanBar's helper and bundled strongSwan engine are installed and match this
    /// build. Nothing connects until it's `.ready`.
    var engineState: EngineSetup.State = .ready
    var isSettingUpEngine = false
    var isCheckingEngine = false
    var engineMessage: String?
    private(set) var engineInstallErrorDetails: String?
    var helperStatus: HelperStatus?
    /// Homebrew strongSwan left by older versions. It's never removed by SwanBar.
    var legacyFormulae: [String] = []

    /// Looking up the public IP sends a request to a third-party service (ipify), so it's
    /// off unless turned on in Settings.
    var lookUpPublicIP: Bool = UserDefaults.standard.bool(forKey: VPNViewModel.lookUpPublicIPKey) {
        didSet { UserDefaults.standard.set(lookUpPublicIP, forKey: Self.lookUpPublicIPKey) }
    }
    nonisolated static let lookUpPublicIPKey = "lookUpPublicIP"

    var otaInstallationInProgress = false
    /// Set from a failed OTA installation until the helper has accepted a fresh,
    /// verified connection from this process. Connect stays unavailable meanwhile.
    private(set) var updateRecoveryMessage: String?
    private(set) var recoveringFromUpdate = false
    private(set) var sessionRecoveryMessage: String?
    private(set) var credentialAccessMessage: String?
    private(set) var reconcilingSession = true

    var canConnect: Bool {
        engineState == .ready && !reconcilingSession && sessionRecoveryMessage == nil && !otaInstallationInProgress
            && updateRecoveryMessage == nil && !recoveringFromUpdate
    }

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
    /// When no tunnel is up, the helper cleans up whatever a quit or crash left behind
    /// (credentials charon still holds, split DNS files) and stops charon.
    func adoptExistingTunnel() {
        reconcilingSession = true
        sessionRecoveryMessage = nil
        let profile = activeProfile
        let lookUpPublicIP = lookUpPublicIP
        Task {
            defer { reconcilingSession = false }
            await refreshEngineState()
            guard engineState == .ready else { return }
            guard await controller.fetchCounters(profile: profile) != nil else {
                if await controller.cleanUpStaleState(profile: profile) != nil {
                    sessionRecoveryMessage = "SwanBar could not verify or clean up the prior VPN session. Retry recovery before connecting."
                }
                return
            }
            state = .connected
            connectSteps = [ConnectStep(text: "Reattached to running tunnel", isWarning: false)]
            startPolling()
            connectionDetails = await controller.fetchConnectionDetails(profile: profile, lookUpPublicIP: lookUpPublicIP)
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
        case .connected: return lastErrorMessage ?? "Connected"
        case .disconnecting: return "Disconnecting…"
        }
    }

    /// Switching the active profile mid-connection would be confusing (which one is live?),
    /// so this only takes effect while disconnected.
    func selectProfile(_ id: String) {
        guard state == .disconnected, !reconcilingSession, !otaInstallationInProgress, profiles.contains(where: { $0.id == id }) else { return }
        activeProfileID = id
        if credentialAccessMessage != nil { lastErrorMessage = nil }
        credentialAccessMessage = nil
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
        do {
            try VPNKeychainStore.deleteSecrets(for: id)
        } catch {
            lastErrorMessage = "Couldn't delete the saved PSK and password from the Keychain: \(error)"
        }
        profiles.removeAll { $0.id == id }
        if profiles.isEmpty {
            profiles = [.default]
        }
        if activeProfileID == id {
            activeProfileID = profiles[0].id
            credentialAccessMessage = nil
            if lastErrorMessage == "Keychain access failed" { lastErrorMessage = nil }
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

    // MARK: - VPN engine

    var engineNeedsSetup: Bool {
        if case .needsInstall = engineState { return true }
        return false
    }

    /// Reads the install state off the main actor: it hashes the installed helper.
    func refreshEngineState() async {
        let (state, formulae) = await Task.detached(priority: .utility) {
            (EngineSetup.state(), LegacyStrongSwan().installedFormulae())
        }.value
        engineState = state
        legacyFormulae = formulae
    }

    /// Installs or updates the helper and engine under one admin prompt. When that would
    /// stop a running engine (SwanBar's or Homebrew's, and any tunnel it holds), asks first;
    /// without a yes nothing is stopped.
    func setUpEngine() {
        guard !isSettingUpEngine else { return }
        isSettingUpEngine = true
        engineMessage = nil
        engineInstallErrorDetails = nil
        let wasConnected = state != .disconnected
        Task {
            defer { isSettingUpEngine = false }
            let running = await Task.detached(priority: .userInitiated) { EngineSetup.runningEngines() }.value
            var allowDisconnect = false
            if wasConnected || !running.isEmpty {
                let alert = NSAlert()
                alert.messageText = "Setting up stops the running VPN"
                alert.informativeText = "Running now: \((running.isEmpty ? ["SwanBar's VPN engine"] : running).joined(separator: ", ")). "
                    + "Any tunnel it holds goes down until you connect again. Homebrew's strongSwan stays installed."
                alert.addButton(withTitle: "Stop and Set Up")
                alert.addButton(withTitle: "Cancel")
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                allowDisconnect = true
            }
            if wasConnected {
                pollingTask?.cancel()
                pollingTask = nil
            }
            let result = await Task.detached(priority: .userInitiated) {
                Result { try EngineSetup.install(allowDisconnect: allowDisconnect) }
            }.value
            switch result {
            case .success:
                if wasConnected {
                    markDisconnected(message: nil)
                }
                engineMessage = "The VPN engine is set up. Reopening SwanBar from Applications…"
                await relaunchFromApplications()
            case .failure(let error):
                if let installError = error as? EngineSetup.InstallError {
                    engineMessage = installError.description
                    engineInstallErrorDetails = installError.details
                } else {
                    engineMessage = "SwanBar couldn’t set up the VPN engine."
                    engineInstallErrorDetails = String(describing: error)
                }
                await refreshEngineState()
                if wasConnected, await controller.fetchCounters(profile: activeProfile) != nil {
                    startPolling()
                } else if wasConnected {
                    markDisconnected(message: nil)
                }
                showEngineInstallError()
            }
        }
    }

    func showEngineInstallError() {
        guard let details = engineInstallErrorDetails else { return }
        showDetailsAlert(title: "VPN Engine Setup Error",
                         message: engineMessage ?? "SwanBar couldn’t set up the VPN engine.",
                         details: details,
                         copyTitle: "Copy Error",
                         logURL: nil)
    }

    /// A scrollable, selectable view of a long error, with Copy and, when it was saved,
    /// Show in Finder.
    private func showDetailsAlert(title: String, message: String, details: String, copyTitle: String, logURL: URL?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 540, height: 230))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        let textView = NSTextView(frame: scrollView.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        textView.string = details
        scrollView.documentView = textView
        alert.accessoryView = scrollView
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: copyTitle)
        if logURL != nil {
            alert.addButton(withTitle: "Show in Finder")
        }
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertSecondButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(details, forType: .string)
        case .alertThirdButtonReturn:
            if let logURL { NSWorkspace.shared.activateFileViewerSelecting([logURL]) }
        default:
            break
        }
    }

    // MARK: - Recovery after a failed OTA installation

    /// Called synchronously when the installer returns an error, so Connect never
    /// becomes available between the failure and the recovery check.
    func beginRecoveryAfterFailedUpdate() {
        guard !recoveringFromUpdate else { return }
        recoveringFromUpdate = true
        updateRecoveryMessage = "Reconnecting to SwanBar’s helper after the update was rolled back…"
        Task { await recoverAfterFailedUpdate() }
    }

    func retryRecoveryAfterFailedUpdate() {
        guard updateRecoveryMessage != nil else { return }
        beginRecoveryAfterFailedUpdate()
    }

    private func recoverAfterFailedUpdate() async {
        let logger = Logger(subsystem: PrivilegedPaths.appBundleIdentifier, category: "OTARecovery")
        let recovery = OTAPostRollbackRecovery.live()
        let outcome: OTAPostRollbackRecovery.Outcome
        do {
            outcome = try await Task.detached(priority: .userInitiated) { try await recovery.run() }.value
        } catch {
            recoveringFromUpdate = false
            updateRecoveryMessage = "Reconnection to SwanBar’s helper was interrupted. Retry before connecting."
            return
        }
        switch outcome {
        case .recovered(let attempt):
            logger.notice("Post-rollback helper connection verified on fresh connection attempt \(attempt, privacy: .public).")
            helperStatus = try? await controller.helperStatus()
            await refreshEngineState()
            recoveringFromUpdate = false
            guard engineState == .ready else {
                updateRecoveryMessage = "SwanBar’s helper and engine no longer match this build. Set up the VPN engine again."
                return
            }
            updateRecoveryMessage = nil
            if lastErrorMessage?.contains("helper") == true { lastErrorMessage = nil }
            // Session reconciliation is the same path as a cold start.
            adoptExistingTunnel()
        case .recoveryPending:
            logger.error("Post-rollback recovery job is still present after the wait limit.")
            recoveringFromUpdate = false
            updateRecoveryMessage = "SwanBar is still restoring the previous version. Retry in a moment."
        case .identityMismatch(let problem):
            logger.error("Post-rollback identity mismatch: \(problem, privacy: .public)")
            recoveringFromUpdate = false
            await refreshEngineState()
            updateRecoveryMessage = problem + " Reinstall SwanBar from the official DMG."
        case .relaunchRequired:
            // Installed app, trusted CDHash and helper all match this build, yet
            // fresh connections are refused: only a new process can recover.
            logger.error("Fresh helper connections were refused with matching identity. Relaunching from Applications.")
            updateRecoveryMessage = "Reopening SwanBar to reconnect to its helper…"
            await relaunchForUpdateRecovery()
            recoveringFromUpdate = false
        }
    }

    func fetchHelperStatus() async throws -> HelperStatus {
        try await controller.helperStatus()
    }

    /// Asks the helper to start charon, check its plugins and files, and stop it again.
    func checkEngine() {
        guard !isCheckingEngine else { return }
        isCheckingEngine = true
        engineMessage = nil
        Task {
            defer { isCheckingEngine = false }
            await refreshEngineState()
            guard engineState == .ready else { return }
            helperStatus = try? await controller.helperStatus()
            do {
                engineMessage = try await controller.selfTest()
            } catch {
                engineMessage = "Engine check failed: \(error)"
            }
        }
    }

    /// Uses the same coordinated handover as engine setup: the new process takes
    /// the handover lease, waits for this one to exit, then claims the UI lease,
    /// so Finder, Dock or repeated launches cannot leave two active instances.
    private func relaunchForUpdateRecovery() async {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--setup-relaunch"]
        do {
            _ = try await NSWorkspace.shared.openApplication(
                at: URL(fileURLWithPath: PrivilegedPaths.installedApp, isDirectory: true), configuration: configuration)
            NSApp.terminate(nil)
        } catch {
            updateRecoveryMessage = "SwanBar couldn’t reopen itself. Quit SwanBar and open it again from Applications."
        }
    }

    /// The installer puts a root-owned copy in /Applications; that's the copy the helper
    /// trusts, so continue from there.
    private func relaunchFromApplications() async {
        let url = URL(fileURLWithPath: "/Applications/SwanBar.app", isDirectory: true)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--setup-relaunch"]
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            NSApp.terminate(nil)
        } catch {
            await refreshEngineState()
            engineMessage = "The VPN engine was installed. SwanBar couldn’t reopen from Applications."
            engineInstallErrorDetails = "\(url.path)\n\n\(error)"
            showEngineInstallError()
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
        guard canConnect else { return }
        lastErrorMessage = nil
        credentialAccessMessage = nil
        connectionDetails = nil
        connectSteps = []
        state = .connecting
        let profile = activeProfile
        let lookUpPublicIP = lookUpPublicIP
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
                    if dnsServers.isEmpty {
                        connectSteps.append(ConnectStep(text: "Gateway pushed no DNS servers — split DNS skipped", isWarning: true))
                    } else {
                        let failed = await controller.applySplitDNS(domains: profile.splitDNSDomains, servers: dnsServers)
                        let applied = profile.splitDNSDomains.filter { !failed.contains($0) }
                        if !applied.isEmpty {
                            connectSteps.append(ConnectStep(text: "Split DNS active for \(applied.joined(separator: ", "))", isWarning: false))
                        }
                        if !failed.isEmpty {
                            connectSteps.append(ConnectStep(text: "Couldn't set up split DNS for \(failed.joined(separator: ", "))", isWarning: true))
                        }
                    }
                }
                state = .connected
                lastCounters = nil
                lastCountersTime = nil
                startPolling()
                var details = await controller.fetchConnectionDetails(profile: profile, lookUpPublicIP: lookUpPublicIP)
                // Show the servers the VPN pushed, not every resolver macOS has configured.
                if !dnsServers.isEmpty {
                    details.dnsServers = dnsServers
                }
                connectionDetails = details
            } catch {
                credentialAccessMessage = VPNKeychainError.connectionMessage(for: error)
                if credentialAccessMessage == nil {
                    showError(String(describing: error), profile: profile, savesLog: true)
                } else {
                    lastErrorMessage = "Keychain access failed"
                }
                state = .disconnected
            }
        }
    }

    /// The helper takes the tunnel down, removes split DNS and stops charon. If the tunnel
    /// is still up afterwards, stay connected: showing "Disconnected" would hide that
    /// traffic still goes through the VPN.
    private func disconnect() {
        state = .disconnecting
        pollingTask?.cancel()
        pollingTask = nil
        let profile = activeProfile
        Task {
            do {
                try await controller.disconnect(profile: profile)
                markDisconnected(message: nil)
            } catch {
                if await controller.isTunnelEstablished(profile: profile) {
                    showError(String(describing: error), prefix: "Couldn't disconnect: ", profile: profile)
                    state = .connected
                    startPolling()
                } else {
                    markDisconnected(message: nil)
                    showError(String(describing: error), prefix: "Disconnected, but: ", profile: profile)
                }
            }
        }
    }

    /// Puts a short message in the banner and keeps a long error's full text (redacted)
    /// for Error Details, so a long engine log never grows the popover past the screen.
    /// With `savesLog`, the full text is also written to ~/Library/Logs/SwanBar.
    private func showError(_ text: String, prefix: String = "", profile: VPNProfile, savesLog: Bool = false) {
        let presentation = ErrorPresentation.make(text, prefix: prefix)
        lastErrorMessage = presentation.message
        guard let details = presentation.details else { return }
        let redacted = DiagnosticsRedactor.redact(details, profile: profile)
        lastErrorDetails = redacted
        if savesLog {
            lastErrorLogURL = try? DiagnosticsLogger.write(redacted, prefix: "connect-failure")
        }
    }

    func showLastErrorDetails() {
        guard let details = lastErrorDetails else { return }
        showDetailsAlert(title: "Connection Error Details",
                         message: lastErrorMessage ?? "SwanBar couldn’t connect.",
                         details: details,
                         copyTitle: "Copy Log",
                         logURL: lastErrorLogURL)
    }

    private func markDisconnected(message: String?) {
        lastErrorMessage = message
        state = .disconnected
        uploadBytesPerSecond = 0
        downloadBytesPerSecond = 0
        trafficHistory.removeAll()
        lastCounters = nil
        lastCountersTime = nil
        connectSteps = []
        connectionDetails = nil
    }

    private func startPolling() {
        let profile = activeProfile
        pollingTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                guard let counters = await controller.fetchCounters(profile: profile) else {
                    guard !Task.isCancelled else { return }
                    // The tunnel is gone: the helper removes split DNS and stops charon,
                    // which drops the credentials it held.
                    let problems = await controller.cleanUpStaleState(profile: profile)
                    markDisconnected(message: "Tunnel dropped" + (problems.map { "\n\($0)" } ?? ""))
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
