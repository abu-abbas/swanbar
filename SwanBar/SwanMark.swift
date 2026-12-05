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

            var body = Path()
            body.move(to: point(60, 52))
            body.addQuadCurve(to: point(43, 43), control: point(54, 43))
            body.addLine(to: point(17, 43))
            body.addLine(to: point(29, 59))
            body.addQuadCurve(to: point(43, 65), control: point(33, 65))
            body.addLine(to: point(65, 65))
            body.addCurve(to: point(73, 47), control1: point(76, 65), control2: point(80, 56))
            body.addLine(to: point(62, 32))
            body.addCurve(to: point(84, 25), control1: point(51, 17), control2: point(77, 12))
            context.stroke(body, with: .foreground, style: StrokeStyle(lineWidth: 7 * scale, lineJoin: .round))

            var beak = Path()
            beak.move(to: point(76, 29))
            beak.addLine(to: point(88, 29))
            beak.addLine(to: point(96, 38))
            beak.addLine(to: point(88, 38))
            beak.closeSubpath()
            context.fill(beak, with: .color(.orange))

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
