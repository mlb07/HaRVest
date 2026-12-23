import SwiftUI

/// The HaRVest logo: a lowercase h whose stem is a sickle’s handle and whose arch is its blade.
/// Both shapes are drawn in a 100-point square, the same one the app icon uses.
struct HarvestMark: View {
    static let handleColor = Color(red: 0.949, green: 0.702, blue: 0.239)
    static let bladeColor = Color(red: 0.965, green: 0.933, blue: 0.867)

    static let handle = Path { path in
        path.move(to: CGPoint(x: 22.5, y: 43.5))
        path.addLine(to: CGPoint(x: 22.5, y: 21))
        path.addArc(center: CGPoint(x: 31, y: 21), radius: 8.5, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: 39.5, y: 43.5))
        path.closeSubpath()
    }

    static let blade = Path { path in
        path.move(to: CGPoint(x: 22.5, y: 46.5))
        path.addLine(to: CGPoint(x: 40.3, y: 46.5))
        path.addCurve(to: CGPoint(x: 69, y: 43), control1: CGPoint(x: 48, y: 38), control2: CGPoint(x: 60, y: 36))
        path.addCurve(to: CGPoint(x: 73, y: 87), control1: CGPoint(x: 82, y: 53.5), control2: CGPoint(x: 82, y: 71))
        path.addCurve(to: CGPoint(x: 62, y: 57.5), control1: CGPoint(x: 74, y: 72), control2: CGPoint(x: 70.5, y: 61))
        path.addCurve(to: CGPoint(x: 39.5, y: 73), control1: CGPoint(x: 51, y: 53.5), control2: CGPoint(x: 39.5, y: 60.5))
        path.addLine(to: CGPoint(x: 39.5, y: 82))
        path.addQuadCurve(to: CGPoint(x: 36, y: 85.5), control: CGPoint(x: 39.5, y: 85.5))
        path.addLine(to: CGPoint(x: 26, y: 85.5))
        path.addQuadCurve(to: CGPoint(x: 22.5, y: 82), control: CGPoint(x: 22.5, y: 85.5))
        path.closeSubpath()
    }

    /// The part of the square the logo fills, so it lines up with text beside it.
    private static let bounds = CGRect(x: 22.5, y: 12.5, width: 57, height: 74.5)

    let height: CGFloat

    var body: some View {
        let scale = height / Self.bounds.height
        let transform = CGAffineTransform(scaleX: scale, y: scale)
            .translatedBy(x: -Self.bounds.minX, y: -Self.bounds.minY)
        ZStack {
            Self.handle.applying(transform).fill(Self.handleColor)
            Self.blade.applying(transform).fill(Self.bladeColor)
        }
        .frame(width: Self.bounds.width * scale, height: height)
        .accessibilityHidden(true)
    }
}
