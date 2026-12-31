// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import AppKit
import QuartzCore
import SwiftUI

struct Snowfall: NSViewRepresentable {
    let active: Bool
    let animatedBackgrounds: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func animates(active: Bool, reduceMotion: Bool, animatedBackgrounds: Bool) -> Bool {
        active && !reduceMotion && animatedBackgrounds
    }

    func makeNSView(context: Context) -> SnowfallView { SnowfallView(frame: .zero) }
    func updateNSView(_ view: SnowfallView, context: Context) {
        view.moving = Self.animates(active: active, reduceMotion: reduceMotion, animatedBackgrounds: animatedBackgrounds)
    }
}

/// Core Animation moves small, independent layers. The full window and its glass
/// never have to re-evaluate their SwiftUI bodies on a snowflake's clock.
final class SnowfallView: NSView {
    private let sky = CALayer()
    var moving = false { didSet { updatePlayback() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        sky.speed = 0
        sky.masksToBounds = true
        layer?.addSublayer(sky)
        setAccessibilityElement(false)
        needsLayout = true
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(updatePlayback),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        updatePlayback()
    }

    @objc private func updatePlayback() {
        let play = moving && window?.occlusionState.contains(.visible) == true
        guard play != (sky.speed != 0) else { return }
        let time = CACurrentMediaTime()
        if play {
            sky.beginTime = time - sky.timeOffset
            sky.timeOffset = 0
            sky.speed = 1
        } else {
            let elapsed = sky.convertTime(time, from: nil)
            sky.speed = 0
            sky.timeOffset = elapsed
        }
    }

    override func layout() {
        super.layout()
        guard sky.bounds.size != bounds.size else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        sky.frame = bounds
        sky.sublayers = nil
        guard bounds.width > 0, bounds.height > 0 else { return }
        let count = min(96, Int(bounds.width * bounds.height / 14_000))
        for index in 0..<count { addFlake(index) }
    }

    private func addFlake(_ index: Int) {
        // Stable phases keep the same flakes in view when switching games.
        let i = CGFloat(index + 1)
        let depth = (i * 0.754877666).truncatingRemainder(dividingBy: 1)
        let phase = (i * 0.569840296).truncatingRemainder(dividingBy: 1)
        let x = bounds.width * (i * 0.618033989).truncatingRemainder(dividingBy: 1)
        let height = bounds.height + 28
        let flake = CAShapeLayer()
        let crystal = index % 9 == 3
        let radius = crystal ? 4 + depth * 2.5 : 0.8 + depth * depth * 1.7
        flake.bounds = CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)
        flake.contentsScale = window?.backingScaleFactor ?? 2
        if crystal {
            flake.path = Self.crystal(radius: radius)
            flake.strokeColor = NSColor.white.cgColor
            flake.fillColor = nil
            flake.lineWidth = 0.85
            flake.lineCap = .round
            flake.setAffineTransform(CGAffineTransform(rotationAngle: i))
        } else {
            flake.path = CGPath(ellipseIn: flake.bounds, transform: nil)
            flake.fillColor = NSColor.white.cgColor
        }
        flake.opacity = Float(0.32 + depth * 0.48)
        func position(_ t: CGFloat) -> CGPoint {
            CGPoint(x: x + (10 + depth * 16) * sin(i + t * 4 * .pi), y: (1 - t) * height - 14)
        }
        flake.position = position(phase)
        let fall = CAKeyframeAnimation(keyPath: "position")
        fall.values = (0...32).map { NSValue(point: position(CGFloat($0) / 32)) }
        fall.duration = height / (20 + depth * 22)
        fall.timeOffset = phase * fall.duration
        fall.repeatCount = .infinity
        fall.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        sky.addSublayer(flake)
        flake.add(fall, forKey: "snowfall")
    }

    nonisolated static func crystal(radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for ray in 0..<6 {
            let turn = CGAffineTransform(rotationAngle: CGFloat(ray) * .pi / 3)
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: radius, y: 0), transform: turn)
            for sign in [-1.0, 1.0] {
                path.move(to: CGPoint(x: radius * 0.51, y: 0), transform: turn)
                path.addLine(to: CGPoint(x: radius * 0.76, y: radius * 0.26 * sign), transform: turn)
            }
        }
        return path
    }
}
