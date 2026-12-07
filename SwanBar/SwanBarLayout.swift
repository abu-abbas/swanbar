//
//  SwanBarLayout.swift
//  SwanBar
//
//  Small, pure view-state adapters for the v1.3.0 layout (issue #17). They hold no
//  AppKit or SwiftUI state so the sizing and display rules can be unit tested.
//

import CoreGraphics
import Foundation

/// Fixed-width, height-only sizing for a SwanBar window. Widths are content widths.
nonisolated struct WindowSizePolicy: Equatable, Sendable {
    let width: CGFloat
    let minHeight: CGFloat
    let defaultHeight: CGFloat
    /// UserDefaults key for the last content height the person chose.
    let heightKey: String

    static let popoverWidth: CGFloat = 340
    static let settings = WindowSizePolicy(width: 480, minHeight: 400, defaultHeight: 630,
                                           heightKey: "windowContentHeight.settings")
    static let diagnostics = WindowSizePolicy(width: 760, minHeight: 460, defaultHeight: 580,
                                              heightKey: "windowContentHeight.diagnostics")

    /// The content height to use: the saved or proposed height, never below the minimum
    /// and never taller than the content area the screen can show.
    func height(_ proposed: CGFloat?, available: CGFloat?) -> CGFloat {
        let wanted = max(minHeight, proposed.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? defaultHeight)
        guard let available, available.isFinite, available > 0 else { return wanted }
        return max(min(wanted, available), min(minHeight, available))
    }

    /// Places a window frame of `size` so its top-left corner stays put where possible,
    /// then moves it fully onto the visible screen area.
    static func place(_ size: CGSize, top: CGFloat, left: CGFloat, within visible: CGRect) -> CGRect {
        var x = left
        var y = top - size.height
        if !visible.isEmpty {
            x = min(max(x, visible.minX), max(visible.minX, visible.maxX - size.width))
            y = min(max(y, visible.minY), max(visible.minY, visible.maxY - size.height))
        }
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }
}

/// The two independent lines of the menu bar profile selector.
nonisolated struct ProfileSelectorText: Equatable, Sendable {
    let title: String
    let subtitle: String
    let hasUsername: Bool

    init(displayName: String, username: String) {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        title = name.isEmpty ? "Untitled Profile" : name
        hasUsername = !user.isEmpty
        subtitle = user.isEmpty ? "No username set" : user
    }
}

/// Traffic display rules for the popover. Only real counter samples are shown.
nonisolated enum TrafficPresentation {
    /// The graph appears only while connected and once there are two real samples
    /// to draw between. Nothing is synthesized for an empty or idle tunnel.
    static func showsGraph(connected: Bool, sampleCount: Int) -> Bool {
        connected && sampleCount >= 2
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return "0 KB/s" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .binary) + "/s"
    }
}

/// Formats an optional measurement. A missing value reads "Not measured", never zero.
nonisolated enum MeasuredValue {
    static let notMeasured = "Not measured"

    static func milliseconds(_ value: Double?) -> String {
        guard let value, value.isFinite else { return notMeasured }
        return String(format: value < 10 ? "%.1f ms" : "%.0f ms", value)
    }

    static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return notMeasured }
        return String(format: "%.0f%%", value)
    }

    static func megabitsPerSecond(_ value: Double?) -> String {
        guard let value, value.isFinite else { return notMeasured }
        return String(format: "%.2f Mbps", value)
    }
}

/// Light, Dark or following the system. Stored by raw value.
nonisolated enum AppearancePreference: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    static let storageKey = "appearancePreference"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// Unknown stored values fall back to the system appearance.
    init(stored: String?) {
        self = stored.flatMap(AppearancePreference.init(rawValue:)) ?? .system
    }
}

/// Which diagnostic report each Diagnostics page shows and copies.
///
/// Overview and Connectivity show the newest connectivity test of the active profile,
/// Throughput its newest upload or download test. History and Export show the report
/// picked in History (or the newest one), from any profile.
nonisolated enum DiagnosticsSelection {
    enum Page: String, CaseIterable, Identifiable, Sendable {
        case overview, connectivity, throughput, history, export
        var id: Self { self }
    }

    struct Entry: Equatable, Sendable {
        let id: UUID
        let profileID: String
        let test: String
    }

    static let connectivityTest = "Connectivity"

    static func latestConnectivity(_ entries: [Entry], profileID: String) -> Entry? {
        entries.first { $0.profileID == profileID && $0.test == connectivityTest }
    }

    static func latestThroughput(_ entries: [Entry], profileID: String) -> Entry? {
        entries.first { $0.profileID == profileID && $0.test != connectivityTest }
    }

    static func selected(_ entries: [Entry], id: UUID?) -> Entry? {
        entries.first { $0.id == id } ?? entries.first
    }

    /// The report a page displays, which is also the one its Copy button copies.
    static func visible(on page: Page, entries: [Entry], profileID: String, selectedID: UUID?) -> Entry? {
        switch page {
        case .overview, .connectivity: latestConnectivity(entries, profileID: profileID)
        case .throughput: latestThroughput(entries, profileID: profileID)
        case .history, .export: selected(entries, id: selectedID)
        }
    }
}

/// Which of SwanBar's own windows keep it in the Dock and Command-Tab. SwanBar shows there
/// while at least one tracked window is open and goes back to the menu bar only when the
/// last one closes or is gone without a close notification.
nonisolated struct WindowPresenceLedger<Key: Hashable & Sendable>: Sendable {
    private(set) var open: Set<Key> = []

    var showsInDock: Bool { !open.isEmpty }

    mutating func shown(_ key: Key) { open.insert(key) }

    mutating func closed(_ key: Key) { open.remove(key) }

    /// Drops windows that no longer exist, so a window released without closing
    /// cannot leave a Dock icon behind.
    mutating func keep(where isAlive: (Key) -> Bool) { open = open.filter(isAlive) }
}
