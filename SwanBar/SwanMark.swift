import SwiftUI

/// A small vector rendition of the SwanBar mark for status items and windows.
struct SwanMark: View {
    var muted = false
    var connecting = false

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 104, size.height / 76)
            let origin = CGPoint(x: (size.width - 104 * scale) / 2, y: (size.height - 76 * scale) / 2)
            func point(_ x: Double, _ y: Double) -> CGPoint {
                CGPoint(x: origin.x + x * scale, y: origin.y + y * scale)
            }

            context.fill(SwanMarkGeometry.body(point), with: .foreground)
            context.fill(
                SwanMarkGeometry.beak(point),
                with: .color(SwanMarkGeometry.beakColor)
            )

            if connecting {
                var signal = Path()
                signal.move(to: point(76, 6))
                signal.addQuadCurve(to: point(96, 23), control: point(92, 7))
                context.stroke(signal, with: .foreground, style: StrokeStyle(lineWidth: 4 * scale, lineCap: .round))
            }
        }
        .opacity(muted ? 0.55 : 1)
        .accessibilityHidden(true)
    }
}
