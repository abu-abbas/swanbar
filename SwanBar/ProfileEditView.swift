//
//  ProfileEditView.swift
//  SwanBar
//

import SwiftUI

struct ProfileEditView: View {
    @Environment(VPNViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss

    let profileID: String

    @State private var displayName = ""
    @State private var gateway = ""
    @State private var xauthUsername = ""
    @State private var localID = ""
    @State private var remoteTrafficSelectors = ""
    @State private var internalTestHostname = ""
    @State private var splitDNSDomains = ""
    @State private var ikeRows: [ProposalRow] = []
    @State private var ikeDHGroups: Set<Int> = []
    @State private var espRows: [ProposalRow] = []
    @State private var espDHGroups: Set<Int> = []
    @State private var ikeLifetimeSeconds = ""
    @State private var childLifetimeSeconds = ""
    @State private var deadPeerDetectionEnabled = true
    @State private var forceUDPEncapsulation = true
    @State private var psk = ""
    @State private var xauthPassword = ""
    @State private var statusMessage: String?
    @State private var showAdvanced = false

    private var isActive: Bool { viewModel.activeProfileID == profileID }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(.leading, 20)
            .padding(.trailing, 20)
            .padding(.top, 20)
            .padding(.bottom, 12)
            .background(.windowBackground)
            .zIndex(1)

            Form {
                Section {
                    Toggle("Use This Profile", isOn: Binding(
                        get: { isActive },
                        set: { newValue in
                            if newValue {
                                viewModel.selectProfile(profileID)
                            }
                        }
                    ))
                    .disabled(isActive || viewModel.state != .disconnected)
                }

                Section("Connection") {
                    TextField("Name", text: $displayName).padding(.vertical, 4)
                    TextField("Remote Gateway", text: $gateway).padding(.vertical, 4)
                    SecureField("Pre-shared key", text: $psk).padding(.vertical, 4)
                    TextField("XAuth username", text: $xauthUsername).padding(.vertical, 4)
                    SecureField("XAuth password", text: $xauthPassword).padding(.vertical, 4)
                }

                Section {
                    Button {
                        withAnimation { showAdvanced.toggle() }
                    } label: {
                        HStack {
                            Text("Advanced Settings")
                            Spacer()
                            Image(systemName: showAdvanced ? "chevron.up" : "chevron.down")
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 4)
                }

                if showAdvanced {
                    Section("Network") {
                        TextField("Local ID (optional)", text: $localID).padding(.vertical, 4)
                        TextField("Remote subnets (comma separated)", text: $remoteTrafficSelectors).padding(.vertical, 4)
                        TextField("Internal domains (comma separated)", text: $splitDNSDomains).padding(.vertical, 4)
                        TextField("Internal test hostname (optional)", text: $internalTestHostname).padding(.vertical, 4)
                        Toggle("Dead Peer Detection", isOn: $deadPeerDetectionEnabled).padding(.vertical, 4)
                        Toggle("NAT Traversal", isOn: $forceUDPEncapsulation).padding(.vertical, 4)
                    }

                    Section("Phase 1 (IKE)") {
                        ProposalRowEditor(title: "IKE Proposal", rows: $ikeRows)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("DH Group")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            DHGroupPicker(selectedGroups: $ikeDHGroups)
                        }
                        TextField("Key Life (seconds)", text: $ikeLifetimeSeconds).padding(.vertical, 4)
                    }

                    Section("Phase 2 (ESP)") {
                        ProposalRowEditor(title: "ESP Proposal", rows: $espRows)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("PFS DH Group (none = PFS off)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            DHGroupPicker(selectedGroups: $espDHGroups)
                        }
                        TextField("Key Life (seconds)", text: $childLifetimeSeconds).padding(.vertical, 4)
                    }
                }

                Section {
                    Text("Secrets are stored in the Keychain, never in a plain config file.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let statusMessage {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                if viewModel.profiles.count > 1 {
                    Button("Delete Profile", role: .destructive) {
                        viewModel.deleteProfile(profileID)
                        dismiss()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                }
                Spacer()
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(.leading, 20)
            .padding(.trailing, 20)
            .padding(.bottom, 14)
            .padding(.top, 6)
        }
        .navigationTitle(displayName.isEmpty ? "New Profile" : displayName)
        .navigationBarBackButtonHidden(true)
        .onAppear(perform: load)
    }

    private func load() {
        guard let profile = viewModel.profiles.first(where: { $0.id == profileID }) else { return }
        displayName = profile.displayName
        gateway = profile.gateway
        xauthUsername = profile.xauthUsername
        localID = profile.localID
        remoteTrafficSelectors = profile.remoteTrafficSelectors.joined(separator: ", ")
        internalTestHostname = profile.internalTestHostname
        splitDNSDomains = profile.splitDNSDomains.joined(separator: ", ")
        (ikeRows, ikeDHGroups) = ProposalRow.parse(profile.ikeProposals)
        (espRows, espDHGroups) = ProposalRow.parse(profile.espProposals)
        ikeLifetimeSeconds = String(profile.ikeLifetimeSeconds)
        childLifetimeSeconds = String(profile.childLifetimeSeconds)
        deadPeerDetectionEnabled = profile.deadPeerDetectionEnabled
        forceUDPEncapsulation = profile.forceUDPEncapsulation
        psk = VPNKeychainStore.get(profile.id, kind: .psk) ?? ""
        xauthPassword = VPNKeychainStore.get(profile.id, kind: .xauthPassword) ?? ""
    }

    private func save() {
        guard var profile = viewModel.profiles.first(where: { $0.id == profileID }) else { return }
        profile.displayName = displayName
        profile.gateway = gateway
        profile.xauthUsername = xauthUsername
        profile.localID = localID
        profile.remoteTrafficSelectors = splitList(remoteTrafficSelectors)
        profile.internalTestHostname = internalTestHostname.trimmingCharacters(in: .whitespaces)
        profile.splitDNSDomains = splitList(splitDNSDomains)
        profile.ikeProposals = ProposalRow.build(rows: ikeRows, dhGroups: ikeDHGroups)
        profile.espProposals = ProposalRow.build(rows: espRows, dhGroups: espDHGroups)
        profile.ikeLifetimeSeconds = Int(ikeLifetimeSeconds) ?? profile.ikeLifetimeSeconds
        profile.childLifetimeSeconds = Int(childLifetimeSeconds) ?? profile.childLifetimeSeconds
        profile.deadPeerDetectionEnabled = deadPeerDetectionEnabled
        profile.forceUDPEncapsulation = forceUDPEncapsulation

        do {
            if !psk.isEmpty {
                try VPNKeychainStore.set(psk, for: profile.id, kind: .psk)
            }
            if !xauthPassword.isEmpty {
                try VPNKeychainStore.set(xauthPassword, for: profile.id, kind: .xauthPassword)
            }
            viewModel.updateProfile(profile)
            statusMessage = "Saved."
        } catch {
            statusMessage = "Couldn't save: \(error)"
        }
    }

    private func splitList(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

#Preview {
    let viewModel = VPNViewModel()
    return NavigationStack {
        ProfileEditView(profileID: viewModel.activeProfileID)
    }
    .environment(viewModel)
}
