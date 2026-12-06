import AppKit
import OSLog
import SwiftUI

@MainActor
private final class AppLifecycle {
    static let shared = AppLifecycle()
    static let recoveryJob = "/Library/LaunchDaemons/io.github.abu-abbas.SwanBar.ota-recovery.plist"
    private var lease: AppInstanceLease?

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

}

@main
struct SwanBarApp: App {
    @State private var viewModel: VPNViewModel?
    @State private var completedUpdate = false

    init() {
        CommandLineMode.runIfRequested()
        if let argument = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("--ota-startup=") }) {
            guard let id = UUID(uuidString: String(argument.dropFirst("--ota-startup=".count))) else { exit(1) }
            _viewModel = State(initialValue: nil)
            DispatchQueue.main.async { Task { await completeHandover(id) } }
        } else if CommandLine.arguments.contains("--setup-relaunch"),
                  Bundle.main.bundleURL.path == PrivilegedPaths.installedApp {
            _viewModel = State(initialValue: nil)
            DispatchQueue.main.async { Task { await completeHandover(nil) } }
        } else {
            guard (try? AppLifecycle.shared.claimUI()) == true else { exit(0) }
            _viewModel = State(initialValue: VPNViewModel())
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
        do {
            if let id {
                guard Bundle.main.bundleURL.path == PrivilegedPaths.installedApp,
                      EngineSetup.state() == .ready else { throw CocoaError(.fileReadNoPermission) }
                try await HelperClient.shared.confirmOTAStartup(id)
                HelperClient.shared.release()
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(90))
            while ContinuousClock.now < deadline {
                if predecessors.allSatisfy(\.isTerminated), try AppLifecycle.shared.claimUI() {
                    if id != nil, EngineSetup.state() != .ready {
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
        Logger(subsystem: identifier, category: "OTAStartup")
            .error("SwanBar could not finish the authenticated application handover.")
        NSApp.terminate(nil)
    }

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
                    .environment(\.otaHandoverCompleted, completedUpdate)
            }
        }
        .windowResizability(.contentSize)
    }
}

extension EnvironmentValues {
    @Entry var otaHandoverCompleted = false
}
