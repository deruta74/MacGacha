// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import SwiftUI

struct NewYearBackdrop: View {
    let active: Bool
    let animatedBackgrounds: Bool
    @Environment(\.newYear) private var newYear
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if newYear {
            Snowfall(active: active, animatedBackgrounds: animatedBackgrounds)
                .overlay(alignment: .topTrailing) {
                    Ornaments().frame(width: 112, height: 90).padding(.trailing, 12)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.opacity.animation(reduceMotion ? nil : .easeOut(duration: 0.65)))
        }
    }
}

extension View {
    func frostedEdge(in shape: some Shape) -> some View {
        overlay {
            Frost(shape: shape).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    func snowCap(round: Bool = false) -> some View {
        overlay(alignment: .top) {
            SnowCap(round: round).frame(height: 78).offset(y: -65)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

/// Keep the middle clear for the label, including orange launch warnings.
private struct Frost<S: Shape>: View {
    let shape: S
    @Environment(\.newYear) private var newYear
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if newYear {
            Canvas { context, size in
                let path = shape.path(in: CGRect(origin: .zero, size: size))
                context.clip(to: path)
                let end = CGPoint(x: size.width, y: size.height)
                let ice = Color(red: 0.55, green: 0.84, blue: 1)
                context.stroke(path, with: .linearGradient(Gradient(colors: [
                    .white.opacity(0.85), ice.opacity(0.34), .white.opacity(0.1), ice.opacity(0.6)
                ]), startPoint: .zero, endPoint: end), lineWidth: 2)
                for corner in [CGPoint.zero, end] {
                    let radius = min(86, min(size.width, size.height) * 1.25)
                    context.fill(path, with: .radialGradient(Gradient(colors: [ice.opacity(0.35), .clear]),
                        center: corner, startRadius: 0, endRadius: radius))
                }
                if size.height >= 50 {
                    // Flecks of ice collect just inside two opposite edges.
                    for i in 1...24 {
                        let along = CGFloat(i) * 2.4
                        let inset = 1.5 + 4.2 * abs(sin(CGFloat(i) * 5.27))
                        let point = size.width < size.height
                            ? CGPoint(x: inset, y: along) : CGPoint(x: along, y: inset)
                        let diameter = 0.7 + CGFloat(i % 4) * 0.45
                        for center in [point, CGPoint(x: end.x - point.x, y: end.y - point.y)] {
                            context.fill(Path(ellipseIn: CGRect(x: center.x, y: center.y, width: diameter, height: diameter)),
                                with: .color(.white.opacity(0.48)))
                        }
                    }
                }
            }
            .transition(.opacity.animation(reduceMotion ? nil : .easeInOut(duration: 1.2)))
        }
    }
}

private struct SnowCap: View {
    let round: Bool
    @Environment(\.snowTransition) private var transition

    var body: some View {
        if transition.duration > 0 {
            TimelineView(.animation(minimumInterval: 1 / 30)) { _ in
                snow(transition.sample(at: CACurrentMediaTime()))
            }
        } else if transition.isCovered {
            snow(SnowCover(level: 1, settling: false))
        }
    }

    private func snow(_ cover: SnowCover) -> some View {
        Canvas { context, size in
            guard size.width > 24 else { return }
            context.translateBy(x: 0, y: 56)
            let cap = round ? rounded(width: size.width) : drift(width: size.width)
            if cover.level < 1 {
                accumulate(cover, in: cap.boundingRect, context: &context)
            }
            guard cover.depth > 0 else { return }
            context.translateBy(x: 0, y: 9 * (1 - cover.depth))
            context.scaleBy(x: 1, y: cover.depth)
            context.addFilter(.shadow(color: .init(red: 0.09, green: 0.29, blue: 0.54, opacity: 0.32),
                radius: 1, y: 1))
            context.fill(cap, with: .linearGradient(Gradient(colors: [
                .white, Color(red: 0.94, green: 0.99, blue: 1), Color(red: 0.66, green: 0.86, blue: 1)
            ]), startPoint: .init(x: 0, y: 4), endPoint: .init(x: 0, y: 15)))
            context.stroke(cap, with: .color(.white.opacity(0.82)), lineWidth: 0.7)
        }
    }

    private func accumulate(_ cover: SnowCover, in bounds: CGRect, context: inout GraphicsContext) {
        let count = min(32, max(4, Int(bounds.width / 12)))
        let spacing = bounds.width / CGFloat(count)
        var patches = Path()
        for index in 0..<count {
            let x = bounds.minX + (CGFloat(index) + 0.5) * spacing
            let amount = cover.coverage(index: index)
            let radius = spacing * 0.9 * sqrt(amount)
            let height = 4 * amount + 9 * pow(amount, 3)
            let surface = round ? 9 + pow(x - bounds.midX, 2) / 62 : 9
            if amount > 0 {
                patches.addEllipse(in: CGRect(x: x - radius, y: surface - height, width: 2 * radius, height: 2 * height))
            }
            if let t = cover.fall(index: index) {
                var flake = context
                flake.opacity = min(1, t * 5)
                flake.translateBy(x: x + 5 * sin(t * .pi) * cos(CGFloat(index)), y: surface - 58 * (1 - t))
                if index.isMultiple(of: 3) {
                    flake.rotate(by: .radians(t + CGFloat(index)))
                    flake.stroke(Path(SnowfallView.crystal(radius: 3.7)), with: .color(.white), lineWidth: 1)
                } else {
                    flake.fill(Path(ellipseIn: CGRect(x: -1.6, y: -1.6, width: 3.2, height: 3.2)), with: .color(.white))
                }
            }
        }
        context.clip(to: patches)
    }

    private func rounded(width: CGFloat) -> Path {
        let x = width * 0.5
        return Path { path in
            path.move(to: .init(x: x - 19, y: 16))
            path.addCurve(to: .init(x: x - 5, y: 4), control1: .init(x: x - 18, y: 9), control2: .init(x: x - 12, y: 3))
            path.addCurve(to: .init(x: x + 15, y: 12), control1: .init(x: x + 2, y: 0), control2: .init(x: x + 14, y: 6))
            path.addQuadCurve(to: .init(x: x + 6, y: 11), control: .init(x: x + 16, y: 15))
            path.addCurve(to: .init(x: x - 7, y: 13), control1: .init(x: x - 4, y: 8), control2: .init(x: x - 1, y: 18))
            path.addCurve(to: .init(x: x - 19, y: 16), control1: .init(x: x - 13, y: 10), control2: .init(x: x - 18, y: 20))
        }
    }

    private func drift(width: CGFloat) -> Path {
        // Preserve the rounded ends even when the progress label widens.
        let margin = min(23, width * 0.22)
        let span = width - 2 * margin
        func point(_ fraction: CGFloat, _ y: CGFloat) -> CGPoint { .init(x: margin + span * fraction, y: y) }
        let left = margin - 11, right = width - margin + 11
        return Path { path in
            path.move(to: .init(x: left, y: 12))
            path.addQuadCurve(to: point(0.08, 4), control: .init(x: left + 2, y: 1))
            path.addCurve(to: point(0.46, 6), control1: point(0.23, -1), control2: point(0.32, 8))
            path.addCurve(to: point(0.82, 4), control1: point(0.58, 4), control2: point(0.65, 8))
            path.addQuadCurve(to: .init(x: right, y: 11), control: .init(x: right - 4, y: 1))
            path.addCurve(to: point(0.86, 11), control1: .init(x: right, y: 15), control2: point(1, 9))
            path.addCurve(to: point(0.81, 11), control1: point(0.84, 11), control2: point(0.85, 16))
            path.addCurve(to: point(0.38, 10), control1: point(0.73, 9), control2: point(0.51, 11))
            path.addQuadCurve(to: point(0.12, 12), control: point(0.2, 9))
            let drop = margin - 5
            path.addCurve(to: .init(x: drop, y: 15), control1: point(0.04, 12), control2: .init(x: drop + 3, y: 10))
            path.addCurve(to: .init(x: drop - 4, y: 13), control1: .init(x: drop - 2, y: 18), control2: .init(x: drop - 2, y: 13))
            path.addQuadCurve(to: .init(x: left, y: 12), control: .init(x: left - 1, y: 15))
        }
    }
}

private struct Ornaments: View {
    var body: some View {
        Canvas { context, _ in
            let silver = Color(red: 0.89, green: 0.97, blue: 1)
            for (x, y) in [(CGFloat(18), CGFloat(29)), (55, 42), (91, 20)] {
                var thread = Path()
                thread.move(to: .init(x: x, y: 0))
                thread.addLine(to: .init(x: x, y: y))
                context.stroke(thread, with: .color(silver.opacity(0.8)), lineWidth: 1)
                context.fill(Path(ellipseIn: CGRect(x: x - 1.75, y: y - 10, width: 3.5, height: 3.5)), with: .color(.white))
            }
            let globe = Path(ellipseIn: CGRect(x: 37, y: 46, width: 36, height: 36))
            context.fill(Path(roundedRect: CGRect(x: 50, y: 41, width: 10, height: 7), cornerRadius: 2), with: .color(silver))
            context.fill(globe, with: .radialGradient(Gradient(colors: [
                .white, Color(red: 0.44, green: 0.8, blue: 1), Color(red: 0.09, green: 0.37, blue: 0.76), silver
            ]), center: .init(x: 47, y: 52), startRadius: 0, endRadius: 33))
            context.stroke(globe, with: .color(.white.opacity(0.9)), lineWidth: 1)
            for (x, y, r) in [(CGFloat(18), CGFloat(41), CGFloat(13)), (55, 64, 11), (91, 28, 8)] {
                var flake = context
                flake.translateBy(x: x, y: y)
                flake.rotate(by: .degrees(30))
                flake.stroke(Path(SnowfallView.crystal(radius: r)), with: .color(.white),
                    style: .init(lineWidth: 1.5, lineCap: .round))
            }
        }
        .shadow(color: .blue.opacity(0.28), radius: 2, y: 1)
    }
}
