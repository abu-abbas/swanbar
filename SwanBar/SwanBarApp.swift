//
//  SwanBarApp.swift
//  SwanBar
//

import SwiftUI

@main
struct SwanBarApp: App {
    @State private var viewModel: VPNViewModel

    init() {
        CommandLineMode.runIfRequested()
        _viewModel = State(initialValue: VPNViewModel())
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
