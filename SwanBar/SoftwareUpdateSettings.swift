import AppKit
import SwiftUI

struct SoftwareUpdateSettings: View {
    @AppStorage("softwareUpdateAutomaticallyCheck") private var automaticallyCheck = false
    @State private var task: Task<Void, Never>?
    @State private var candidate: OTADownload.Candidate?
    @State private var snapshot: FileHandle?
    @State private var progress: Double?
    @State private var status: String?
    @State private var details: String?

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }

    var body: some View {
        Section("Software Update") {
            LabeledContent("Installed Version", value: "\(version) (\(build))")
            Toggle("Check automatically when Settings opens", isOn: $automaticallyCheck)
            if let candidate {
                LabeledContent("Available Version", value: candidate.release.version)
                if !candidate.release.releaseNotes.isEmpty {
                    Text(candidate.release.releaseNotes)
                        .font(.caption)
                        .textSelection(.enabled)
                }
            }
            if let progress {
                ProgressView(value: progress)
                    .accessibilityLabel("Update download progress")
            }
            HStack {
                Button("Check for Updates") { check() }
                    .disabled(task != nil)
                if let candidate, snapshot == nil {
                    Button("Download") { download(candidate) }
                        .disabled(task != nil)
                }
                if task != nil {
                    Button("Cancel") { task?.cancel() }
                }
            }
            if let status {
                Text(status)
                    .font(.caption)
                    .textSelection(.enabled)
            }
            if let details {
                DisclosureGroup("Error Details") {
                    Text(details)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Button("Copy Error") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(details, forType: .string)
                    }
                }
            }
        }
        .onAppear { if automaticallyCheck { check() } }
        .onDisappear {
            task?.cancel()
            try? snapshot?.close()
            snapshot = nil
        }
    }

    private func check() {
        guard task == nil else { return }
        candidate = nil
        try? snapshot?.close()
        snapshot = nil
        run {
            guard let installedBuild = UInt64(build) else {
                status = "This build does not support software updates."
                return
            }
            status = "Checking for updates…"
            candidate = try await OTADownload.latest(installedBuild: installedBuild, installedVersion: version)
            status = nil
        }
    }

    private func download(_ candidate: OTADownload.Candidate) {
        guard task == nil else { return }
        progress = 0
        run {
            defer { progress = nil }
            status = "Downloading and verifying update…"
            let file = try await OTADownload.artifact(candidate.release) { value in
                await MainActor.run { progress = value }
            }
            try Task.checkCancellation()
            snapshot = file
            status = "Download verified."
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        details = nil
        task = Task {
            defer { task = nil }
            do {
                try await operation()
            } catch OTARelease.VerificationError.staleRelease {
                status = "No newer, unexpired update is available."
            } catch OTAReleaseTrust.TrustError.productionKeyUnavailable {
                status = "This build is not configured for software updates."
            } catch {
                if Task.isCancelled {
                    status = "Update check or download cancelled."
                } else {
                    status = "Software Update could not finish."
                    details = String(describing: error)
                }
            }
        }
    }
}
