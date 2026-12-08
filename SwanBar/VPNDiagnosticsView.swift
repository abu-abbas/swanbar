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
    @State private var page: Page? = .overview
    @State private var showsRawReport = true

    typealias Page = DiagnosticsSelection.Page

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
        selectedEntry?.report
    }

    private func entry(_ pick: DiagnosticsSelection.Entry?) -> HistoryEntry? {
        pick.flatMap { pick in history.first { $0.id == pick.id } }
    }

    private var selectionEntries: [DiagnosticsSelection.Entry] {
        history.map { .init(id: $0.id, profileID: $0.profileID, test: $0.test) }
    }

    /// The report picked in History, or the newest one, from any profile.
    private var selectedEntry: HistoryEntry? {
        entry(DiagnosticsSelection.selected(selectionEntries, id: selected))
    }

    /// The active profile's newest connectivity test.
    private var latestConnectivity: HistoryEntry? {
        entry(DiagnosticsSelection.latestConnectivity(selectionEntries, profileID: vpn.activeProfileID))
    }

    /// The active profile's newest upload or download test.
    private var latestThroughput: HistoryEntry? {
        entry(DiagnosticsSelection.latestThroughput(selectionEntries, profileID: vpn.activeProfileID))
    }

    /// The report the current page shows; the footer copies exactly this one.
    private var visibleEntry: HistoryEntry? {
        entry(DiagnosticsSelection.visible(on: currentPage, entries: selectionEntries,
                                           profileID: vpn.activeProfileID, selectedID: selected))
    }

    private var currentPage: Page { page ?? .overview }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                pageHeader
                Divider()
                pageContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                pageFooter
            }
        }
        .fixedWidthWindow(.diagnostics)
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

    // MARK: Layout

    private var sidebar: some View {
        List(Page.allCases, selection: $page) { item in
            Label(item.title, systemImage: item.icon)
        }
        .listStyle(.sidebar)
        .frame(width: 180)
    }

    /// Pinned above the scrolling page: the page title, the connection it describes and Run Tests.
    private var pageHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(currentPage.title).font(.title2.weight(.semibold))
                Text("\(vpn.profileName) · \(vpn.statusText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if task != nil {
                ProgressView().controlSize(.small)
                Button("Cancel") { task?.cancel() }
            }
            Button("Run Tests", action: run)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 6))
                .disabled(task != nil || vpn.state == .connecting || vpn.state == .disconnecting
                          || (!internetEndpoint.isEmpty && VPNDiagnostics.throughputURL(internetEndpoint) == nil))
                .help("Runs the connectivity checks for the active profile.")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    /// Pinned below the scrolling page: the latest status and a copy of the report this page shows.
    private var pageFooter: some View {
        HStack(spacing: 12) {
            if let message {
                Text(message).foregroundStyle(.secondary).lineLimit(2)
            } else if let entry = visibleEntry {
                Text("\(entry.test) report from \(entry.report.date.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("No report for this page yet.").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Copy Redacted Report") { if let entry = visibleEntry { copy(entry.report) } }
                .disabled(visibleEntry == nil)
                .help(visibleEntry.map { "Copies the \($0.test.lowercased()) report from \($0.report.date.formatted(date: .abbreviated, time: .standard))." } ?? "")
        }
        .font(.callout)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var pageContent: some View {
        switch currentPage {
        case .overview: overview
        case .connectivity: connectivity
        case .throughput: throughputPage
        case .history: historyPage
        case .export: exportPage
        }
    }

    // MARK: Overview

    private var overview: some View {
        Form {
            Section("Connection") {
                LabeledContent("Profile", value: vpn.profileName)
                LabeledContent("Status", value: vpn.statusText)
                if let connectedSince = vpn.connectedSince {
                    LabeledContent("Duration") { Text(connectedSince, style: .timer).monospacedDigit() }
                }
                LabeledContent("Authentication", value: "IKEv1 · PSK+XAuth")
                LabeledContent("Engine", value: vpn.helperStatus?.engineID ?? "Unknown")
            }
            Section {
                let latest = latestConnectivity?.report
                if let latest {
                    LabeledContent("Tested", value: latest.date.formatted(date: .abbreviated, time: .standard))
                    LabeledContent("VPN at test time", value: latest.connected ? "Connected" : "Inactive")
                }
                HStack(spacing: 10) {
                    MetricTile(title: "Latency", value: MeasuredValue.milliseconds(latest?.latency))
                    MetricTile(title: "Packet loss", value: MeasuredValue.percent(latest?.loss))
                    MetricTile(title: "Jitter", value: MeasuredValue.milliseconds(latest?.jitter))
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10))
                if let latest {
                    checkRows(latest)
                } else {
                    Text("No connectivity test for this profile yet. Run Tests checks the gateway, DNS and internal services.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Latest Connectivity Test · \(vpn.profileName)")
            } footer: {
                routeNote
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Connectivity

    private var connectivity: some View {
        Form {
            Section {
                EndpointField(title: "Optional Internet HTTPS endpoint", text: $internetEndpoint)
                    .disabled(task != nil)
            } header: {
                Text("Options")
            } footer: {
                Text("Run Tests also checks this HTTPS endpoint when one is set.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let entry = latestConnectivity {
                Section {
                    LabeledContent("Tested", value: entry.report.date.formatted(date: .abbreviated, time: .standard))
                    LabeledContent("VPN at test time", value: entry.report.connected ? "Connected" : "Inactive")
                    checkRows(entry.report)
                } header: {
                    Text("Checks")
                } footer: {
                    routeNote
                }
                Section("Timings") {
                    let timings = timingRows(entry.report)
                    if timings.isEmpty {
                        Text("No timings were measured.").foregroundStyle(.secondary)
                    } else {
                        ForEach(timings, id: \.0) { name, value in
                            LabeledContent(name, value: value).monospacedDigit()
                        }
                    }
                }
            } else {
                Section("Checks") {
                    Text("No connectivity test for this profile yet.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Throughput

    private var throughputPage: some View {
        Form {
            Section("Throughput") {
                EndpointField(title: "Authorized HTTPS endpoint", text: $endpoint)
                    .disabled(task != nil)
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
            Section {
                if let entry = latestThroughput {
                    let result = entry.report
                    LabeledContent("Test", value: entry.test)
                    LabeledContent("Tested", value: result.date.formatted(date: .abbreviated, time: .standard))
                    if entry.test == "Upload" {
                        LabeledContent("Upload", value: MeasuredValue.megabitsPerSecond(result.uploadMbps)).monospacedDigit()
                    } else {
                        LabeledContent("Download", value: MeasuredValue.megabitsPerSecond(result.downloadMbps)).monospacedDigit()
                    }
                    if let bytes = result.transferredBytes {
                        LabeledContent("Measured payload", value: VPNDiagnostics.binaryBytes(bytes)).monospacedDigit()
                    }
                    if let quality = result.quality {
                        LabeledContent("Sample", value: quality.label)
                    }
                    if let status = result.httpStatus {
                        LabeledContent("HTTP status", value: String(status)).monospacedDigit()
                    }
                    if let exitCode = result.curlExitCode {
                        LabeledContent("curl exit code", value: String(exitCode)).monospacedDigit()
                    }
                    if let duration = result.durationSeconds {
                        LabeledContent("Duration", value: String(format: "%.1f s", duration)).monospacedDigit()
                    }
                    checkRows(result)
                } else {
                    Text("No throughput test for this profile yet. Tests only run when you start one.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Latest Result · \(vpn.profileName)")
            } footer: {
                Text("Throughput is measured to the endpoint you choose; the route it took is not verified. Transfers under 64 KiB, or under 1 MiB or 1 s, are labelled because setup and server time dominate them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: History

    private var historyPage: some View {
        Form {
            if history.isEmpty {
                Section("Local History") {
                    Text("No reports yet.").foregroundStyle(.secondary)
                }
            } else {
                ForEach(historyDays, id: \.day) { group in
                    Section(group.day.formatted(date: .complete, time: .omitted)) {
                        ForEach(group.entries) { entry in
                            historyRow(entry)
                        }
                    }
                }
                if let report {
                    Section("Selected Report") {
                        rawReport(report)
                    }
                }
                Section {
                    HStack {
                        Spacer()
                        Button("Clear History…", role: .destructive) { confirmClear = true }
                            .disabled(task != nil)
                    }
                } footer: {
                    Text("Reports stay on this Mac. The newest 20 are kept.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var historyDays: [(day: Date, entries: [HistoryEntry])] {
        let calendar = Calendar.current
        var groups: [(day: Date, entries: [HistoryEntry])] = []
        for entry in history {
            let day = calendar.startOfDay(for: entry.report.date)
            if let last = groups.indices.last, groups[last].day == day {
                groups[last].entries.append(entry)
            } else {
                groups.append((day, [entry]))
            }
        }
        return groups
    }

    private func historyRow(_ entry: HistoryEntry) -> some View {
        let isSelected = entry.id == selectedEntry?.id
        return Button {
            selected = entry.id
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
                Text(entry.report.date.formatted(date: .omitted, time: .standard))
                    .monospacedDigit()
                Text(entry.test)
                Text(profileName(for: entry))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(outcome(of: entry))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: Export

    private var exportPage: some View {
        Form {
            if let entry = selectedEntry {
                Section {
                    LabeledContent("Report", value: "\(entry.report.date.formatted(date: .abbreviated, time: .standard)) · \(entry.test)")
                    HStack {
                        Button("Copy Redacted Report") { copy(entry.report) }
                        Button("Export…") { export(entry.report) }
                    }
                } header: {
                    Text("Export")
                } footer: {
                    Text("Choose another report in History. Exports contain only the redacted report: no credentials, profile identifiers, addresses or destinations.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section {
                    DisclosureGroup("Raw Report", isExpanded: $showsRawReport) {
                        rawReport(entry.report)
                    }
                }
            } else {
                Section("Export") {
                    Text("No reports yet.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Shared pieces

    @ViewBuilder
    private func checkRows(_ report: DiagnosticReport) -> some View {
        ForEach(Array(report.checks.enumerated()), id: \.offset) { _, check in
            LabeledContent(check.name) {
                Text(check.outcome)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func timingRows(_ report: DiagnosticReport) -> [(String, String)] {
        [
            ("Local gateway RTT", report.localGatewayMilliseconds),
            ("Internet HTTPS HEAD", report.internetMilliseconds),
            ("DNS lookup", report.dnsMilliseconds),
            ("Internal TCP setup", report.serviceTCPMilliseconds),
            ("Internal TLS handshake", report.serviceTLSMilliseconds),
            ("Internal time to first byte", report.serviceFirstByteMilliseconds),
            ("Internal HTTPS HEAD", report.serviceMilliseconds),
        ].compactMap { name, value in value.map { (name, MeasuredValue.milliseconds($0)) } }
    }

    private var routeNote: some View {
        Text("A passing check shows the destination answered. It does not prove the traffic went through the VPN tunnel.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func rawReport(_ report: DiagnosticReport) -> some View {
        Text(report.summary)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func profileName(for entry: HistoryEntry) -> String {
        vpn.profiles.first { $0.id == entry.profileID }?.displayName ?? "Deleted profile"
    }

    private func outcome(of entry: HistoryEntry) -> String {
        let report = entry.report
        switch entry.test {
        case "Connectivity":
            if report.checks.contains(where: { $0.name == "Quick test deadline" }) { return "Partial results" }
            return report.latency.map { "Latency \(MeasuredValue.milliseconds($0))" } ?? "\(report.checks.count) checks"
        default:
            return report.throughputListing
        }
    }

    private func copy(_ report: DiagnosticReport) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report.summary, forType: .string)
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
            result.durationSeconds = VPNDiagnostics.elapsed(since: started)
            result.record(measurement, upload: uploading)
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
                    message = result.throughputMessage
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

private extension DiagnosticsSelection.Page {
    var title: String {
        switch self {
        case .overview: "Overview"
        case .connectivity: "Connectivity"
        case .throughput: "Throughput"
        case .history: "History"
        case .export: "Export"
        }
    }

    var icon: String {
        switch self {
        case .overview: "gauge.with.dots.needle.33percent"
        case .connectivity: "point.3.connected.trianglepath.dotted"
        case .throughput: "arrow.up.arrow.down"
        case .history: "clock.arrow.circlepath"
        case .export: "square.and.arrow.up"
        }
    }
}

/// An HTTPS endpoint: its label on its own line, then a field the full width of the row, so a
/// long URL scrolls inside the field instead of running into the label.
private struct EndpointField: View {
    let title: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            TextField(title, text: $text, prompt: Text(verbatim: "https://"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .frame(maxWidth: .infinity)
            if !text.isEmpty && VPNDiagnostics.throughputURL(text) == nil {
                Text("Use an HTTPS URL without a user name, query or fragment.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One measured value from the latest test, or "Not measured".
private struct MetricTile: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(value == MeasuredValue.notMeasured ? .callout : .title2.weight(.semibold))
                .foregroundStyle(value == MeasuredValue.notMeasured ? .secondary : .primary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}
