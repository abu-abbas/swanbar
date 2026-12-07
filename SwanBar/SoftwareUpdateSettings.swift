import AppKit
import SwiftUI

struct SoftwareUpdateSettings: View {
    @Environment(VPNViewModel.self) private var vpn
    @Environment(\.otaHandoverCompleted) private var completedUpdate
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
                let notes = OTAReleaseNotes.display(candidate.release.releaseNotes)
                if !notes.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("What's New")
                            .font(.caption.weight(.semibold))
                        // Verbatim plain text from the signed manifest: no Markdown, links or
                        // HTML. display(_:) already caps it at 30 lines and 2,000 characters.
                        Text(verbatim: notes)
                            .font(.caption)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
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
                Button("Install From Files…") { chooseLocalUpdate() }
                    .disabled(task != nil)
                    .help("Install signed release files you downloaded, such as an unpublished release candidate. They must pass the same signature, version and SHA-256 checks as a published update.")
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
            if let status = status ?? (completedUpdate ? "Update completed." : nil) {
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

    /// Owner test path: signed assets from an unpublished release go through
    /// the same production verifier and privileged installer.
    private func chooseLocalUpdate() {
        guard task == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder containing manifest.json, manifest.sig and the SwanBar OTA archive from a SwanBar release."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        vpn.verifiedUpdate = nil
        try? snapshot?.close()
        snapshot = nil
        let installedVersion = version
        run {
            guard let installedBuild = UInt64(build) else {
                status = "This build does not support software updates."
                return
            }
            status = "Verifying update files…"
            let (candidate, file) = try await Task.detached {
                try OTADownload.local(folder, installedBuild: installedBuild, installedVersion: installedVersion)
            }.value
            if Task.isCancelled {
                try? file.close()
                throw CancellationError()
            }
            vpn.verifiedUpdate = candidate
            snapshot = file
            status = "Update files verified."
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
                    if value.verifying { status = "Verifying update…" }
                    else if value.retrying { status = "Retrying download…" }
                    else { status = "Downloading SwanBar \(candidate.release.version)…" }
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
            vpn.otaInstallationInProgress = true
            defer { vpn.otaInstallationInProgress = false }
            status = "Installing and confirming startup…"
            let result = await Task.detached {
                Result { try EngineSetup.installUpdate(candidate, snapshot: snapshot) }
            }.value
            if case .failure(let error) = result, Self.mayHaveChangedInstallation(error) {
                // The app may have been replaced and restored. Re-verify and
                // reconnect before Connect returns; only that check says the
                // previous version is back.
                vpn.beginRecoveryAfterFailedUpdate()
            }
            try result.get()
            status = "Relaunching SwanBar…"
            NSApp.terminate(nil)
        }
    }

    private func formattedBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    static func mayHaveChangedInstallation(_ error: Error) -> Bool {
        switch error as? EngineSetup.InstallError {
        case .cancelled, .updateNotStarted: false
        default: true
        }
    }

    private func safeErrorDetails(_ error: Error) -> String {
        if let failure = error as? OTADownload.Failure { return failure.description }
        if let installation = error as? EngineSetup.InstallError {
            switch installation {
            case .cancelled:
                return "The update was cancelled before anything was installed."
            case .updateNotStarted(let reason):
                return "The update was not installed and nothing was changed. \(reason)"
            case .updateRestored:
                return "Startup confirmation failed and the installer reports it restored the previous version. SwanBar is verifying that version and reconnecting to its helper. If updating keeps failing, install the DMG from the official GitHub release."
            case .rollbackFailed:
                return "Recovery is pending. SwanBar kept recovery files. Contact support before retrying."
            default:
                return "The update did not complete and its outcome could not be confirmed. SwanBar is checking the installed version and its helper before VPN connections are allowed."
            }
        }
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
            } catch OTADownload.DownloadError.missingLocalAsset {
                status = "The folder needs manifest.json, manifest.sig and the OTA archive named in the manifest."
            } catch OTADownload.DownloadError.missingReleaseAsset {
                status = "An update file is missing from GitHub Releases."
            } catch OTAReleaseTrust.TrustError.productionKeyUnavailable {
                status = "This build is not configured for software updates."
            } catch let failure as OTADownload.Failure where !Task.isCancelled {
                switch failure.code {
                case "network--1001", "deadline": status = "The download timed out. Try again."
                case "network--1009": status = "Network unavailable. Check your internet connection."
                case "network--1200", "network--1201", "network--1202", "network--1203", "network--1204":
                    status = "The update server’s TLS connection could not be verified."
                case "redirect-policy": status = "The update server redirected to a prohibited destination."
                case "size-mismatch": status = "The download did not match the signed size."
                case "size-limit": status = "The download exceeded the signed size."
                case "hash-mismatch": status = "The download failed SHA-256 verification."
                case "http-response" where failure.status == 404: status = "The signed update asset is missing from GitHub."
                case "http-response": status = "The update server returned an unexpected HTTP response."
                default: status = "The update download could not finish."
                }
                details = failure.description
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
