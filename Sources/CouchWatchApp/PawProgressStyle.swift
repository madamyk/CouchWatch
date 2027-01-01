import SwiftUI

/// The dashboard paw in its original 42-point coordinate system.
struct PawProgressStyle: ProgressViewStyle {
    @Environment(\.dogPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let size: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 8) {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { tick in
                let time = reduceMotion ? nil : tick.date.timeIntervalSinceReferenceDate
                Canvas { context, bounds in
                    context.scaleBy(x: bounds.width / 42, y: bounds.height / 42)
                    for (index, path) in Self.parts.enumerated() {
                        context.opacity = Self.opacity(part: index, time: time)
                        context.fill(path, with: .color(palette.accent))
                    }
                }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
            configuration.label
        }
    }

    // Stagger the four toes and then the pad, matching the web loader.
    static func opacity(part: Int, time: TimeInterval?) -> Double {
        guard let time else { return 1 }
        let phase = (time / 1.4 - Double(part) * 0.1)
        let position = phase - floor(phase)
        let ramp = position < 0.28 ? position / 0.28 : max(0, (0.65 - position) / 0.37)
        let minimum = part == 4 ? 0.75 : 0.35
        return minimum + (1 - minimum) * ramp * ramp * (3 - 2 * ramp)
    }

    private static let parts: [Path] = {
        func toe(_ x: CGFloat, _ y: CGFloat, angle: CGFloat = 0) -> Path {
            let transform = CGAffineTransform(translationX: x, y: y).rotated(by: angle * .pi / 180)
            return Path(ellipseIn: CGRect(x: -4, y: -6, width: 8, height: 12)).applying(transform)
        }
        let pad = Path { path in
            path.move(to: CGPoint(x: 8, y: 32))
            path.addCurve(to: CGPoint(x: 21, y: 18), control1: CGPoint(x: 8, y: 27), control2: CGPoint(x: 15, y: 18))
            path.addCurve(to: CGPoint(x: 34, y: 32), control1: CGPoint(x: 27, y: 18), control2: CGPoint(x: 34, y: 27))
            path.addQuadCurve(to: CGPoint(x: 25, y: 36), control: CGPoint(x: 34, y: 39))
            path.addQuadCurve(to: CGPoint(x: 17, y: 36), control: CGPoint(x: 21, y: 34))
            path.addQuadCurve(to: CGPoint(x: 8, y: 32), control: CGPoint(x: 8, y: 39))
            path.closeSubpath()
        }
        return [toe(7, 17, angle: -25), toe(16, 10), toe(26, 10), toe(35, 17, angle: 25), pad]
    }()
}
