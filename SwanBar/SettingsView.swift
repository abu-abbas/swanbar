//
//  SettingsView.swift
//  SwanBar
//

import SwiftUI

struct SettingsView: View {
    @Environment(VPNViewModel.self) private var viewModel
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { scroll in
                Form {
                    Section {
                        ForEach(viewModel.profiles) { profile in
                            NavigationLink(value: profile.id) {
                                HStack {
                                    if profile.id == viewModel.activeProfileID {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.primary)
                                    } else {
                                        Image(systemName: "circle")
                                            .foregroundStyle(.secondary)
                                    }
                                    VStack(alignment: .leading) {
                                        Text(profile.displayName)
                                        Text(profile.gateway.isEmpty ? "No gateway set" : profile.gateway)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text("Profiles")
                            Spacer()
                            Button {
                                let newProfile = viewModel.addProfile()
                                path.append(newProfile.id)
                            } label: {
                                Image(systemName: "plus.circle.fill")
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Section {
                        Toggle("Show public IP address", isOn: Binding(
                            get: { viewModel.lookUpPublicIP },
                            set: { viewModel.lookUpPublicIP = $0 }
                        ))
                    } header: {
                        Text("Privacy")
                    } footer: {
                        Text("Looks up your public IP with api.ipify.org after connecting, which tells that service your IP address.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    SoftwareUpdateSettings().id("software-update")

                    Section {
                        switch viewModel.engineState {
                        case .ready:
                            Text("Bundled strongSwan" + (viewModel.helperStatus?.engineID.map { " (\($0))" } ?? ""))
                        case .notBundled:
                            Text("This build doesn't include the VPN engine.")
                                .foregroundStyle(.secondary)
                        case .needsInstall(let reason):
                            Text(reason)
                                .foregroundStyle(.secondary)
                        }
                        if let status = viewModel.helperStatus {
                            ForEach(status.integrityProblems, id: \.self) { problem in
                                Label(problem, systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(status.portConflicts, id: \.self) { conflict in
                                Label("Also using the VPN ports: \(conflict)", systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack {
                            Spacer()
                            if viewModel.isSettingUpEngine || viewModel.isCheckingEngine {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Button("Check Engine") {
                                viewModel.checkEngine()
                            }
                            .disabled(viewModel.engineState != .ready || viewModel.isCheckingEngine || viewModel.isSettingUpEngine)

                            Button(viewModel.engineNeedsSetup ? "Set Up…" : "Reinstall…") {
                                viewModel.setUpEngine()
                            }
                            .disabled(viewModel.engineState == .notBundled || viewModel.isSettingUpEngine)
                        }
                        if let engineMessage = viewModel.engineMessage {
                            DisclosureGroup("Engine Check Details") {
                                Text(engineMessage)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        if viewModel.engineInstallErrorDetails != nil {
                            Button("Setup Error Details…") {
                                viewModel.showEngineInstallError()
                            }
                        }
                    } header: {
                        Text("VPN Engine")
                    } footer: {
                        if !viewModel.legacyFormulae.isEmpty {
                            Text("Homebrew's strongSwan is still installed but SwanBar no longer uses it. "
                                + "Remove it with \"brew uninstall strongswan\" if nothing else needs it.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .formStyle(.grouped)
                .task(id: viewModel.softwareUpdateNavigationRequest) {
                    guard viewModel.verifiedUpdate != nil else { return }
                    path = NavigationPath()
                    scroll.scrollTo("software-update", anchor: .top)
                }
            }
            .navigationDestination(for: String.self) { profileID in
                ProfileEditView(profileID: profileID)
            }
        }
        .frame(width: 380)
        .frame(minHeight: 420, idealHeight: 480, maxHeight: 760)
        .task {
            await viewModel.refreshEngineState()
            if viewModel.engineState == .ready {
                viewModel.helperStatus = try? await viewModel.fetchHelperStatus()
            }
        }
    }
}

#Preview {
    SettingsView()
        .environment(VPNViewModel())
}
