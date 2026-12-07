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
