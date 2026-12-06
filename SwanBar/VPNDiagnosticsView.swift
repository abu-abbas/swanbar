import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VPNDiagnosticsView: View {
    @Environment(VPNViewModel.self) private var vpn
    @AppStorage("vpnDiagnosticHistory") private var historyData = Data()
    @State private var selected: UUID?
    @State private var task: Task<Void, Never>?
    @State private var endpoint = ""
    @State private var confirmTransfer = false
    @State private var confirmClear = false
    @State private var message: String?

    private var history: [DiagnosticReport] {
        (try? JSONDecoder().decode([DiagnosticReport].self, from: historyData)) ?? []
    }

    private var report: DiagnosticReport? {
        history.first { $0.id == selected } ?? history.first
    }

    var body: some View {
        Form {
            Section("Connection") {
                LabeledContent("Profile", value: vpn.profileName)
                LabeledContent("Status", value: vpn.statusText)
                LabeledContent("Authentication", value: "IKEv1 · PSK+XAuth")
                LabeledContent("Engine", value: vpn.helperStatus?.engineID ?? "Unknown")
                HStack {
                    Button("Run Diagnostics", action: run)
                        .disabled(task != nil || vpn.state == .connecting || vpn.state == .disconnecting)
                    if task != nil {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { task?.cancel() }
                    }
                }
                if let message { Text(message).foregroundStyle(.secondary) }
            }
            Section("Throughput") {
                TextField("HTTPS download endpoint", text: $endpoint)
                Text("Use an endpoint you are authorized to test. Downloads up to 8 MiB. IPsec traversal is unverified.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Test Download…") { confirmTransfer = true }
                    .disabled(task != nil || VPNDiagnostics.throughputURL(endpoint) == nil
                              || vpn.state == .connecting || vpn.state == .disconnecting)
            }
            Section("Local History") {
                if !history.isEmpty {
                    Picker("Report", selection: Binding(get: { report?.id }, set: { selected = $0 })) {
                        ForEach(history) { item in
                            Text(item.date.formatted(date: .abbreviated, time: .standard)).tag(Optional(item.id))
                        }
                    }
                }
                if let report {
                    Text(report.summary).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    HStack {
                        Button("Copy Redacted Report") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(report.summary, forType: .string)
                        }
                        Button("Export…") { export(report) }
                        Button("Clear History…", role: .destructive) { confirmClear = true }
                            .disabled(task != nil)
                    }
                } else {
                    Text("No reports yet.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 560, minHeight: 480)
        .confirmationDialog("Start a download from the specified endpoint?", isPresented: $confirmTransfer) {
            Button("Start Download", action: throughput)
        }
        .confirmationDialog("Delete the local diagnostic history?", isPresented: $confirmClear) {
            Button("Delete History", role: .destructive) {
                historyData = Data()
                selected = nil
            }
        }
        .onDisappear { task?.cancel() }
        .onChange(of: vpn.state) { _, _ in task?.cancel() }
        .onChange(of: vpn.activeProfileID) { _, _ in task?.cancel() }
    }

    private func run() {
        let profile = vpn.activeProfile
        let connected = vpn.isConnected
        start {
            try await VPNDiagnostics.run(gateway: profile.gateway, hostname: profile.internalTestHostname, connected: connected)
        }
    }

    private func throughput() {
        guard let url = VPNDiagnostics.throughputURL(endpoint) else { return }
        let connected = vpn.isConnected
        start {
            var result = DiagnosticReport(connected: connected)
            result.downloadMbps = try await VPNDiagnostics.download(url)
            result.checks.append(.init(name: "Download", outcome: result.downloadMbps == nil
                ? "No measurement within test bounds" : "Measured. IPsec traversal unverified."))
            return result
        }
    }

    private func start(_ operation: @escaping @MainActor () async throws -> DiagnosticReport) {
        guard task == nil else { return }
        message = nil
        task = Task {
            defer { task = nil }
            do {
                let result = try await operation()
                try Task.checkCancellation()
                historyData = try JSONEncoder().encode(Array(([result] + history).prefix(20)))
                selected = result.id
            } catch is CancellationError {
                message = "Diagnostics cancelled."
            } catch {
                message = "Could not save the diagnostic report."
            }
        }
    }

    private func export(_ report: DiagnosticReport) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText, .json, .init(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "SwanBar-diagnostics.txt"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let data = switch url.pathExtension.lowercased() {
                case "json": try JSONEncoder().encode(report)
                case "md": Data(("# SwanBar VPN Diagnostics\n\n" + report.summary.split(separator: "\n").dropFirst().map { "- " + $0 }.joined(separator: "\n")).utf8)
                default: Data(report.summary.utf8)
                }
                try data.write(to: url, options: .atomic)
            } catch {
                message = "Could not export the diagnostic report."
            }
        }
    }
}
