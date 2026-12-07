import CoreGraphics
import XCTest
@testable import SwanBarPresentation

final class SwanBarLayoutTests: XCTestCase {
    func testWindowWidthsMatchIssueTargets() {
        XCTAssertEqual(WindowSizePolicy.popoverWidth, 340)
        XCTAssertEqual(WindowSizePolicy.settings.width, 480)
        XCTAssertEqual(WindowSizePolicy.settings.minHeight, 400)
        XCTAssertEqual(WindowSizePolicy.settings.defaultHeight, 630)
        XCTAssertEqual(WindowSizePolicy.diagnostics.width, 760)
        XCTAssertEqual(WindowSizePolicy.diagnostics.minHeight, 460)
        XCTAssertEqual(WindowSizePolicy.diagnostics.defaultHeight, 580)
        XCTAssertNotEqual(WindowSizePolicy.settings.heightKey, WindowSizePolicy.diagnostics.heightKey)
    }

    func testHeightUsesDefaultThenClampsToMinimumAndScreen() {
        let policy = WindowSizePolicy.settings
        XCTAssertEqual(policy.height(nil, available: nil), 630)
        XCTAssertEqual(policy.height(900, available: nil), 900)
        XCTAssertEqual(policy.height(120, available: 1000), 400)
        XCTAssertEqual(policy.height(900, available: 700), 700)
        XCTAssertEqual(policy.height(nil, available: 500), 500)
        XCTAssertEqual(policy.height(.infinity, available: nil), 630)
        XCTAssertEqual(policy.height(-5, available: nil), 630)
        // A screen shorter than the minimum still gets a window that fits; content scrolls.
        XCTAssertEqual(policy.height(900, available: 350), 350)
    }

    func testPlacementKeepsTopLeftAndStaysOnScreen() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let size = CGSize(width: 480, height: 660)
        XCTAssertEqual(WindowSizePolicy.place(size, top: 800, left: 100, within: visible),
                       CGRect(x: 100, y: 140, width: 480, height: 660))
        // Taller than the space below the top edge: moved up, not clipped at the bottom.
        XCTAssertEqual(WindowSizePolicy.place(size, top: 500, left: 100, within: visible).minY, 0)
        // Past the right and top edges: pulled back inside.
        let moved = WindowSizePolicy.place(size, top: 2000, left: 1300, within: visible)
        XCTAssertEqual(moved.maxX, 1440)
        XCTAssertEqual(moved.maxY, 875)
        XCTAssertEqual(moved.size, size)
    }

    func testProfileSelectorKeepsNameAndUsernameSeparate() {
        let text = ProfileSelectorText(displayName: " Office VPN ", username: "jane.doe")
        XCTAssertEqual(text.title, "Office VPN")
        XCTAssertEqual(text.subtitle, "jane.doe")
        XCTAssertTrue(text.hasUsername)

        let empty = ProfileSelectorText(displayName: "", username: "  ")
        XCTAssertEqual(empty.title, "Untitled Profile")
        XCTAssertEqual(empty.subtitle, "No username set")
        XCTAssertFalse(empty.hasUsername)
    }

    func testTrafficGraphCollapsesWithoutRealSamples() {
        XCTAssertFalse(TrafficPresentation.showsGraph(connected: false, sampleCount: 60))
        XCTAssertFalse(TrafficPresentation.showsGraph(connected: true, sampleCount: 0))
        XCTAssertFalse(TrafficPresentation.showsGraph(connected: true, sampleCount: 1))
        XCTAssertTrue(TrafficPresentation.showsGraph(connected: true, sampleCount: 2))
        XCTAssertEqual(TrafficPresentation.rate(0), "0 KB/s")
        XCTAssertEqual(TrafficPresentation.rate(-1), "0 KB/s")
        XCTAssertEqual(TrafficPresentation.rate(.nan), "0 KB/s")
        XCTAssertTrue(TrafficPresentation.rate(10_650).hasSuffix("/s"))
    }

    func testMissingMeasurementsAreNeverZero() {
        XCTAssertEqual(MeasuredValue.milliseconds(nil), "Not measured")
        XCTAssertEqual(MeasuredValue.percent(nil), "Not measured")
        XCTAssertEqual(MeasuredValue.megabitsPerSecond(nil), "Not measured")
        XCTAssertEqual(MeasuredValue.milliseconds(54.2), "54 ms")
        XCTAssertEqual(MeasuredValue.milliseconds(3.04), "3.0 ms")
        XCTAssertEqual(MeasuredValue.percent(0), "0%")
        XCTAssertEqual(MeasuredValue.megabitsPerSecond(12.5), "12.50 Mbps")
    }

    func testAppearancePreferenceFallsBackToSystem() {
        XCTAssertEqual(AppearancePreference(stored: nil), .system)
        XCTAssertEqual(AppearancePreference(stored: "dark"), .dark)
        XCTAssertEqual(AppearancePreference(stored: "sepia"), .system)
        XCTAssertEqual(AppearancePreference.allCases.map(\.title), ["System", "Light", "Dark"])
    }
}

final class DiagnosticsSelectionTests: XCTestCase {
    private typealias Entry = DiagnosticsSelection.Entry
    private let officeTest = Entry(id: UUID(), profileID: "office", test: "Connectivity")
    private let homeTest = Entry(id: UUID(), profileID: "home", test: "Connectivity")
    private let homeDownload = Entry(id: UUID(), profileID: "home", test: "Download")
    private let officeUpload = Entry(id: UUID(), profileID: "office", test: "Upload")
    private let officeOld = Entry(id: UUID(), profileID: "office", test: "Connectivity")

    /// Newest first, as the history is stored.
    private var history: [Entry] { [homeTest, homeDownload, officeUpload, officeTest, officeOld] }

    func testOverviewUsesTheActiveProfilesNewestConnectivityTest() {
        XCTAssertEqual(DiagnosticsSelection.visible(on: .overview, entries: history, profileID: "office", selectedID: nil), officeTest)
        XCTAssertEqual(DiagnosticsSelection.visible(on: .connectivity, entries: history, profileID: "office", selectedID: nil), officeTest)
    }

    func testSwitchingProfilesSwitchesTheSummary() {
        XCTAssertEqual(DiagnosticsSelection.visible(on: .overview, entries: history, profileID: "home", selectedID: nil), homeTest)
        XCTAssertNil(DiagnosticsSelection.visible(on: .overview, entries: history, profileID: "new", selectedID: nil))
        XCTAssertNil(DiagnosticsSelection.visible(on: .throughput, entries: history, profileID: "new", selectedID: nil))
    }

    func testThroughputUsesTheActiveProfilesNewestTransfer() {
        XCTAssertEqual(DiagnosticsSelection.visible(on: .throughput, entries: history, profileID: "office", selectedID: nil), officeUpload)
        XCTAssertEqual(DiagnosticsSelection.visible(on: .throughput, entries: history, profileID: "home", selectedID: nil), homeDownload)
    }

    func testAnOldSelectedReportDoesNotLeakIntoTheSummaryPages() {
        let selected = officeOld.id
        XCTAssertEqual(DiagnosticsSelection.visible(on: .history, entries: history, profileID: "office", selectedID: selected), officeOld)
        XCTAssertEqual(DiagnosticsSelection.visible(on: .export, entries: history, profileID: "office", selectedID: selected), officeOld)
        XCTAssertEqual(DiagnosticsSelection.visible(on: .overview, entries: history, profileID: "office", selectedID: selected), officeTest)
        // History may show another profile's report; the summary pages never do.
        XCTAssertEqual(DiagnosticsSelection.visible(on: .export, entries: history, profileID: "office", selectedID: homeTest.id), homeTest)
    }

    func testHistoryFallsBackToTheNewestReport() {
        XCTAssertEqual(DiagnosticsSelection.visible(on: .history, entries: history, profileID: "office", selectedID: nil), homeTest)
        XCTAssertEqual(DiagnosticsSelection.visible(on: .history, entries: history, profileID: "office", selectedID: UUID()), homeTest)
        XCTAssertNil(DiagnosticsSelection.visible(on: .export, entries: [], profileID: "office", selectedID: nil))
    }
}

final class WindowPresenceLedgerTests: XCTestCase {
    func testDockStaysWhileAnyWindowIsOpen() {
        var ledger = WindowPresenceLedger<String>()
        XCTAssertFalse(ledger.showsInDock)
        ledger.shown("settings")
        ledger.shown("diagnostics")
        ledger.closed("settings")
        XCTAssertTrue(ledger.showsInDock, "Diagnostics is still open")
        ledger.closed("diagnostics")
        XCTAssertFalse(ledger.showsInDock)
    }

    func testRepeatedEventsAndReopeningCountOnce() {
        var ledger = WindowPresenceLedger<String>()
        ledger.shown("settings")
        ledger.shown("settings") // becomes key again, e.g. after restore from the Dock
        ledger.closed("settings")
        XCTAssertFalse(ledger.showsInDock)
        ledger.closed("settings") // close and dismantle both report it
        ledger.closed("unknown")
        XCTAssertFalse(ledger.showsInDock)
        ledger.shown("settings") // reopened
        XCTAssertTrue(ledger.showsInDock)
    }

    func testWindowsGoneWithoutCloseLeaveNoDockIcon() {
        var ledger = WindowPresenceLedger<String>()
        ledger.shown("settings")
        ledger.shown("diagnostics")
        ledger.keep { $0 == "diagnostics" }
        XCTAssertEqual(ledger.open, ["diagnostics"])
        ledger.keep { _ in false }
        XCTAssertFalse(ledger.showsInDock)
    }
}
