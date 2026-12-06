import AppKit
import XCTest
@testable import SwanBarPresentation

final class SwanStatusImageTests: XCTestCase {
    @MainActor
    func testStatusImagesHaveNativeVectorSizeAndAppearance() throws {
        let connected = SwanStatusImages.image(for: .connected)
        let connecting = SwanStatusImages.image(for: .connecting)
        let disconnected = SwanStatusImages.image(for: .disconnected)
        XCTAssertEqual(connected.size, NSSize(width: 25, height: 18))
        XCTAssertFalse(connected.isTemplate)
        XCTAssertTrue(connected === SwanStatusImages.image(for: .connected))

        for scale in [1, 2] {
            let light = try render(connected, appearance: .aqua, scale: scale)
            let dark = try render(connected, appearance: .darkAqua, scale: scale)
            let muted = try render(disconnected, appearance: .aqua, scale: scale)
            let activity = try render(connecting, appearance: .aqua, scale: scale)
            XCTAssertGreaterThan(light.orange, 0)
            XCTAssertGreaterThan(dark.orange, 0)
            XCTAssertGreaterThan(light.dark, 0)
            XCTAssertGreaterThan(dark.light, 0)
            XCTAssertLessThan(muted.coverage, light.coverage)
            XCTAssertGreaterThan(activity.coverage, light.coverage)
            XCTAssertTrue(light.transparentCorner)
            XCTAssertTrue(dark.transparentCorner)
        }
    }

    @MainActor
    private func render(_ image: NSImage, appearance: NSAppearance.Name, scale: Int) throws
        -> (orange: Int, dark: Int, light: Int, coverage: Double, transparentCorner: Bool) {
        let width = Int(image.size.width) * scale
        let height = Int(image.size.height) * scale
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        // Leave the bitmap's default pixel size intact, then scale the drawing
        // context explicitly to simulate the 1x and Retina status bar.
        let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        let drawingAppearance = try XCTUnwrap(NSAppearance(named: appearance))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = graphics
        graphics.cgContext.clear(CGRect(x: 0, y: 0, width: width, height: height))
        graphics.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        drawingAppearance.performAsCurrentDrawingAppearance {
            image.draw(in: NSRect(origin: .zero, size: image.size))
        }

        var orange = 0
        var dark = 0
        var light = 0
        var coverage = 0.0
        for y in 0..<height {
            for x in 0..<width {
                guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0 else { continue }
                coverage += color.alphaComponent
                guard color.alphaComponent > 0.7 else { continue }
                if color.redComponent > 0.7 && color.greenComponent > 0.25 && color.blueComponent < 0.25 { orange += 1 }
                if max(color.redComponent, color.greenComponent, color.blueComponent) < 0.3 { dark += 1 }
                if min(color.redComponent, color.greenComponent, color.blueComponent) > 0.7 { light += 1 }
            }
        }
        return (orange, dark, light, coverage, bitmap.colorAt(x: 0, y: 0)?.alphaComponent == 0)
    }
}
