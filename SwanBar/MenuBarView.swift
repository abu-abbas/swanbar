//
//  MenuBarView.swift
//  SwanBar
//

import SwiftUI

struct MenuBarView: View {
    @Environment(VPNViewModel.self) private var viewModel
    @Environment(\.openWindow) private var openWindow
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            banners
            profileSelector
            if viewModel.isConnected {
                traffic
            }
            if !viewModel.connectSteps.isEmpty || viewModel.connectionDetails != nil {
                connectionSection
            }
            connectionAction
            Divider()
            footer
        }
        .padding(16)
        .frame(width: WindowSizePolicy.popoverWidth)
        .fixedSize(horizontal: false, vertical: true)
        // No background of its own: the menu bar window's native translucent material shows through.
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            SwanMark(muted: viewModel.state == .disconnected, connecting: viewModel.state == .connecting)
                .frame(width: 30, height: 23)
                .accessibilityHidden(true)
            Text("SwanBar").font(.headline)
            Spacer(minLength: 8)
            if let update = viewModel.verifiedUpdate, update.release.expiresAt > Date() {
                Button {
                    viewModel.softwareUpdateNavigationRequest = UUID()
                    show("settings")
                } label: {
                    Image(systemName: "arrow.down.circle")
                }
                .help("Verified update available")
                .accessibilityLabel("Verified update available")
                .buttonStyle(.borderless)
            }
            statusLabel
        }
    }

    private var statusLabel: some View {
        HStack(spacing: 5) {
            Circle().fill(statusColor).frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(stateTitle)
            if viewModel.isConnected, let start = viewModel.connectedSince {
                Text(start, style: .timer).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(statusTextColor)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Status")
        .accessibilityValue(viewModel.statusText)
    }

    private var stateTitle: String {
        switch viewModel.state {
        case .connected: "Connected"
        case .connecting: "Connecting…"
        case .disconnecting: "Disconnecting…"
        case .disconnected: "Disconnected"
        }
    }

    // MARK: Banners

    /// Errors and recovery steps wrap in full and stay selectable; actionable text is never cut short.
    @ViewBuilder
    private var banners: some View {
        if viewModel.engineNeedsSetup {
            Banner(tone: .warning) {
                if case .needsInstall(let reason) = viewModel.engineState {
                    BannerText(reason)
                }
                HStack {
                    Button("Set Up VPN Engine…") { viewModel.setUpEngine() }
                        .disabled(viewModel.isSettingUpEngine)
                    if viewModel.isSettingUpEngine {
                        ProgressView().controlSize(.small)
                    }
                }
                if let message = viewModel.engineMessage {
                    BannerText(message).foregroundStyle(.secondary)
                }
            }
        }
        if viewModel.engineInstallErrorDetails != nil {
            Button("Setup Error Details…") { viewModel.showEngineInstallError() }
        }
        if let credentialProblem = viewModel.credentialAccessMessage {
            Banner(tone: .error) { BannerText(credentialProblem) }
        }
        if let error = viewModel.lastErrorMessage, viewModel.credentialAccessMessage == nil {
            Banner(tone: .error) {
                // Capped as a backstop: a long error must never push Quit off the screen.
                // The full text is behind Error Details.
                BannerText(error, lineLimit: 6)
                if viewModel.lastErrorDetails != nil {
                    Button("Error Details…") { viewModel.showLastErrorDetails() }
                        .controlSize(.small)
                }
            }
        }
        if let updateRecovery = viewModel.updateRecoveryMessage {
            Banner(tone: .warning) {
                BannerText(updateRecovery)
                if !viewModel.recoveringFromUpdate {
                    Button("Retry Helper Connection") { viewModel.retryRecoveryAfterFailedUpdate() }
                }
            }
        }
        if let recovery = viewModel.sessionRecoveryMessage {
            Banner(tone: .warning) {
                BannerText(recovery)
                Button("Retry Session Recovery") { viewModel.adoptExistingTunnel() }
                    .disabled(viewModel.reconcilingSession || viewModel.otaInstallationInProgress)
            }
        }
    }

    // MARK: Profile selector

    private var profileSelector: some View {
        let text = ProfileSelectorText(displayName: viewModel.profileName,
                                       username: viewModel.activeProfile.xauthUsername)
        return Menu {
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
            Button("Manage Profiles…") { show("settings") }
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(text.title)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(text.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 50, maxHeight: 50)
            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("VPN Profile")
        .accessibilityValue(text.hasUsername ? "\(text.title), \(text.subtitle)" : text.title)
        .help(text.hasUsername ? "\(text.title) · \(text.subtitle)" : text.title)
        .disabled(viewModel.state != .disconnected)
    }

    // MARK: Traffic

    private var traffic: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Text("Traffic").font(.subheadline.weight(.semibold))
                Spacer()
                Label(TrafficPresentation.rate(viewModel.downloadBytesPerSecond), systemImage: "arrow.down")
                    .accessibilityLabel("Download \(TrafficPresentation.rate(viewModel.downloadBytesPerSecond))")
                Label(TrafficPresentation.rate(viewModel.uploadBytesPerSecond), systemImage: "arrow.up")
                    .accessibilityLabel("Upload \(TrafficPresentation.rate(viewModel.uploadBytesPerSecond))")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            if TrafficPresentation.showsGraph(connected: viewModel.isConnected,
                                              sampleCount: viewModel.trafficHistory.count) {
                TrafficGraphView(samples: viewModel.trafficHistory)
                    .frame(height: 48)
                    .accessibilityHidden(true)
            }
        }
    }

    // MARK: Connection checklist and details

    private var connectionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !viewModel.connectSteps.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(viewModel.connectSteps) { step in
                        Label {
                            Text(step.text)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: step.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(step.isWarning ? Color.orange : Color.green)
                        }
                    }
                }
                .font(.caption)
            }
            if let details = viewModel.connectionDetails {
                DisclosureGroup("Connection Details", isExpanded: $showsDetails) {
                    VStack(alignment: .leading, spacing: 3) {
                        detailRow("VPN IP", details.virtualIP ?? "—")
                        detailRow("Public IP", viewModel.lookUpPublicIP ? (details.publicIP ?? "—") : "Off")
                        detailRow("DNS Servers", details.dnsServers.isEmpty ? "—" : "\(details.dnsServers.count) configured")
                        if let hostname = details.internalTestHostname {
                            detailRow(hostname, details.internalTestResult ?? "checking…")
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(value)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .font(.caption.monospacedDigit())
    }

    // MARK: Connect / Disconnect

    private var connectionAction: some View {
        Button {
            viewModel.toggleConnection()
        } label: {
            Label(connectionActionTitle, systemImage: viewModel.isConnected ? "stop.fill" : "play.fill")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: 8))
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

    /// Opens Settings or Diagnostics in front of other apps.
    private func show(_ id: String) {
        openWindow(id: id)
        AppWindowPresence.activateAfterOpening()
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 4) {
            footerButton("Diagnostics", icon: "waveform.path.ecg") { show("diagnostics") }
            footerButton("Settings", icon: "gearshape") { show("settings") }
            Spacer()
            footerButton("Quit", icon: "power") { NSApplication.shared.terminate(nil) }
        }
    }

    private func footerButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .labelStyle(.titleAndIcon)
                .font(.callout)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }

    // MARK: Colors

    private var statusColor: Color {
        switch viewModel.state {
        case .connected: .green
        case .connecting, .disconnecting: .orange
        case .disconnected: .secondary
        }
    }

    private var statusTextColor: Color {
        viewModel.isConnected ? .green : .secondary
    }
}

/// A compact tinted panel for errors, warnings and recovery steps.
private struct Banner<Content: View>: View {
    enum Tone { case warning, error }
    let tone: Tone
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) { content }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background((tone == .error ? Color.red : Color.orange).opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Banner text wraps fully and can be selected and copied.
private struct BannerText: View {
    let text: String
    let lineLimit: Int?
    init(_ text: String, lineLimit: Int? = nil) {
        self.text = text
        self.lineLimit = lineLimit
    }

    var body: some View {
        Text(verbatim: text)
            .font(.caption)
            .lineLimit(lineLimit)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview {
    MenuBarView()
        .environment(VPNViewModel())
}
