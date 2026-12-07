//
//  SettingsView.swift
//  SwanBar
//

import SwiftUI

struct SettingsView: View {
    @Environment(VPNViewModel.self) private var viewModel
    @State private var path = NavigationPath()
    @State private var showsEngineDetails = false
    @AppStorage(AppearancePreference.storageKey) private var appearance: AppearancePreference = .system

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
                        Picker("Appearance", selection: $appearance) {
                            ForEach(AppearancePreference.allCases) { option in
                                Text(option.title).tag(option)
                            }
                        }
                        Toggle("Show public IP address", isOn: Binding(
                            get: { viewModel.lookUpPublicIP },
                            set: { viewModel.lookUpPublicIP = $0 }
                        ))
                    } header: {
                        Text("Privacy & Appearance")
                    } footer: {
                        Text("Looks up your public IP with api.ipify.org after connecting, which tells that service your IP address.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    SoftwareUpdateSettings().id("software-update")

                    Section {
                        engineStatus
                        if let status = viewModel.helperStatus {
                            ForEach(status.integrityProblems, id: \.self) { problem in
                                Label(problem, systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            ForEach(status.portConflicts, id: \.self) { conflict in
                                Label("Also using the VPN ports: \(conflict)", systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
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
                        if viewModel.engineState == .ready || viewModel.engineMessage != nil {
                            DisclosureGroup("Details", isExpanded: $showsEngineDetails) {
                                if viewModel.engineState == .ready {
                                    LabeledContent("Engine", value: "Bundled strongSwan")
                                    if let engineID = viewModel.helperStatus?.engineID {
                                        LabeledContent("Version") {
                                            Text(verbatim: engineID).textSelection(.enabled)
                                        }
                                    }
                                }
                                if let engineMessage = viewModel.engineMessage {
                                    Text(engineMessage)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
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
        .fixedWidthWindow(.settings)
        .onChange(of: appearance, initial: false) { _, newValue in newValue.apply() }
        .task {
            await viewModel.refreshEngineState()
            if viewModel.engineState == .ready {
                viewModel.helperStatus = try? await viewModel.fetchHelperStatus()
            }
        }
    }

    /// One line with the engine's state; the full reason stays readable and selectable.
    @ViewBuilder
    private var engineStatus: some View {
        switch viewModel.engineState {
        case .ready:
            Label {
                Text("Ready")
            } icon: {
                Circle().fill(.green).frame(width: 8, height: 8)
            }
            .accessibilityLabel("VPN engine ready")
        case .notBundled:
            Text("This build doesn't include the VPN engine.")
                .foregroundStyle(.secondary)
        case .needsInstall(let reason):
            Label {
                Text(reason)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Circle().fill(.orange).frame(width: 8, height: 8)
            }
        }
    }
}

#Preview {
    SettingsView()
        .environment(VPNViewModel())
}
