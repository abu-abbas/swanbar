import Foundation

/// What a failed privileged OTA run did to the installation, read from the
/// coordinator's own output. The coordinator is the installed helper of the
/// same build as the app, so it always prints these markers.
public nonisolated enum OTAInstallOutcome: Equatable, Sendable {
    /// Failed before the application was touched: authorization cancelled
    /// or denied, preflight, verification or staging.
    case notStarted(cancelled: Bool)
    /// The coordinator reports it restored the previous version. The app
    /// still verifies identity and helper health before saying so.
    case restored
    /// Rollback failed and the watchdog keeps recovery files.
    case recoveryPending
    /// Replacement began but no restore was reported, for example when the
    /// coordinator was killed. Only verification can tell what is installed.
    case unknown

    public static let replacingMarker = "SwanBar OTA transaction: replacing application"
    public static let restoredMarker = "SwanBar OTA outcome: previous version restored"

    public static func classify(_ output: String) -> Self {
        if output.contains("Recovery remains pending:") { return .recoveryPending }
        guard output.contains(replacingMarker) else {
            // osascript reports a cancelled administrator prompt as -128.
            return .notStarted(cancelled: output.contains("(-128)"))
        }
        return output.contains(restoredMarker) ? .restored : .unknown
    }
}
