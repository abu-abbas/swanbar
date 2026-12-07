// TEMPORARY, snapshot branch only. Never merged. Renders the v1.3.0 surfaces with fixture
// data so screenshots can be posted on PR #18, and records the window sizing it observes.

import AppKit
import SwiftUI

@MainActor
enum SnapshotRenderer {
    private struct Fixture: Codable {
        let profileID: String
        let test: String
        let report: DiagnosticReport
    }

    static func runIfRequested() {
        guard let directory = ProcessInfo.processInfo.environment["SWANBAR_SNAPSHOT_DIR"] else { return }
        let out = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        var log: [String] = []
        if let screen = NSScreen.main {
            log.append("Screen frame \(screen.frame), visible \(screen.visibleFrame), scale \(screen.backingScaleFactor)")
        }

        writeHistory()
        let model = VPNViewModel()
        spin(3)

        for (appearanceName, appearanceID) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            let appearance = NSAppearance(named: appearanceID)
            app.appearance = appearance

            configure(model, connected: false)
            capture(MenuBarView(), model: model, name: "popover-disconnected-\(appearanceName)", policy: nil, height: nil, out: out, log: &log)
            configure(model, connected: true)
            capture(MenuBarView(), model: model, name: "popover-connected-\(appearanceName)", policy: nil, height: nil, out: out, log: &log)
            configure(model, connected: false)
            model.activeProfileID = "lab"
            model.lastErrorMessage = "Couldn't connect: the gateway rejected the XAuth credentials for this profile. Check the username and password in Settings, then try again. If it keeps failing, run Diagnostics and copy the redacted report."
            capture(MenuBarView(), model: model, name: "popover-error-long-profile-\(appearanceName)", policy: nil, height: nil, out: out, log: &log)

            configure(model, connected: true)
            for (label, height) in [("default", WindowSizePolicy.settings.defaultHeight), ("min", WindowSizePolicy.settings.minHeight), ("tall", 900)] {
                capture(SettingsView().environment(\.otaHandoverCompleted, false), model: model,
                        name: "settings-\(label)-\(appearanceName)", policy: .settings, height: height, out: out, log: &log)
            }
            for page in DiagnosticsSelection.Page.allCases {
                capture(VPNDiagnosticsView(initialPage: page), model: model,
                        name: "diagnostics-\(page.rawValue)-\(appearanceName)", policy: .diagnostics,
                        height: WindowSizePolicy.diagnostics.defaultHeight, out: out, log: &log)
            }
            if appearanceName == "light" {
                for (label, height) in [("min", WindowSizePolicy.diagnostics.minHeight), ("tall", 900)] {
                    capture(VPNDiagnosticsView(initialPage: .overview), model: model,
                            name: "diagnostics-overview-\(label)-light", policy: .diagnostics, height: height, out: out, log: &log)
                }
            }
        }
        try? log.joined(separator: "\n").write(to: out.appendingPathComponent("checks.txt"), atomically: true, encoding: .utf8)
        exit(0)
    }

    private static func spin(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private static func profiles() -> [VPNProfile] {
        var office = VPNProfile.default
        office.id = "office"
        office.displayName = "Office VPN"
        office.xauthUsername = "jane.doe"
        office.gateway = "vpn.example.invalid"
        office.internalTestHostname = "intranet.example.invalid"
        var lab = VPNProfile.default
        lab.id = "lab"
        lab.displayName = "Research Lab Remote Access (Building C, long profile name)"
        lab.xauthUsername = "firstname.lastname.contractor@research-lab.example.invalid"
        lab.gateway = "lab-gw.example.invalid"
        return [office, lab]
    }

    private static func configure(_ model: VPNViewModel, connected: Bool) {
        model.profiles = profiles()
        model.activeProfileID = "office"
        model.engineState = .ready
        model.lastErrorMessage = nil
        if connected {
            model.state = .connected
            model.downloadBytesPerSecond = 10_650
            model.uploadBytesPerSecond = 4_300
            let now = Date()
            model.trafficHistory = (0..<40).map { index in
                let x = Double(index)
                return TrafficSample(time: now.addingTimeInterval((x - 40) * 2),
                                     uploadBytesPerSecond: 3_000 + 1_500 * (sin(x / 3) + 1),
                                     downloadBytesPerSecond: 6_000 + 4_000 * (sin(x / 4 + 1) + 1) + (index % 7 == 0 ? 6_000 : 0))
            }
            model.connectSteps = [
                ConnectStep(text: "Gateway reachable", isWarning: false),
                ConnectStep(text: "Authentication successful", isWarning: false),
                ConnectStep(text: "VPN tunnel established", isWarning: false),
                ConnectStep(text: "Split DNS active for intranet.example.invalid", isWarning: false),
            ]
            model.connectionDetails = VPNConnectionDetails(virtualIP: "10.212.134.20", publicIP: nil,
                                                           dnsServers: ["10.0.0.53", "10.0.0.54"],
                                                           internalTestHostname: "intranet.example.invalid",
                                                           internalTestResult: "Resolved")
        } else {
            model.state = .disconnected
            model.downloadBytesPerSecond = 0
            model.uploadBytesPerSecond = 0
            model.trafficHistory = []
            model.connectSteps = []
            model.connectionDetails = nil
        }
    }

    private static func writeHistory() {
        let now = Date()
        var connectivity = DiagnosticReport(connected: true)
        connectivity.latency = 54.2
        connectivity.loss = 0
        connectivity.jitter = 3.1
        connectivity.localGatewayMilliseconds = 4.8
        connectivity.dnsMilliseconds = 21.4
        connectivity.serviceTCPMilliseconds = 38.0
        connectivity.serviceTLSMilliseconds = 71.6
        connectivity.serviceFirstByteMilliseconds = 120.3
        connectivity.checks = [
            .init(name: "Local gateway ICMP", outcome: "Reply received"),
            .init(name: "Internet HTTPS", outcome: "Skipped. No endpoint configured."),
            .init(name: "Gateway ICMP", outcome: "Replies received"),
            .init(name: "Gateway route", outcome: "Route found"),
            .init(name: "Internal DNS", outcome: "Address resolved"),
            .init(name: "Internal TCP", outcome: "Connected"),
            .init(name: "Internal HTTPS", outcome: "HTTP response received"),
        ]
        var download = DiagnosticReport(connected: true)
        download.date = now.addingTimeInterval(-300)
        download.downloadMbps = 48.25
        download.transferredBytes = 8 * 1_048_576
        download.durationSeconds = 1.4
        download.checks = [.init(name: "Download", outcome: "Completed within the byte limit")]
        var lab = DiagnosticReport(connected: false)
        lab.date = now.addingTimeInterval(-86_400)
        lab.checks = [.init(name: "Local gateway ICMP", outcome: "Reply received"),
                      .init(name: "VPN gateway", outcome: "No supported gateway configured")]
        var older = DiagnosticReport(connected: false)
        older.date = now.addingTimeInterval(-2 * 86_400)
        older.checks = [.init(name: "Quick test deadline", outcome: "Gateway ICMP timed out. Remaining checks were skipped.")]
        let fixtures = [
            Fixture(profileID: "office", test: "Connectivity", report: connectivity),
            Fixture(profileID: "office", test: "Download", report: download),
            Fixture(profileID: "lab", test: "Connectivity", report: lab),
            Fixture(profileID: "office", test: "Connectivity", report: older),
        ]
        UserDefaults.standard.set(try? JSONEncoder().encode(fixtures), forKey: "vpnDiagnosticHistory")
    }

    private static func capture(_ view: some View, model: VPNViewModel, name: String, policy: WindowSizePolicy?,
                                height: CGFloat?, out: URL, log: inout [String]) {
        let hosting = NSHostingView(rootView: AnyView(view.environment(model)))
        let style: NSWindow.StyleMask = policy == nil ? [.titled, .fullSizeContentView] : [.titled, .closable, .miniaturizable, .resizable]
        let window = NSWindow(contentRect: NSRect(x: 120, y: 60, width: policy?.width ?? WindowSizePolicy.popoverWidth, height: height ?? 500),
                              styleMask: style, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSApp.appearance
        if policy == nil {
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.standardWindowButton(.closeButton)?.isHidden = true
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
        } else {
            window.title = name.hasPrefix("settings") ? "SwanBar Settings" : "VPN Diagnostics"
        }
        window.contentView = hosting
        window.orderFrontRegardless()
        spin(1.5)
        model.engineState = .ready
        if let policy, let height {
            window.setContentSize(NSSize(width: policy.width, height: height))
        } else {
            window.setContentSize(hosting.fittingSize)
        }
        spin(1.5)
        if policy == nil { window.setContentSize(hosting.fittingSize); spin(0.5) }

        let content = window.contentRect(forFrameRect: window.frame).size
        log.append("\(name): content \(Int(content.width))x\(Int(content.height))")
        save(window: window, name: name, out: out)

        if let policy, name.contains("-default-") || name.contains("diagnostics-overview-light") {
            log.append("  native contentMinSize \(window.contentMinSize), contentMaxSize \(window.contentMaxSize)")
            log.append("  fullScreenNone \(window.collectionBehavior.contains(.fullScreenNone)), tilingDisallowed \(window.collectionBehavior.contains(.fullScreenDisallowsTiling)), zoom enabled \(window.standardWindowButton(.zoomButton)?.isEnabled ?? false)")
            var wide = window.frame
            wide.size.width += 500
            window.setFrame(wide, display: true)
            spin(1)
            log.append("  after programmatic 500 pt wider frame: content width \(Int(window.contentRect(forFrameRect: window.frame).width)) (policy \(Int(policy.width)))")
            window.zoom(nil)
            spin(1)
            log.append("  after zoom: content width \(Int(window.contentRect(forFrameRect: window.frame).width))")
        }
        window.orderOut(nil)
        window.close()
        spin(0.3)
    }

    private static func save(window: NSWindow, name: String, out: URL) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", String(window.windowNumber), out.appendingPathComponent("\(name).png").path]
        try? task.run()
        task.waitUntilExit()
        guard !FileManager.default.fileExists(atPath: out.appendingPathComponent("\(name).png").path),
              let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("\(name)-cached.png"))
    }
}
