import SwiftUI

struct Palette {
    let dark: Bool
    var paper: Color { dark ? Color(hex: 0x161d1a) : Color(hex: 0xf8faf6) }
    var rail: Color { dark ? Color(hex: 0x1e2722) : Color(hex: 0xebf0e9) }
    var surface: Color { dark ? Color(hex: 0x232d27) : Color(hex: 0xffffff) }
    var ink: Color { dark ? Color(hex: 0xf0f5ee) : Color(hex: 0x202f28) }
    var muted: Color { dark ? Color(hex: 0xa7bbad) : Color(hex: 0x53665b) }
    var line: Color { dark ? Color(hex: 0x38483e) : Color(hex: 0xd8e3d8) }
    var selected: Color { dark ? Color(hex: 0x34483a) : Color(hex: 0xdce9db) }
    var accent: Color { dark ? Color(hex: 0xb2e2ab) : Color(hex: 0x245d40) }
    var accentText: Color { dark ? Color(hex: 0x152e20) : .white }
    var warning: Color { dark ? Color(hex: 0xffbd9f) : Color(hex: 0x984527) }
}

extension Color {
    fileprivate init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
}

struct ViaMark: View {
    let size: CGFloat
    let color: Color
    let foreground: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.29).fill(color)
            Path { path in
                path.move(to: CGPoint(x: size * 0.25, y: size * 0.40))
                path.addLine(to: CGPoint(x: size * 0.47, y: size * 0.68))
                path.addLine(to: CGPoint(x: size * 0.72, y: size * 0.32))
            }
            .stroke(foreground, style: StrokeStyle(lineWidth: size * 0.105, lineCap: .round, lineJoin: .round))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct PrimaryStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    let palette: Palette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 19)
            .frame(minHeight: 42)
            .foregroundStyle(palette.accentText)
            .background(palette.accent, in: RoundedRectangle(cornerRadius: 11))
            .opacity(!enabled ? 0.48 : configuration.isPressed ? 0.76 : 1)
    }
}

struct RouteArtwork: View {
    let palette: Palette
    let connected: Bool

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width * 0.52, y: size.height * 0.51)
            for radius in [32.0, 55, 78, 101, 124] {
                let ring = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                context.stroke(Path(ellipseIn: ring), with: .color(palette.accent.opacity(connected ? 0.22 : 0.14)))
            }
            for offset in stride(from: -120.0, through: 120.0, by: 12) {
                var axis = Path()
                axis.move(to: CGPoint(x: center.x + offset, y: center.y - 0.7))
                axis.addLine(to: CGPoint(x: center.x + offset, y: center.y + 0.7))
                context.stroke(axis, with: .color(palette.accent.opacity(0.3)))
            }
            let points = [
                CGPoint(x: center.x - 94, y: center.y + 35),
                CGPoint(x: center.x - 44, y: center.y + 35),
                CGPoint(x: center.x - 10, y: center.y - 13),
                CGPoint(x: center.x + 37, y: center.y - 13),
                CGPoint(x: center.x + 70, y: center.y - 58)
            ]
            var route = Path()
            route.addLines(points)
            context.stroke(route, with: .color(palette.accent.opacity(connected ? 0.95 : 0.56)),
                           style: StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round))
            for (index, point) in points.enumerated() {
                let radius: CGFloat = index == 0 || index == points.count - 1 ? 5.0 : 2.5
                let dot = Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
                context.fill(dot, with: .color(palette.surface))
                context.stroke(dot, with: .color(palette.accent), lineWidth: 1.45)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
