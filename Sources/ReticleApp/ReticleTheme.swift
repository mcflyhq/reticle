import AppKit
import QuartzCore
import ReticleCore

public enum ReticleTheme {
    @MainActor public static var popupMenuDepth: Int = 0

    // Proper window tiers below Dock (20), menu bar (24), Cmd+Tab App Switcher, and Spotlight.
    public static let canvasWindowLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.modalPanelWindow)) + 1)
    public static let toolbarWindowLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 2)
    public static let popoverWindowLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)

    // 4-step concentric corner radii (outer = inner + padding)
    public static let radiusMicro: CGFloat = 6
    public static let radiusControl: CGFloat = 8
    public static let radiusCard: CGFloat = 12
    public static let radiusSheet: CGFloat = 14

    // Neutral frosted obsidian palette (#0B0B0D obsidian, white hairlines, WCAG AA ink ladder)
    public static let obsidianNS = NSColor(srgbRed: 11.0 / 255.0, green: 11.0 / 255.0, blue: 13.0 / 255.0, alpha: 1.0)
    public static let recessedTrackNS = NSColor(srgbRed: 7.0 / 255.0, green: 7.0 / 255.0, blue: 9.0 / 255.0, alpha: 0.72)
    public static let surfaceElevatedNS = NSColor(srgbRed: 20.0 / 255.0, green: 20.0 / 255.0, blue: 24.0 / 255.0, alpha: 1.0)
    public static let surfaceHoverNS = NSColor(srgbRed: 30.0 / 255.0, green: 30.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
    public static let inputSurfaceNS = NSColor(srgbRed: 17.0 / 255.0, green: 17.0 / 255.0, blue: 21.0 / 255.0, alpha: 1.0)
    public static let dismissedBgNS = NSColor(srgbRed: 26.0 / 255.0, green: 26.0 / 255.0, blue: 30.0 / 255.0, alpha: 1.0)
    public static let hairlineNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.085)
    public static let hairlineSubtleNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.055)
    public static let primaryInkNS = NSColor(srgbRed: 242.0 / 255.0, green: 242.0 / 255.0, blue: 244.0 / 255.0, alpha: 1.0)
    public static let secondaryInkNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.78)
    public static let tertiaryInkNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.62)

    // Monochrome luminous glass palette (pearl white + neutral frosted fills; danger red reserved for destructive/error states)
    public static let pearlNS = NSColor(srgbRed: 244.0 / 255.0, green: 246.0 / 255.0, blue: 250.0 / 255.0, alpha: 1.0)
    public static let pearlBrightNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    public static let glassTintNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.045)
    public static let glassActiveNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.16)
    public static let glassActiveHoverNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.22)
    public static let focusRingNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.22)
    public static let resolvedBgNS = NSColor(srgbRed: 24.0 / 255.0, green: 25.0 / 255.0, blue: 30.0 / 255.0, alpha: 1.0)
    public static let resolvedRingNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.36)
    public static let outerHaloNS = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.52)
    public static let dangerNS = NSColor(srgbRed: 240.0 / 255.0, green: 93.0 / 255.0, blue: 114.0 / 255.0, alpha: 1.0)
    public static let selectionAccentNS = NSColor(srgbRed: 14.0 / 255.0, green: 143.0 / 255.0, blue: 1.0, alpha: 1.0)

    public static let obsidianCG = obsidianNS.cgColor
    public static let recessedTrackCG = recessedTrackNS.cgColor
    public static let hairlineCG = hairlineNS.cgColor
    public static let hairlineSubtleCG = hairlineSubtleNS.cgColor
    public static let pearlCG = pearlNS.cgColor
    public static let pearlBrightCG = pearlBrightNS.cgColor
    public static let glassTintCG = glassTintNS.cgColor
    public static let glassActiveCG = glassActiveNS.cgColor
    public static let glassActiveHoverCG = glassActiveHoverNS.cgColor
    public static let focusRingCG = focusRingNS.cgColor
    public static let resolvedBgCG = resolvedBgNS.cgColor
    public static let resolvedRingCG = resolvedRingNS.cgColor
    public static let outerHaloCG = outerHaloNS.cgColor
    public static let dangerCG = dangerNS.cgColor
    public static let dismissedBgCG = dismissedBgNS.cgColor
    public static let primaryInkCG = primaryInkNS.cgColor
    public static let secondaryInkCG = secondaryInkNS.cgColor
    public static let tertiaryInkCG = tertiaryInkNS.cgColor
    public static let selectionAccentCG = selectionAccentNS.cgColor
    public static let selectionFillCG = selectionAccentNS.withAlphaComponent(0.22).cgColor
    public static let selectionSelectedFillCG = selectionAccentNS.withAlphaComponent(0.28).cgColor
    public static let selectionHoverFillCG = selectionAccentNS.withAlphaComponent(0.11).cgColor
    public static let selectionHoverStrokeCG = selectionAccentNS.withAlphaComponent(0.48).cgColor
    public static let selectionStrokeCG = selectionAccentNS.withAlphaComponent(0.90).cgColor

    public static func badgeNS(for color: MarkerColor, alpha: CGFloat = 1.0) -> NSColor {
        let rgb = color.badgeRGB
        return NSColor(srgbRed: CGFloat(rgb.r), green: CGFloat(rgb.g), blue: CGFloat(rgb.b), alpha: alpha)
    }

    public static func strokeNS(for color: MarkerColor, alpha: CGFloat = 1.0) -> NSColor {
        let rgb = color.strokeRGB
        return NSColor(srgbRed: CGFloat(rgb.r), green: CGFloat(rgb.g), blue: CGFloat(rgb.b), alpha: alpha)
    }

    public static func textHighlightNS(for color: MarkerColor, alpha: CGFloat = 1.0) -> NSColor {
        let rgb = color.textHighlightRGB
        return NSColor(srgbRed: CGFloat(rgb.r), green: CGFloat(rgb.g), blue: CGFloat(rgb.b), alpha: alpha)
    }

    public static func toolbarBadgeNS(for color: MarkerColor) -> NSColor {
        badgeNS(for: color == .obsidian ? .blue : color, alpha: 1.0)
    }

    public static func fontRegular(_ size: CGFloat = 12) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: .regular)
    }

    public static func fontBold(_ size: CGFloat = 12) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: .bold)
    }

    public static func tabularDigits(_ size: CGFloat = 12, bold: Bool = false) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: size, weight: bold ? .bold : .regular)
    }

    @MainActor
    public static func symbolImage(_ name: String, pointSize: CGFloat = 12, bold: Bool = false) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
            return nil
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: bold ? .bold : .regular)
        let img = base.withSymbolConfiguration(cfg) ?? base
        img.isTemplate = true
        return img
    }

    @MainActor
    public static func makeGlassHost(
        cornerRadius: CGFloat,
        tintAlpha: CGFloat,
        content: NSView
    ) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = cornerRadius
            glass.appearance = NSAppearance(named: .darkAqua)
            glass.tintColor = obsidianNS.withAlphaComponent(min(0.92, tintAlpha + 0.16))

            let wrapper = NSView()
            wrapper.wantsLayer = true
            wrapper.layer?.masksToBounds = false
            wrapper.translatesAutoresizingMaskIntoConstraints = true
            wrapper.autoresizingMask = [.width, .height]

            let scrim = NSView()
            scrim.wantsLayer = true
            scrim.layer?.backgroundColor = obsidianNS.withAlphaComponent(tintAlpha).cgColor
            scrim.layer?.cornerRadius = cornerRadius
            scrim.layer?.cornerCurve = .continuous
            scrim.layer?.masksToBounds = true
            scrim.translatesAutoresizingMaskIntoConstraints = false

            let rimView = SpecularRimView(cornerRadius: cornerRadius)
            rimView.translatesAutoresizingMaskIntoConstraints = false

            content.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(scrim)
            wrapper.addSubview(content)
            wrapper.addSubview(rimView)

            NSLayoutConstraint.activate([
                scrim.topAnchor.constraint(equalTo: wrapper.topAnchor),
                scrim.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
                scrim.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                scrim.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                content.topAnchor.constraint(equalTo: wrapper.topAnchor),
                content.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
                content.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                rimView.topAnchor.constraint(equalTo: wrapper.topAnchor),
                rimView.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
                rimView.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                rimView.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            ])

            glass.contentView = wrapper
            return glass
        }
        let (effectView, _, rimView) = makeGlassContainer(
            cornerRadius: cornerRadius,
            tintAlpha: tintAlpha
        )
        content.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(content, positioned: .below, relativeTo: rimView)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: effectView.topAnchor),
            content.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
        ])
        return effectView
    }

    @MainActor
    public static func makeGlassContainer(
        cornerRadius: CGFloat,
        tintAlpha: CGFloat
    ) -> (effectView: NSVisualEffectView, tintView: NSView, rimView: SpecularRimView) {
        let effectView = NSVisualEffectView()
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.appearance = NSAppearance(named: .darkAqua)
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = cornerRadius
        effectView.layer?.cornerCurve = .continuous
        effectView.layer?.masksToBounds = true

        let tintView = NSView()
        tintView.wantsLayer = true
        tintView.layer?.backgroundColor = obsidianNS.withAlphaComponent(tintAlpha).cgColor
        tintView.layer?.cornerRadius = cornerRadius
        tintView.layer?.cornerCurve = .continuous
        tintView.layer?.masksToBounds = true
        tintView.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(tintView)

        let rimView = SpecularRimView(cornerRadius: cornerRadius)
        rimView.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(rimView)

        NSLayoutConstraint.activate([
            tintView.topAnchor.constraint(equalTo: effectView.topAnchor),
            tintView.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
            tintView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            tintView.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            rimView.topAnchor.constraint(equalTo: effectView.topAnchor),
            rimView.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
            rimView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            rimView.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
        ])

        return (effectView, tintView, rimView)
    }

    @MainActor
    public static func applyCenteredScale(_ scale: CGFloat, to view: NSView, animated: Bool) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }

        let target: CATransform3D
        if abs(scale - 1.0) < 0.001 {
            target = CATransform3DIdentity
        } else {
            let cx = view.bounds.midX
            let cy = view.bounds.midY
            var t = CATransform3DMakeTranslation(cx, cy, 0)
            t = CATransform3DScale(t, scale, scale, 1.0)
            t = CATransform3DTranslate(t, -cx, -cy, 0)
            target = t
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)
                layer.transform = target
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = target
            CATransaction.commit()
        }
    }
}

@MainActor
public final class SpecularRimView: NSView {
    private let gradientLayer = CAGradientLayer()
    private let maskLayer = CAShapeLayer()
    private let cornerRadius: CGFloat

    public init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true

        gradientLayer.colors = [
            NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.18).cgColor,
            NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.07).cgColor,
            NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.035).cgColor,
        ]
        gradientLayer.locations = [0.0, 0.45, 1.0]
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0.0)

        maskLayer.fillColor = nil
        maskLayer.strokeColor = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0).cgColor
        maskLayer.lineWidth = 1.0
        gradientLayer.mask = maskLayer

        layer?.addSublayer(gradientLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        maskLayer.frame = bounds
        let inset = bounds.insetBy(dx: 0.5, dy: 0.5)
        let r = max(0, cornerRadius - 0.5)
        maskLayer.path = CGPath(roundedRect: inset, cornerWidth: r, cornerHeight: r, transform: nil)
        CATransaction.commit()
    }
}

public enum BannerTone: Sendable, Equatable {
    case neutral
    case accent
    case caution
    case danger
}
