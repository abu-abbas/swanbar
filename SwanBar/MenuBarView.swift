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
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 280)
    }

    private var header: some View {
        HStack {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text("SwanBar")
                    .font(.headline)
                Text(viewModel.statusText)
                    .font(.caption)
                    .foregroundStyle(viewModel.lastErrorMessage != nil ? .red : .secondary)
                    .lineLimit(2)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { viewModel.isConnected || viewModel.state == .connecting },
                set: { _ in viewModel.toggleConnection() }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .disabled(viewModel.state == .connecting || viewModel.state == .disconnecting
                || (viewModel.state == .disconnected && viewModel.engineState != .ready))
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
        HStack {
            Image(systemName: "shield.lefthalf.filled")
                .foregroundStyle(.secondary)
            Text(viewModel.profileName)
                .font(.callout)
            Spacer()
            if viewModel.profiles.count > 1 {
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
                } label: {
                    Text("IKEv1 · PSK+XAuth")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(viewModel.state != .disconnected)
            } else {
                Text("IKEv1 · PSK+XAuth")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack {
            Button {
                openWindow(id: "settings")
            } label: {
                Label("Settings…", systemImage: "gearshape")
            }
            .buttonStyle(.plain)
            .font(.caption)

            Button {
                viewModel.saveDiagnosticLog()
            } label: {
                Label("Diagnostics…", systemImage: "stethoscope")
            }
            .buttonStyle(.plain)
            .font(.caption)

            Spacer()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.caption)
        }
        .foregroundStyle(.secondary)
    }

    private var statusColor: Color {
        switch viewModel.state {
        case .connected: return .green
        case .connecting, .disconnecting: return .yellow
        case .disconnected: return .secondary
        }
    }

    private func formattedRate(_ bytesPerSecond: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .binary) + "/s"
    }
}

#Preview {
    MenuBarView()
        .environment(VPNViewModel())
}
