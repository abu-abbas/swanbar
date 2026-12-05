/// Finish only after launchd positively reports the watchdog absent.
public nonisolated enum OTAWatchdogCleanup {
    public static func run(
        registration: () throws -> Int32, unregister: () throws -> Void, removeAssets: () throws -> Void
    ) throws {
        switch try registration() {
        case 0: try unregister()
        case 113: break
        default: throw HelperFailure("Could not determine recovery watchdog registration. Recovery files retained.")
        }
        guard try registration() == 113 else {
            throw HelperFailure("Could not confirm recovery watchdog deregistration. Recovery files retained.")
        }
        try removeAssets()
    }
}
