//
//  SwanBarApp.swift
//  SwanBar
//

import AppKit
import OSLog
import SwiftUI

@main
struct SwanBarApp: App {
    @State private var viewModel: VPNViewModel

    init() {
        CommandLineMode.runIfRequested()
        _viewModel = State(initialValue: VPNViewModel())
        // Schedule after returning from app initialization so a process that
        // fails during startup cannot acknowledge the transaction.
        if let argument = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("--ota-startup=") }),
           let id = UUID(uuidString: String(argument.dropFirst("--ota-startup=".count))) {
            DispatchQueue.main.async {
                Task {
                    do { try await HelperClient.shared.confirmOTAStartup(id) }
                    catch {
                        Logger(subsystem: PrivilegedPaths.appBundleIdentifier, category: "OTAStartup")
                            .error("Update startup verification failed: \(String(describing: error), privacy: .private)")
                        NSApp.terminate(nil)
                    }
                }
            }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environment(viewModel)
        } label: {
            SwanMark(muted: viewModel.state == .disconnected, connecting: viewModel.state == .connecting)
                .frame(width: 25, height: 19)
                .accessibilityHidden(false)
                .accessibilityLabel("SwanBar")
                .accessibilityValue(viewModel.statusText)
        }
        .menuBarExtraStyle(.window)

        Window("VPN Diagnostics", id: "diagnostics") {
            VPNDiagnosticsView()
                .environment(viewModel)
        }

        Window("SwanBar Settings", id: "settings") {
            SettingsView()
                .environment(viewModel)
        }
        .windowResizability(.contentSize)
    }
}
