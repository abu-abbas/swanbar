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
            Form {
                Section {
                    ForEach(viewModel.profiles) { profile in
                        NavigationLink(value: profile.id) {
                            HStack {
                                if profile.id == viewModel.activeProfileID {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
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

                Section("Kernel") {
                    if let info = viewModel.kernelVersionInfo {
                        if info.isUpdateAvailable {
                            Text("StrongSwan v\(info.installedVersion) → v\(info.latestVersion) available")
                        } else {
                            Text("StrongSwan v\(info.installedVersion) (up to date)")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("StrongSwan version unknown")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Spacer()
                        if viewModel.isCheckingForKernelUpdate || viewModel.isUpgradingKernel {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Button("Check for Updates") {
                            viewModel.checkForKernelUpdate()
                        }
                        .disabled(viewModel.isCheckingForKernelUpdate || viewModel.isUpgradingKernel)

                        if viewModel.kernelVersionInfo?.isUpdateAvailable == true {
                            Button("Upgrade") {
                                viewModel.upgradeKernel()
                            }
                            .disabled(viewModel.isUpgradingKernel)
                        }
                    }
                    if let kernelStatusMessage = viewModel.kernelStatusMessage {
                        Text(kernelStatusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationDestination(for: String.self) { profileID in
                ProfileEditView(profileID: profileID)
            }
        }
        .frame(width: 380)
        .frame(minHeight: 420, idealHeight: 480, maxHeight: 760)
        .onAppear {
            viewModel.checkForKernelUpdate()
        }
    }
}

#Preview {
    SettingsView()
        .environment(VPNViewModel())
}
