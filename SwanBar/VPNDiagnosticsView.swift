import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VPNDiagnosticsView: View {
    @Environment(VPNViewModel.self) private var vpn
    @AppStorage("vpnDiagnosticHistory") private var historyData = Data()
    @State private var selected: UUID?
    @State private var task: Task<Void, Never>?
    @State private var endpoint = ""
    @State private var internetEndpoint = ""
    @State private var seconds = 12
    @State private var mebibytes = 8
    @State private var confirmTransfer = false
    @State private var upload = false
    @State private var confirmClear = false
    @State private var message: String?

    private struct HistoryEntry: Codable, Identifiable {
        let profileID: String
        let test: String
        let report: DiagnosticReport
        var id: UUID { report.id }
    }

    private var history: [HistoryEntry] {
        (try? JSONDecoder().decode([HistoryEntry].self, from: historyData)) ?? []
    }

    private var report: DiagnosticReport? {
        (history.first { $0.id == selected } ?? history.first)?.report
    }

    var body: some View {
        Form {
            Section("Connection") {
                LabeledContent("Profile", value: vpn.profileName)
                LabeledContent("Status", value: vpn.statusText)
                if let connectedSince = vpn.connectedSince {
                    LabeledContent("Duration") { Text(connectedSince, style: .timer).monospacedDigit() }
                }
                LabeledContent("Authentication", value: "IKEv1 · PSK+XAuth")
                LabeledContent("Engine", value: vpn.helperStatus?.engineID ?? "Unknown")
                TextField("Optional Internet HTTPS endpoint", text: $internetEndpoint)
                HStack {
                    Button("Run Diagnostics", action: run)
                        .disabled(task != nil || vpn.state == .connecting || vpn.state == .disconnecting
                                  || (!internetEndpoint.isEmpty && VPNDiagnostics.throughputURL(internetEndpoint) == nil))
                    if task != nil {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { task?.cancel() }
                    }
                }
                if let message { Text(message).foregroundStyle(.secondary) }
            }
            Section("Throughput") {
                TextField("Authorized HTTPS endpoint", text: $endpoint)
                Toggle("Measure upload (HTTPS PUT)", isOn: $upload).disabled(task != nil)
                Stepper("Time limit: \(seconds) s", value: $seconds, in: 4...20)
                if !upload {
                    Stepper("Byte limit: \(mebibytes) MiB", value: $mebibytes, in: 1...8)
                }
                Text(upload ? "Uploads a generated 1 MiB sample to an endpoint you authorize for PUT."
                            : "Download route attribution is unverified.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(upload ? "Test Upload…" : "Test Download…") { confirmTransfer = true }
                    .disabled(task != nil || VPNDiagnostics.throughputURL(endpoint) == nil
                              || vpn.state == .connecting || vpn.state == .disconnecting)
                    .confirmationDialog(upload ? "Upload a 1 MiB sample to this endpoint?" : "Download from this endpoint?",
                                        isPresented: $confirmTransfer) {
                        Button(upload ? "Start Upload" : "Start Download", action: throughput)
                    }
            }
            Section("Local History") {
                if !history.isEmpty {
                    Picker("Report", selection: Binding(get: { report?.id }, set: { selected = $0 })) {
                        ForEach(history) { item in
                            let profile = vpn.profiles.first { $0.id == item.profileID }?.displayName ?? "Deleted profile"
                            Text("\(item.report.date.formatted(date: .abbreviated, time: .standard)) · \(item.test) · \(profile)")
                                .tag(Optional(item.id))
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
        let internet = VPNDiagnostics.throughputURL(internetEndpoint)
        start(test: "Connectivity") {
            try await VPNDiagnostics.run(gateway: profile.gateway, hostname: profile.internalTestHostname, connected: connected, internet: internet)
        }
    }

    private func throughput() {
        guard let url = VPNDiagnostics.throughputURL(endpoint) else { return }
        let connected = vpn.isConnected
        let uploading = upload
        let timeLimit = seconds
        let byteLimit = mebibytes
        start(test: uploading ? "Upload" : "Download") {
            var result = DiagnosticReport(connected: connected)
            let started = ContinuousClock.now
            let measurement = try await VPNDiagnostics.transfer(url, upload: uploading, seconds: timeLimit, mebibytes: byteLimit)
            result.transferredBytes = measurement.bytes
            result.durationSeconds = VPNDiagnostics.elapsed(since: started)
            if uploading { result.uploadMbps = measurement.rate } else { result.downloadMbps = measurement.rate }
            result.checks.append(.init(name: uploading ? "Upload" : "Download", outcome: measurement.outcome))
            return result
        }
    }

    private func start(test: String, _ operation: @escaping @MainActor () async throws -> DiagnosticReport) {
        guard task == nil, vpn.state != .connecting, vpn.state != .disconnecting else { return }
        let profileID = vpn.activeProfileID
        message = "Running \(test.lowercased())…"
        task = Task {
            defer { task = nil }
            do {
                let result = try await operation()
                try Task.checkCancellation()
                let entry = HistoryEntry(profileID: profileID, test: test, report: result)
                historyData = try JSONEncoder().encode(Array(([entry] + history).prefix(20)))
                if test == "Connectivity" {
                    message = result.latency == nil || result.checks.contains { $0.name == "Quick test deadline" } ? "Finished with partial results." : "Connectivity checks finished."
                } else {
                    message = result.downloadMbps == nil && result.uploadMbps == nil ? "Measurement unavailable." : "Measurement complete."
                }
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
                case "md": Data(("# SwanBar VPN Diagnostics\n\n" + report.summary.split(separator: "\n").dropFirst().map { "- " + String($0) }.joined(separator: "\n")).utf8)
                default: Data(report.summary.utf8)
                }
                try data.write(to: url, options: .atomic)
            } catch {
                message = "Could not export the diagnostic report."
            }
        }
    }
}
