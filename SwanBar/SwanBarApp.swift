import AppKit
import Observation
import OSLog
import SwiftUI

@MainActor
@Observable
private final class AppLifecycle {
    static let shared = AppLifecycle()
    static let recoveryJob = "/Library/LaunchDaemons/io.github.abu-abbas.SwanBar.ota-recovery.plist"
    @ObservationIgnored private var lease: AppInstanceLease?
    private(set) var viewModel: VPNViewModel?
    private(set) var completedUpdate = false

    func claimUI() throws -> Bool {
        guard !FileManager.default.fileExists(atPath: Self.recoveryJob) else { return false }
        lease = try AppInstanceLease.acquire()
        // The root coordinator publishes this job before changing the app bundle.
        guard !FileManager.default.fileExists(atPath: Self.recoveryJob) else {
            lease = nil
            return false
        }
        return lease != nil
    }

    /// While an update waits for startup confirmation, opening SwanBar from
    /// Applications can reach this running predecessor instead of starting
    /// the new build: LaunchServices may only activate or reopen it. Start
    /// the installed build so it can confirm; the helper still decides
    /// whether it may. Best effort within the window.
    @ObservationIgnored private var lastPendingLaunch: ContinuousClock.Instant?
    @ObservationIgnored private var activationObserver: NSObjectProtocol?

    func handleReopen(_ trigger: String) {
        let logger = Logger(subsystem: PrivilegedPaths.appBundleIdentifier, category: "OTAStartup")
        guard FileManager.default.fileExists(atPath: Self.recoveryJob) else { return }
        logger.notice("Pending update check on \(trigger, privacy: .public).")
        guard viewModel != nil else { return }
        guard EngineSetup.installedAppIsDifferentBuild() else {
            logger.notice("Applications holds this build; nothing to open.")
            return
        }
        // One user action can deliver both activation and reopen.
        if let lastPendingLaunch, ContinuousClock.now < lastPendingLaunch.advanced(by: .seconds(10)) { return }
        lastPendingLaunch = .now
        logger.notice("Opening the pending update from Applications after \(trigger, privacy: .public).")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: PrivilegedPaths.installedApp),
                                           configuration: configuration) { _, error in
            guard let error else { return }
            Logger(subsystem: PrivilegedPaths.appBundleIdentifier, category: "OTAStartup")
                .error("Could not open the pending update from Applications: \(String(describing: error), privacy: .public)")
        }
    }

    /// An accessory app is not guaranteed a reopen event, so activation
    /// (for example by Open Anyway or `open`) is watched as well.
    private func observeActivation() {
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { AppLifecycle.shared.handleReopen("activation") }
        }
    }

    private enum Handover {
        /// Launched by the root coordinator with the transaction nonce.
        case transaction(UUID)
        /// Opened by the user while an OTA transaction waits for startup,
        /// for example after macOS asked for Open Anyway. The helper accepts
        /// it only from the authenticated candidate and the user who
        /// authorized the update.
        case pendingTransaction
        /// Coordinated relaunch from Applications after setup or recovery.
        case setupRelaunch

        var confirmsUpdate: Bool {
            if case .setupRelaunch = self { false } else { true }
        }
    }

    private static func isInstalledBundle(_ bundle: URL) -> Bool {
        let path = bundle.resolvingSymlinksInPath()
        let installedPath = URL(fileURLWithPath: PrivilegedPaths.installedApp).resolvingSymlinksInPath()
        // LaunchServices can start the authenticated app from a translocated
        // read-only image. Path alone does not authenticate it: the helper
        // still requires the installed CDHash and the transaction owner.
        return path.path == installedPath.path ||
            (path.pathComponents.contains("AppTranslocation") && path.lastPathComponent == installedPath.lastPathComponent)
    }

    func start() {
        if let argument = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("--ota-startup=") }) {
            guard let id = UUID(uuidString: String(argument.dropFirst("--ota-startup=".count))) else { exit(1) }
            DispatchQueue.main.async { Task { await self.completeHandover(.transaction(id)) } }
        } else if CommandLine.arguments.contains("--setup-relaunch"),
                  Bundle.main.bundleURL.path == PrivilegedPaths.installedApp {
            DispatchQueue.main.async { Task { await self.completeHandover(.setupRelaunch) } }
        } else if FileManager.default.fileExists(atPath: Self.recoveryJob),
                  Self.isInstalledBundle(Bundle.main.bundleURL) {
            DispatchQueue.main.async { Task { await self.completeHandover(.pendingTransaction) } }
        } else {
            do {
                guard let launchGate = try AppInstanceLease.acquire(purpose: .handover) else { exit(0) }
                try withExtendedLifetime(launchGate) {
                    guard try claimUI() else { exit(0) }
                    viewModel = VPNViewModel()
                }
            } catch { exit(1) }
            observeActivation()
        }
    }

    // The successor can authenticate and confirm engine health while the
    // predecessor is still waiting for the installer. It has no status item,
    // view model, or VPN operations until the predecessor exits.
    private func completeHandover(_ mode: Handover) async {
        let identifier = PrivilegedPaths.appBundleIdentifier
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let predecessors = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { $0.processIdentifier != ownPID }
        let logger = Logger(subsystem: identifier, category: "OTAStartup")
        do {
            // Reserve the successor's turn before acknowledging health. Normal
            // launches cannot steal the UI lease in the gap after predecessor exit.
            guard let handover = try AppInstanceLease.acquire(purpose: .handover) else {
                NSApp.terminate(nil)
                return
            }
            defer { withExtendedLifetime(handover) {} }
            if mode.confirmsUpdate {
                guard Self.isInstalledBundle(Bundle.main.bundleURL) else {
                    logger.error("OTA candidate launched outside Applications or App Translocation.")
                    throw CocoaError(.fileReadNoPermission)
                }
                do {
                    switch mode {
                    case .transaction(let id):
                        try await HelperClient.shared.confirmOTAStartup(id)
                    case .pendingTransaction:
                        try await HelperClient.shared.confirmPendingOTAStartup()
                        logger.notice("Confirmed the pending OTA startup without a launch argument.")
                    case .setupRelaunch:
                        break
                    }
                } catch {
                    logger.error("The trusted helper rejected startup confirmation: \(String(describing: error), privacy: .private)")
                    throw error
                }
                HelperClient.shared.release()
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(90))
            while ContinuousClock.now < deadline {
                if predecessors.allSatisfy(\.isTerminated), try claimUI() {
                    if mode.confirmsUpdate, EngineSetup.state() != .ready {
                        logger.error("OTA component verification failed after handover.")
                        throw CocoaError(.fileReadNoPermission)
                    }
                    completedUpdate = mode.confirmsUpdate
                    viewModel = VPNViewModel()
                    observeActivation()
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
        } catch {
            HelperClient.shared.release()
        }
        logger.error("SwanBar could not finish the authenticated application handover.")
        NSApp.terminate(nil)
    }

}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppLifecycle.shared.handleReopen("reopen")
        return true
    }
}

@main
struct SwanBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var lifecycle = AppLifecycle.shared

    init() {
        SnapshotRenderer.runIfRequested()
        // Record the running build's identity before anything can replace
        // the bundle on disk.
        _ = EngineSetup.ownCDHash()
        CommandLineMode.runIfRequested()
        AppLifecycle.shared.start()
        AppearancePreference.applyStored()
    }

    private var viewModel: VPNViewModel? { lifecycle.viewModel }

    private var statusImageState: SwanStatusImages.State {
        switch viewModel?.state ?? .disconnected {
        case .disconnected: .disconnected
        case .connecting: .connecting
        case .connected, .disconnecting: .connected
        }
    }

    var body: some Scene {
        MenuBarExtra(isInserted: Binding(get: { viewModel != nil }, set: { _ in })) {
            if let viewModel { MenuBarView().environment(viewModel) }
        } label: {
            Image(nsImage: SwanStatusImages.image(for: statusImageState))
                .renderingMode(.original)
                .accessibilityLabel("SwanBar")
                .accessibilityValue(viewModel?.statusText ?? "")
        }
        .menuBarExtraStyle(.window)

        // Both windows are fixed width and resize vertically only (issue #17). SwiftUI sets
        // the minimum from the content; FixedWidthWindow sets the matching native maximum.
        Window("VPN Diagnostics", id: "diagnostics") {
            if let viewModel { VPNDiagnosticsView().environment(viewModel) }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: WindowSizePolicy.diagnostics.width, height: WindowSizePolicy.diagnostics.defaultHeight)

        Window("SwanBar Settings", id: "settings") {
            if let viewModel {
                SettingsView()
                    .environment(viewModel)
                    .environment(\.otaHandoverCompleted, lifecycle.completedUpdate)
            }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: WindowSizePolicy.settings.width, height: WindowSizePolicy.settings.defaultHeight)
    }
}

extension EnvironmentValues {
    @Entry var otaHandoverCompleted = false
}
