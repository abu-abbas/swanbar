import AppKit
import SwiftUI

struct SoftwareUpdateSettings: View {
    @Environment(VPNViewModel.self) private var vpn
    @State private var confirming = false
    @State private var installing = false
    @AppStorage("softwareUpdateAutomaticallyCheck") private var automaticallyCheck = false
    @State private var task: Task<Void, Never>?
    private var candidate: OTADownload.Candidate? {
        guard let candidate = vpn.verifiedUpdate, candidate.release.expiresAt > Date() else { return nil }
        return candidate
    }
    @State private var snapshot: FileHandle?
    @State private var progress: OTADownload.Progress?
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
                if progress.verifying {
                    ProgressView().accessibilityLabel("Verifying update")
                } else {
                    let fraction = Double(progress.received) / Double(progress.total)
                    ProgressView(value: fraction)
                        .accessibilityLabel("Update download progress")
                    LabeledContent("\(formattedBytes(progress.received)) of \(formattedBytes(progress.total)) · \(formattedBytes(UInt64(progress.bytesPerSecond)))/s",
                                   value: fraction.formatted(.percent.precision(.fractionLength(0))))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Check for Updates") { check() }
                    .disabled(task != nil)
                if let candidate, snapshot == nil {
                    Button("Download") { download(candidate) }
                        .disabled(task != nil)
                }
                if candidate != nil, snapshot != nil {
                    Button("Install and Relaunch") { confirming = true }
                        .disabled(task != nil || vpn.state != .disconnected)
                }
                if task != nil && !installing {
                    Button("Cancel") { task?.cancel() }
                }
            }
            if candidate != nil, snapshot != nil, vpn.state != .disconnected {
                Text("Disconnect the VPN before installing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
        .confirmationDialog("Install the verified SwanBar update?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Install and Relaunch") { install() }
            Button("Cancel", role: .cancel) {}
        }
        .onAppear { if automaticallyCheck { check() } }
        .onDisappear {
            guard !installing else { return }
            task?.cancel()
            try? snapshot?.close()
            snapshot = nil
        }
    }

    private func check() {
        guard task == nil else { return }
        vpn.verifiedUpdate = nil
        try? snapshot?.close()
        snapshot = nil
        run {
            guard let installedBuild = UInt64(build) else {
                status = "This build does not support software updates."
                return
            }
            status = "Checking for updates…"
            let verified = try await OTADownload.latest(installedBuild: installedBuild, installedVersion: version)
            try Task.checkCancellation()
            vpn.verifiedUpdate = verified
            status = nil
        }
    }

    private func download(_ candidate: OTADownload.Candidate) {
        guard task == nil else { return }
        run {
            defer { progress = nil }
            status = "Downloading SwanBar \(candidate.release.version)…"
            let file = try await OTADownload.artifact(candidate.release) { value in
                Task { @MainActor in
                    guard task != nil, snapshot == nil else { return }
                    progress = value
                    status = value.verifying ? "Verifying update…" : "Downloading SwanBar \(candidate.release.version)…"
                }
            }
            if Task.isCancelled {
                try? file.close()
                throw CancellationError()
            }
            snapshot = file
            status = "Download verified."
        }
    }

    private func install() {
        guard task == nil, vpn.state == .disconnected, let candidate, let snapshot else { return }
        installing = true
        run {
            defer { installing = false }
            status = "Installing and checking the new app…"
            let result = await Task.detached {
                Result { try EngineSetup.installUpdate(candidate, snapshot: snapshot) }
            }.value
            try result.get()
            status = "Relaunching SwanBar…"
            NSApp.terminate(nil)
        }
    }

    private func formattedBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    private func safeErrorDetails(_ error: Error) -> String {
        if let failure = error as? OTADownload.Failure { return failure.description }
        if error is EngineSetup.InstallError { return "Installation failed. Check Software Update and retry after disconnecting the VPN." }
        let raw = error as NSError
        if raw.domain == NSURLErrorDomain { return "Network error (\(raw.code)). Try checking for updates again." }
        return "The update could not be completed. Try again or use the official GitHub release."
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        details = nil
        task = Task {
            defer { task = nil }
            do {
                try await operation()
            } catch OTARelease.VerificationError.staleRelease {
                status = "No newer update is available."
            } catch OTARelease.VerificationError.expiredRelease {
                status = "The available update manifest has expired."
            } catch OTARelease.VerificationError.incompatibleRelease {
                status = "This update is incompatible with this Mac."
            } catch OTARelease.VerificationError.invalidSignature, OTARelease.VerificationError.invalidMetadata {
                status = "The update metadata could not be verified."
            } catch OTADownload.DownloadError.incompleteRelease {
                status = "The latest release is missing its signed update metadata."
            } catch OTADownload.DownloadError.noPublishedRelease {
                status = "No published updates are available."
            } catch OTADownload.DownloadError.missingReleaseAsset {
                status = "An update file is missing from GitHub Releases."
            } catch OTAReleaseTrust.TrustError.productionKeyUnavailable {
                status = "This build is not configured for software updates."
            } catch {
                if Task.isCancelled {
                    status = "Update check or download cancelled."
                } else {
                    status = "Software Update could not finish."
                    details = safeErrorDetails(error)
                }
            }
        }
    }
}
