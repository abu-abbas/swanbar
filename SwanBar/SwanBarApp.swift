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

    func start() {
        if let argument = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("--ota-startup=") }) {
            guard let id = UUID(uuidString: String(argument.dropFirst("--ota-startup=".count))) else { exit(1) }
            DispatchQueue.main.async { Task { await self.completeHandover(id) } }
        } else if CommandLine.arguments.contains("--setup-relaunch"),
                  Bundle.main.bundleURL.path == PrivilegedPaths.installedApp {
            DispatchQueue.main.async { Task { await self.completeHandover(nil) } }
        } else {
            do {
                guard let launchGate = try AppInstanceLease.acquire(purpose: .handover) else { exit(0) }
                try withExtendedLifetime(launchGate) {
                    guard try claimUI() else { exit(0) }
                    viewModel = VPNViewModel()
                }
            } catch { exit(1) }
        }
    }

    // The successor can authenticate and confirm engine health while the
    // predecessor is still waiting for the installer. It has no status item,
    // view model, or VPN operations until the predecessor exits.
    private func completeHandover(_ id: UUID?) async {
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
            if let id {
                let path = Bundle.main.bundleURL.resolvingSymlinksInPath()
                let installedPath = URL(fileURLWithPath: PrivilegedPaths.installedApp).resolvingSymlinksInPath()
                // LaunchServices can start the authenticated app from a
                // translocated read-only image. Path alone does not authenticate
                // it: the helper still requires the installed CDHash and nonce.
                guard path.path == installedPath.path ||
                        (path.pathComponents.contains("AppTranslocation") && path.lastPathComponent == installedPath.lastPathComponent) else {
                    logger.error("OTA candidate launched outside Applications or App Translocation.")
                    throw CocoaError(.fileReadNoPermission)
                }
                do {
                    try await HelperClient.shared.confirmOTAStartup(id)
                } catch {
                    logger.error("The trusted helper rejected startup confirmation: \(String(describing: error), privacy: .private)")
                    throw error
                }
                HelperClient.shared.release()
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(90))
            while ContinuousClock.now < deadline {
                if predecessors.allSatisfy(\.isTerminated), try claimUI() {
                    if id != nil, EngineSetup.state() != .ready {
                        logger.error("OTA component verification failed after handover.")
                        throw CocoaError(.fileReadNoPermission)
                    }
                    completedUpdate = id != nil
                    viewModel = VPNViewModel()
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

@main
struct SwanBarApp: App {
    @State private var lifecycle = AppLifecycle.shared

    init() {
        CommandLineMode.runIfRequested()
        AppLifecycle.shared.start()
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

        Window("VPN Diagnostics", id: "diagnostics") {
            if let viewModel { VPNDiagnosticsView().environment(viewModel) }
        }

        Window("SwanBar Settings", id: "settings") {
            if let viewModel {
                SettingsView()
                    .environment(viewModel)
                    .environment(\.otaHandoverCompleted, lifecycle.completedUpdate)
            }
        }
        .windowResizability(.contentSize)
    }
}

extension EnvironmentValues {
    @Entry var otaHandoverCompleted = false
}
