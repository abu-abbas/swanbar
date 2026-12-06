import AppKit
import SwiftUI

/// The menu-bar label resolves to an AppKit image representation. Keep the
/// swan vector-backed so AppKit draws at the status item's actual display scale.
@MainActor
enum SwanStatusImages {
    enum State: Equatable, Sendable {
        case disconnected, connecting, connected
    }

    static let size = NSSize(width: 25, height: 18)
    private static let inactive = make(.disconnected)
    private static let busy = make(.connecting)
    private static let active = make(.connected)

    static func image(for state: State) -> NSImage {
        switch state {
        case .disconnected: inactive
        case .connecting: busy
        case .connected: active
        }
    }

    private static func make(_ state: State) -> NSImage {
        let scale = min(size.width / 104, size.height / 76)
        let offset = CGPoint(x: (size.width - 104 * scale) / 2, y: (size.height - 76 * scale) / 2)
        func point(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: offset.x + x * scale, y: offset.y + y * scale)
        }

        let body = SwanMarkGeometry.body(point).cgPath
        let beak = SwanMarkGeometry.beak(point).cgPath
        let orange = NSColor(SwanMarkGeometry.beakColor).cgColor
        let signal = SwanMark.signal(point).cgPath
        let alpha: CGFloat = state == .disconnected ? 0.55 : 1
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            // Resolve the foreground in the appearance of the surface AppKit
            // is drawing into, including when the status bar uses dark contrast.
            let foreground = NSColor.labelColor.withAlphaComponent(alpha).cgColor
            context.setFillColor(foreground)
            context.addPath(body)
            context.fillPath()
            context.setFillColor(orange.copy(alpha: alpha) ?? orange)
            context.addPath(beak)
            context.fillPath()
            if state == .connecting {
                context.setStrokeColor(foreground)
                context.setLineWidth(4 * scale)
                context.setLineCap(.round)
                context.addPath(signal)
                context.strokePath()
            }
            return true
        }
        image.isTemplate = false
        image.cacheMode = .never
        return image
    }
}
