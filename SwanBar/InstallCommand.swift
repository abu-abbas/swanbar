//
//  InstallCommand.swift
//  SwanBar
//

import Foundation

nonisolated enum InstallCommand {
    /// The running app supplies its own CDHash. Only the verified copy in a private
    /// root-owned directory can provide a script for the privileged shell to run.
    static func make(
        bundlePath: String, expectedCDHash: String, allowDisconnect: Bool, isTranslocated: Bool = false
    ) -> String {
        let translocationNote = isTranslocated
            ? "printf '%s\\n' 'SwanBar is running from App Translocation. Setup will use a private copy of the running app.'; "
            : ""
        return """
        set -e; export LC_ALL=C; t=$(/usr/bin/mktemp -d /private/var/tmp/swanbar-install.XXXXXX); \
        trap '/bin/rm -rf "$t"' EXIT; \
        \(translocationNote)\
        /usr/bin/ditto \(shellQuote(bundlePath)) "$t/SwanBar.app"; \
        /usr/sbin/chown -RP root:wheel "$t/SwanBar.app"; \
        /usr/bin/codesign --verify --deep --strict "$t/SwanBar.app"; \
        signature=$(/usr/bin/codesign -dvvv "$t/SwanBar.app" 2>&1); \
        cdhash=$(printf '%s\\n' "$signature" | /usr/bin/sed -n 's/^CDHash=//p'); \
        if [ "$cdhash" != \(shellQuote(expectedCDHash)) ]; then \
            printf '%s\\n' 'The staged app does not match the running app’s code signature.' >&2; exit 1; \
        fi; \
        /bin/bash "$t/SwanBar.app/Contents/Resources/Install/install.sh" \(allowDisconnect ? "--allow-disconnect " : "")"$t/SwanBar.app" 2>&1
        """
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
