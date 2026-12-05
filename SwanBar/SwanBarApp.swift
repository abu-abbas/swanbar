//
//  SwanBarApp.swift
//  SwanBar
//

import AppKit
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
                    catch { NSApp.terminate(nil) }
                }
            }
        }
    }

    var body: some Scene {
        MenuBarExtra("SwanBar", systemImage: viewModel.isConnected ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle") {
            MenuBarView()
                .environment(viewModel)
        }
        .menuBarExtraStyle(.window)

        Window("SwanBar Settings", id: "settings") {
            SettingsView()
                .environment(viewModel)
        }
        .windowResizability(.contentSize)
    }
}
