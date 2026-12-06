//
//  MenuBarView.swift
//  SwanBar
//

import SwiftUI

struct MenuBarView: View {
    @Environment(VPNViewModel.self) private var viewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if viewModel.engineNeedsSetup {
                engineSetupPrompt
            }
            if viewModel.engineInstallErrorDetails != nil {
                Button("Setup Error Details…") {
                    viewModel.showEngineInstallError()
                }
            }
            if let credentialProblem = viewModel.credentialAccessMessage {
                Text(credentialProblem).font(.caption).textSelection(.enabled)
            }
            if let updateRecovery = viewModel.updateRecoveryMessage {
                Text(updateRecovery).font(.caption).textSelection(.enabled)
                if !viewModel.recoveringFromUpdate {
                    Button("Retry Helper Connection") { viewModel.retryRecoveryAfterFailedUpdate() }
                }
            }
            if let recovery = viewModel.sessionRecoveryMessage {
                Text(recovery).font(.caption).textSelection(.enabled)
                Button("Retry Session Recovery") { viewModel.adoptExistingTunnel() }
                    .disabled(viewModel.reconcilingSession || viewModel.otaInstallationInProgress)
            }
            TrafficGraphView(samples: viewModel.trafficHistory)
                .frame(height: 80)
            trafficStats
            if !viewModel.connectSteps.isEmpty {
                connectStepsView
            }
            if let details = viewModel.connectionDetails {
                Divider()
                connectionDetailsView(details)
            }
            Divider()
            profileRow
            connectionAction
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 306)
    }

    private var header: some View {
        HStack {
            SwanMark(muted: viewModel.state == .disconnected, connecting: viewModel.state == .connecting)
                .frame(width: 36, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text("SwanBar").font(.headline)
                Label {
                    HStack(spacing: 4) {
                        Text(viewModel.statusText).lineLimit(2)
                        if viewModel.isConnected, let start = viewModel.connectedSince {
                            Text(start, style: .timer).monospacedDigit()
                        }
                    }
                } icon: {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if let update = viewModel.verifiedUpdate, update.release.expiresAt > Date() {
                Button {
                    viewModel.softwareUpdateNavigationRequest = UUID()
                    openWindow(id: "settings")
                } label: {
                    Image(systemName: "arrow.down.circle")
                }
                .help("Verified update available")
                .accessibilityLabel("Verified update available")
                .buttonStyle(.borderless)
            }
        }
    }

    private var connectionAction: some View {
        Button {
            viewModel.toggleConnection()
        } label: {
            Label(connectionActionTitle, systemImage: viewModel.isConnected ? "stop.fill" : "play.fill")
                .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        .disabled(viewModel.state == .connecting || viewModel.state == .disconnecting
                  || (viewModel.state == .disconnected && !viewModel.canConnect))
    }

    private var connectionActionTitle: String {
        switch viewModel.state {
        case .connected: return "Disconnect"
        case .connecting: return "Connecting…"
        case .disconnecting: return "Disconnecting…"
        case .disconnected: return "Connect"
        }
    }

    private var engineSetupPrompt: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .needsInstall(let reason) = viewModel.engineState {
                Text(reason)
                    .font(.caption)
            }
            HStack {
                Button("Set Up VPN Engine…") {
                    viewModel.setUpEngine()
                }
                .disabled(viewModel.isSettingUpEngine)
                if viewModel.isSettingUpEngine {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            if let message = viewModel.engineMessage {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private var trafficStats: some View {
        HStack(spacing: 16) {
            Label(formattedRate(viewModel.downloadBytesPerSecond), systemImage: "arrow.down")
                .foregroundStyle(.secondary)
            Label(formattedRate(viewModel.uploadBytesPerSecond), systemImage: "arrow.up")
                .foregroundStyle(.secondary)
        }
        .font(.caption.monospacedDigit())
    }

    private var connectStepsView: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(viewModel.connectSteps) { step in
                Label(step.text, systemImage: step.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(step.isWarning ? .yellow : .secondary)
            }
        }
        .font(.caption2)
    }

    private func connectionDetailsView(_ details: VPNConnectionDetails) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("CONNECTION DETAILS")
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
            detailRow("VPN IP", details.virtualIP ?? "—")
            detailRow("Public IP", viewModel.lookUpPublicIP ? (details.publicIP ?? "—") : "Off")
            detailRow("DNS Servers", details.dnsServers.isEmpty ? "—" : "\(details.dnsServers.count) configured")
            if let hostname = details.internalTestHostname {
                detailRow(hostname, details.internalTestResult ?? "checking…")
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.caption2.monospacedDigit())
    }

    private var profileRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("VPN Profile").font(.caption).foregroundStyle(.secondary)
            Menu {
                ForEach(viewModel.profiles) { profile in
                    Button {
                        viewModel.selectProfile(profile.id)
                    } label: {
                        if profile.id == viewModel.activeProfileID {
                            Label(profile.displayName, systemImage: "checkmark")
                        } else {
                            Text(profile.displayName)
                        }
                    }
                }
                Divider()
                Button("Manage Profiles…") { openWindow(id: "settings") }
            } label: {
                Label(viewModel.profileName, systemImage: "shield")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityLabel("VPN Profile")
            .accessibilityValue(viewModel.profileName)
            .disabled(viewModel.state != .disconnected)
        }
    }

    private var footer: some View {
        HStack {
            footerButton("Diagnostics", icon: "waveform.path.ecg") { openWindow(id: "diagnostics") }
            footerButton("Settings", icon: "gearshape") { openWindow(id: "settings") }
            footerButton("Quit", icon: "power") { NSApplication.shared.terminate(nil) }
        }
    }

    private func footerButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).accessibilityHidden(true)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderless)
    }

    private var statusColor: Color {
        switch viewModel.state {
        case .connected: return .green
        case .connecting, .disconnecting: return .yellow
        case .disconnected: return .secondary
        }
    }

    private func formattedRate(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond <= 0 { return "0 KB/s" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .binary) + "/s"
    }
}

#Preview {
    MenuBarView()
        .environment(VPNViewModel())
}
