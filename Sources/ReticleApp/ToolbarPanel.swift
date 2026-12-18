import AppKit
import CoreGraphics
import CoreText
import Foundation
import QuartzCore
import ReticleCore
import ReticleInspect

@MainActor
public final class ToolbarPanel: NSPanel {
    private static let originDefaultsKey = "ReticleToolbarOrigin"
    static let barHeight: CGFloat = 44.0
    static let capsuleRadius: CGFloat = 15
    static let initialBarWidth = ToolbarTokens.barWidth

    private weak var coordinator: OverlayCoordinator?
    private let toolbarView: ToolbarContentView

    public init(coordinator: OverlayCoordinator, anchorScreenRect: NSRect) {
        self.coordinator = coordinator
        let initialSize = NSSize(width: Self.initialBarWidth, height: Self.barHeight)
        self.toolbarView = ToolbarContentView(
            frame: NSRect(origin: .zero, size: initialSize),
            coordinator: coordinator
        )

        let placeholderRect = NSRect(origin: .zero, size: initialSize)
        super.init(
            contentRect: placeholderRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.isReleasedWhenClosed = false
        self.level = ReticleTheme.toolbarWindowLevel
        self.setAccessibilityLabel("Reticle annotation toolbar")
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true

        let surface = ToolbarCapsuleSurfaceView(
            cornerRadius: Self.capsuleRadius,
            scrimAlpha: 0.96,
            content: toolbarView
        )
        self.contentView = surface

        refreshControls()
        let fittedOrigin = Self.loadInitialOrigin(in: anchorScreenRect, size: self.frame.size)
        setFrameOrigin(fittedOrigin)
        invalidateShadow()
    }

    public override var canBecomeKey: Bool {
        false
    }

    public override var canBecomeMain: Bool {
        false
    }

    public func prepareForDismissal() {
        toolbarView.prepareForDismissal()
        orderOut(nil)
    }

    public override func orderOut(_ sender: Any?) {
        toolbarView.hideTooltipImmediately()
        super.orderOut(sender)
    }

    public func refreshControls() {
        toolbarView.syncState()
    }

    public func playCopySuccess() {
        toolbarView.playCopySuccess()
    }

    public func playClearWiggle() {
        toolbarView.playClearWiggle()
    }

    public func centerAboveBottomEdge(of screenRect: NSRect) {
        let size = self.frame.size
        let origin = Self.loadInitialOrigin(in: screenRect, size: size)
        setFrameOrigin(origin)
        invalidateShadow()
    }

    public func fitWidth(_ desiredWidth: CGFloat) {
        let screenBounds = self.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxAllowed = max(220.0, screenBounds.width - 24.0)
        let newWidth = min(max(ceil(desiredWidth), 220.0), maxAllowed)
        var frame = self.frame
        guard abs(frame.size.width - newWidth) > 0.5 else { return }
        let oldMidX = frame.midX
        var newX = oldMidX - newWidth / 2.0
        let minX = screenBounds.minX + 12.0
        let maxX = max(minX, screenBounds.maxX - newWidth - 12.0)
        newX = min(max(newX, minX), maxX)
        frame.origin.x = newX
        frame.size.width = newWidth
        setFrame(frame, display: true)
        invalidateShadow()
    }

    public func persistCurrentOrigin() {
        let origin = frame.origin
        UserDefaults.standard.set([Double(origin.x), Double(origin.y)], forKey: Self.originDefaultsKey)
    }

    /// Renders an offscreen `@2x` PNG preview comparing the toolbar capsule over light and dark backdrops.
    public static func renderPreviewPNG(to outputPath: String) -> Bool {
        let compact = CommandLine.arguments.contains("--compact-toolbar")
        let width = compact ? ToolbarTokens.compactBarWidth : Self.initialBarWidth
        let canvasSize = NSSize(width: width + 84, height: 176)
        let barSize = NSSize(width: width, height: Self.barHeight)
        let barX = round((canvasSize.width - barSize.width) / 2.0)
        let topBarFrame = NSRect(origin: NSPoint(x: barX, y: 110.0), size: barSize)
        let bottomBarFrame = NSRect(origin: NSPoint(x: barX, y: 22.0), size: barSize)

        let canvas = ToolbarPreviewCanvasView(
            frame: NSRect(origin: .zero, size: canvasSize),
            capsuleFrames: [topBarFrame, bottomBarFrame],
            capsuleRadius: Self.capsuleRadius
        )

        let topContent = ToolbarContentView(frame: NSRect(origin: .zero, size: barSize), coordinator: nil)
        let topSurface = ToolbarCapsuleSurfaceView(
            cornerRadius: Self.capsuleRadius,
            scrimAlpha: 0.96,
            content: topContent
        )
        topSurface.frame = topBarFrame
        topContent.applyState(
            ToolbarViewState(
                appName: "Arc",
                appIcon: ToolbarIconArt.previewAppIcon(),
                mode: .element,
                frozen: false,
                markersHidden: false,
                verbosity: .standard,
                markerColor: .blue,
                clearAfterCopy: false,
                clickMarkerToDelete: false,
                singleKeyShortcutsEnabled: true,
                annotationCount: 4,
                copyableCount: 4,
                allPermissionsGranted: true,
                compact: compact
            ),
            animatedMode: false
        )

        let bottomContent = ToolbarContentView(frame: NSRect(origin: .zero, size: barSize), coordinator: nil)
        let bottomSurface = ToolbarCapsuleSurfaceView(
            cornerRadius: Self.capsuleRadius,
            scrimAlpha: 0.96,
            content: bottomContent
        )
        bottomSurface.frame = bottomBarFrame
        bottomContent.applyState(
            ToolbarViewState(
                appName: "Lotbook",
                appIcon: ToolbarIconArt.previewAppIcon(),
                mode: .multiSelect,
                frozen: true,
                markersHidden: true,
                verbosity: .detailed,
                markerColor: .crimson,
                clearAfterCopy: true,
                clickMarkerToDelete: false,
                singleKeyShortcutsEnabled: true,
                annotationCount: 12,
                copyableCount: 12,
                allPermissionsGranted: false,
                compact: compact
            ),
            animatedMode: false
        )

        canvas.addSubview(topSurface)
        canvas.addSubview(bottomSurface)

        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -10000.0, y: -10000.0), size: canvasSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }
        window.isOpaque = true
        window.contentView = canvas
        canvas.layoutSubtreeIfNeeded()
        topContent.refreshModeIndicatorLayout()
        bottomContent.refreshModeIndicatorLayout()
        window.layoutIfNeeded()
        canvas.displayIfNeeded()

        let scale = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(canvasSize.width) * scale,
            pixelsHigh: Int(canvasSize.height) * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return false
        }
        rep.size = canvasSize
        canvas.cacheDisplay(in: canvas.bounds, to: rep)

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            return false
        }
        do {
            try pngData.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private static func loadInitialOrigin(in screenRect: NSRect, size: NSSize) -> NSPoint {
        if let saved = UserDefaults.standard.array(forKey: originDefaultsKey) as? [Double],
           saved.count == 2 {
            let candidate = NSPoint(x: saved[0], y: saved[1])
            let clampedX = min(
                max(candidate.x, screenRect.minX + 12),
                max(screenRect.minX + 12, screenRect.maxX - size.width - 12)
            )
            let clampedY = min(
                max(candidate.y, screenRect.minY + 12),
                max(screenRect.minY + 12, screenRect.maxY - size.height - 12)
            )
            return NSPoint(x: clampedX, y: clampedY)
        }
        return NSPoint(
            x: screenRect.midX - size.width / 2.0,
            y: screenRect.minY + 28.0
        )
    }
}

// MARK: - Palette & Shared State

private enum ToolbarTokens {
    static let buttonSize: CGFloat = 32.0
    static let iconSize: CGFloat = 19
    static let windowWidth: CGFloat = 44
    static let copyWidth: CGFloat = 88
    static let toolWidth: CGFloat = 96
    static let compactBarWidth = toolWidth + copyWidth + buttonSize * 4 + 1 + itemSpacing * 6 + horizontalPadding * 2
    static let barWidth = buttonSize * 11 + windowWidth + copyWidth + 4 + itemSpacing * 16 + horizontalPadding * 2
    static let itemSpacing: CGFloat = 3.0
    static let horizontalPadding: CGFloat = 6.0

    static let scrimBaseNS = NSColor(srgbRed: 20.0 / 255.0, green: 20.0 / 255.0, blue: 23.0 / 255.0, alpha: 1.0)
    static let activeCircleNS = NSColor.white.withAlphaComponent(0.16)
    static let activeCircleHoverNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.175)
    static let hoverCircleNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.075)
    static let dangerHoverCircleNS = ReticleTheme.dangerNS.withAlphaComponent(0.16)
    static let dividerNS = NSColor.white.withAlphaComponent(0.17)

    static let iconActiveNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    static let iconRestingNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.88)
    static let iconMutedNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.42)
    static let iconDisabledNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.28)
    static let badgeBlueNS = ReticleTheme.badgeNS(for: .blue)
    static let shortcutInkNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.56)
}

enum ToolbarSize: String, CaseIterable {
    case automatic = "Automatic"
    case compact = "Compact"
    case full = "Full"

    private static let defaultsKey = "ReticleToolbarSize"
    static var preferred: Self {
        get { UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .automatic }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    func usesCompactLayout(targetWidth: CGFloat?, screenWidth: CGFloat?) -> Bool {
        let needed = ToolbarTokens.barWidth + 24
        if let screenWidth, screenWidth < needed { return true }
        return self == .compact || (self == .automatic && (targetWidth ?? needed) < needed)
    }
}

struct ToolbarViewState {
    var appName: String
    var appIcon: NSImage?
    var mode: OverlayMode
    var frozen: Bool
    var markersHidden: Bool
    var verbosity: OutputVerbosity
    var markerColor: MarkerColor
    var clearAfterCopy: Bool
    var clickMarkerToDelete: Bool
    var singleKeyShortcutsEnabled: Bool
    var annotationCount: Int
    var copyableCount: Int
    var allPermissionsGranted: Bool
    var compact: Bool
}

// MARK: - Preview Canvas

@MainActor
private final class ToolbarPreviewCanvasView: NSView {
    private let capsuleFrames: [NSRect]
    private let capsuleRadius: CGFloat

    init(frame: NSRect, capsuleFrames: [NSRect], capsuleRadius: CGFloat) {
        self.capsuleFrames = capsuleFrames
        self.capsuleRadius = capsuleRadius
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let halfH = bounds.height / 2.0
        ctx.setFillColor(NSColor(srgbRed: 14.0 / 255.0, green: 15.0 / 255.0, blue: 19.0 / 255.0, alpha: 1.0).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: bounds.width, height: halfH))
        ctx.setFillColor(NSColor(srgbRed: 243.0 / 255.0, green: 244.0 / 255.0, blue: 247.0 / 255.0, alpha: 1.0).cgColor)
        ctx.fill(CGRect(x: 0, y: halfH, width: bounds.width, height: halfH))

        for (index, rect) in capsuleFrames.enumerated() {
            ctx.saveGState()
            let shadowAlpha: CGFloat = index == 0 ? 0.24 : 0.50
            ctx.setShadow(
                offset: CGSize(width: 0, height: -5),
                blur: 16.0,
                color: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: shadowAlpha).cgColor
            )
            let path = CGPath(roundedRect: rect, cornerWidth: capsuleRadius, cornerHeight: capsuleRadius, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(ToolbarTokens.scrimBaseNS.cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }
    }
}

// MARK: - Capsule Surface

@MainActor
private final class ToolbarCapsuleSurfaceView: NSView {
    init(cornerRadius: CGFloat, scrimAlpha: CGFloat = 0.96, content: NSView) {
        super.init(frame: content.frame)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous

        let effectView = NSVisualEffectView()
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.appearance = NSAppearance(named: .darkAqua)
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = cornerRadius
        effectView.layer?.cornerCurve = .continuous
        effectView.layer?.masksToBounds = true
        effectView.translatesAutoresizingMaskIntoConstraints = false

        let scrimView = RoundedFillView(
            cornerRadius: cornerRadius,
            fillColor: ToolbarTokens.scrimBaseNS.withAlphaComponent(scrimAlpha)
        )
        scrimView.translatesAutoresizingMaskIntoConstraints = false

        let rimView = ToolbarRimView(cornerRadius: cornerRadius)
        rimView.translatesAutoresizingMaskIntoConstraints = false

        content.translatesAutoresizingMaskIntoConstraints = false

        addSubview(effectView)
        addSubview(scrimView)
        addSubview(content)
        addSubview(rimView)

        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),

            scrimView.topAnchor.constraint(equalTo: topAnchor),
            scrimView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrimView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrimView.trailingAnchor.constraint(equalTo: trailingAnchor),

            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),

            rimView.topAnchor.constraint(equalTo: topAnchor),
            rimView.bottomAnchor.constraint(equalTo: bottomAnchor),
            rimView.leadingAnchor.constraint(equalTo: leadingAnchor),
            rimView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
private final class RoundedFillView: NSView {
    private let cornerRadius: CGFloat
    var fillColor: NSColor {
        didSet {
            needsDisplay = true
        }
    }

    init(cornerRadius: CGFloat, fillColor: NSColor) {
        self.cornerRadius = cornerRadius
        self.fillColor = fillColor
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 0, bounds.height > 0 else { return }
        let r = min(cornerRadius, bounds.height / 2.0, bounds.width / 2.0)
        let path = CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(fillColor.cgColor)
        ctx.fillPath()
    }
}

@MainActor
private final class ToolbarRimView: NSView {
    private let cornerRadius: CGFloat

    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 2, bounds.height > 2 else { return }
        let inset = bounds.insetBy(dx: 0.5, dy: 0.5)
        let r = min(max(0, cornerRadius - 0.5), inset.height / 2.0, inset.width / 2.0)
        let path = CGPath(roundedRect: inset, cornerWidth: r, cornerHeight: r, transform: nil)

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setLineWidth(1.0)
        ctx.replacePathWithStrokedPath()
        ctx.clip()

        let colors = [
            NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.10).cgColor,
            NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.045).cgColor,
            NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.03).cgColor,
        ] as CFArray
        let locations: [CGFloat] = [0.0, 0.5, 1.0]
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: locations) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: bounds.midX, y: bounds.maxY),
                end: CGPoint(x: bounds.midX, y: bounds.minY),
                options: []
            )
        }
        ctx.restoreGState()
    }
}

// MARK: - Precision Monoline Vector Icons (18x18 flipped templates)

@MainActor
private enum ToolbarIconArt {
    private static let canvasSize = NSSize(width: 18, height: 18)

    private static func makeTemplate(_ draw: @escaping () -> Void) -> NSImage {
        let img = NSImage(size: canvasSize, flipped: true) { _ in
            NSColor.white.setStroke()
            NSColor.white.setFill()
            draw()
            return true
        }
        img.isTemplate = true
        img.cacheMode = .never
        return img
    }

    static let pause: NSImage = makeTemplate {
        let left = NSBezierPath(roundedRect: NSRect(x: 5.6, y: 3.5, width: 1.8, height: 11.0), xRadius: 0.9, yRadius: 0.9)
        let right = NSBezierPath(roundedRect: NSRect(x: 10.6, y: 3.5, width: 1.8, height: 11.0), xRadius: 0.9, yRadius: 0.9)
        left.fill()
        right.fill()
    }

    static let play: NSImage = makeTemplate {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 6.3, y: 4.3))
        path.line(to: NSPoint(x: 13.5, y: 9.0))
        path.line(to: NSPoint(x: 6.3, y: 13.7))
        path.close()
        path.lineWidth = 1.5
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        path.stroke()
    }

    static let cursor: NSImage = makeTemplate {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 4.3, y: 2.9))
        path.line(to: NSPoint(x: 14.3, y: 7.4))
        path.line(to: NSPoint(x: 9.7, y: 9.5))
        path.line(to: NSPoint(x: 7.6, y: 14.1))
        path.close()
        path.lineWidth = 1.45
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        path.stroke()

        let tail = NSBezierPath()
        tail.move(to: NSPoint(x: 10.1, y: 9.9))
        tail.line(to: NSPoint(x: 13.7, y: 13.5))
        tail.lineWidth = 1.45
        tail.lineCapStyle = .round
        tail.stroke()
    }

    static let windowFallback: NSImage = makeTemplate {
        let frame = NSBezierPath(roundedRect: NSRect(x: 2.4, y: 3.3, width: 13.2, height: 11.4), xRadius: 2.6, yRadius: 2.6)
        frame.lineWidth = 1.5
        frame.stroke()

        let bar = NSBezierPath()
        bar.move(to: NSPoint(x: 2.4, y: 6.8))
        bar.line(to: NSPoint(x: 15.6, y: 6.8))
        bar.lineWidth = 1.3
        bar.stroke()

        NSBezierPath(ovalIn: NSRect(x: 4.4, y: 4.55, width: 1.15, height: 1.15)).fill()
        NSBezierPath(ovalIn: NSRect(x: 6.45, y: 4.55, width: 1.15, height: 1.15)).fill()
    }

    static let inspect: NSImage = makeTemplate {
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            let mask = CGMutablePath()
            mask.addRect(CGRect(x: 0, y: 0, width: 18, height: 18))
            mask.addRect(CGRect(x: 8.1, y: 8.1, width: 9.9, height: 9.9))
            ctx.addPath(mask)
            ctx.clip(using: .evenOdd)

            let box = NSBezierPath(roundedRect: NSRect(x: 2.6, y: 2.6, width: 10.8, height: 10.8), xRadius: 2.5, yRadius: 2.5)
            box.lineWidth = 1.5
            box.lineCapStyle = .round
            box.stroke()
            ctx.restoreGState()
        }

        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 9.3, y: 9.3))
        arrow.line(to: NSPoint(x: 15.4, y: 11.6))
        arrow.line(to: NSPoint(x: 12.6, y: 12.6))
        arrow.line(to: NSPoint(x: 11.6, y: 15.4))
        arrow.close()
        arrow.lineWidth = 1.4
        arrow.lineJoinStyle = .round
        arrow.lineCapStyle = .round
        arrow.stroke()
    }

    static let multiSelect: NSImage = makeTemplate {
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            let mask = CGMutablePath()
            mask.addRect(CGRect(x: 0, y: 0, width: 18, height: 18))
            mask.addRoundedRect(in: CGRect(x: 6.1, y: 6.7, width: 10.6, height: 9.8), cornerWidth: 2.6, cornerHeight: 2.6)
            ctx.addPath(mask)
            ctx.clip(using: .evenOdd)

            let back = NSBezierPath(roundedRect: NSRect(x: 2.2, y: 2.4, width: 8.4, height: 7.6), xRadius: 1.9, yRadius: 1.9)
            back.lineWidth = 1.45
            back.stroke()
            ctx.restoreGState()
        }

        let front = NSBezierPath(roundedRect: NSRect(x: 7.4, y: 8.0, width: 8.4, height: 7.6), xRadius: 1.9, yRadius: 1.9)
        front.lineWidth = 1.5
        front.stroke()

        let plus = NSBezierPath()
        plus.move(to: NSPoint(x: 11.6, y: 10.1))
        plus.line(to: NSPoint(x: 11.6, y: 13.5))
        plus.move(to: NSPoint(x: 9.9, y: 11.8))
        plus.line(to: NSPoint(x: 13.3, y: 11.8))
        plus.lineWidth = 1.45
        plus.lineCapStyle = .round
        plus.stroke()
    }

    static let layout: NSImage = makeTemplate {
        let ghost = NSBezierPath(roundedRect: NSRect(x: 2.5, y: 2.5, width: 5.8, height: 5.8), xRadius: 1.5, yRadius: 1.5)
        ghost.lineWidth = 1.35
        let dash: [CGFloat] = [2.0, 1.8]
        ghost.setLineDash(dash, count: 2, phase: 0.4)
        ghost.stroke()

        let placed = NSBezierPath(roundedRect: NSRect(x: 9.7, y: 9.7, width: 5.8, height: 5.8), xRadius: 1.5, yRadius: 1.5)
        placed.lineWidth = 1.5
        placed.stroke()

        let arc = NSBezierPath()
        arc.move(to: NSPoint(x: 10.4, y: 4.8))
        arc.curve(
            to: NSPoint(x: 12.8, y: 7.4),
            controlPoint1: NSPoint(x: 12.1, y: 4.8),
            controlPoint2: NSPoint(x: 12.8, y: 5.6)
        )
        arc.lineWidth = 1.35
        arc.lineCapStyle = .round
        arc.stroke()

        let head = NSBezierPath()
        head.move(to: NSPoint(x: 11.1, y: 6.1))
        head.line(to: NSPoint(x: 12.8, y: 7.6))
        head.line(to: NSPoint(x: 14.4, y: 5.9))
        head.lineWidth = 1.35
        head.lineCapStyle = .round
        head.lineJoinStyle = .round
        head.stroke()
    }

    static let region: NSImage = makeTemplate {
        let minC: CGFloat = 2.5
        let maxC: CGFloat = 15.5
        let r: CGFloat = 2.6
        let arm: CGFloat = 3.8
        let path = NSBezierPath()

        // Top-left
        path.move(to: NSPoint(x: minC, y: minC + arm))
        path.line(to: NSPoint(x: minC, y: minC + r))
        path.appendArc(from: NSPoint(x: minC, y: minC), to: NSPoint(x: minC + r, y: minC), radius: r)
        path.line(to: NSPoint(x: minC + arm, y: minC))

        // Top-right
        path.move(to: NSPoint(x: maxC - arm, y: minC))
        path.line(to: NSPoint(x: maxC - r, y: minC))
        path.appendArc(from: NSPoint(x: maxC, y: minC), to: NSPoint(x: maxC, y: minC + r), radius: r)
        path.line(to: NSPoint(x: maxC, y: minC + arm))

        // Bottom-right
        path.move(to: NSPoint(x: maxC, y: maxC - arm))
        path.line(to: NSPoint(x: maxC, y: maxC - r))
        path.appendArc(from: NSPoint(x: maxC, y: maxC), to: NSPoint(x: maxC - r, y: maxC), radius: r)
        path.line(to: NSPoint(x: maxC - arm, y: maxC))

        // Bottom-left
        path.move(to: NSPoint(x: minC + arm, y: maxC))
        path.line(to: NSPoint(x: minC + r, y: maxC))
        path.appendArc(from: NSPoint(x: minC, y: maxC), to: NSPoint(x: minC, y: maxC - r), radius: r)
        path.line(to: NSPoint(x: minC, y: maxC - arm))

        // Subtle center plus tick to distinguish Capture Area from window corners
        path.move(to: NSPoint(x: 7.2, y: 9.0))
        path.line(to: NSPoint(x: 10.8, y: 9.0))
        path.move(to: NSPoint(x: 9.0, y: 7.2))
        path.line(to: NSPoint(x: 9.0, y: 10.8))

        path.lineWidth = 1.5
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }

    static let text: NSImage = makeTemplate {
        let path = NSBezierPath()
        // Top crossbar with subtle terminal serifs (clean typographic T)
        path.move(to: NSPoint(x: 4.1, y: 5.0))
        path.line(to: NSPoint(x: 4.1, y: 3.5))
        path.line(to: NSPoint(x: 13.9, y: 3.5))
        path.line(to: NSPoint(x: 13.9, y: 5.0))
        // Vertical stem
        path.move(to: NSPoint(x: 9.0, y: 3.5))
        path.line(to: NSPoint(x: 9.0, y: 14.5))
        // Foot serif
        path.move(to: NSPoint(x: 6.6, y: 14.5))
        path.line(to: NSPoint(x: 11.4, y: 14.5))
        path.lineWidth = 1.55
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }

    private static func strokeEyeContours() {
        let outline = NSBezierPath()
        outline.move(to: NSPoint(x: 2.0, y: 9.0))
        outline.curve(
            to: NSPoint(x: 16.0, y: 9.0),
            controlPoint1: NSPoint(x: 5.0, y: 4.1),
            controlPoint2: NSPoint(x: 13.0, y: 4.1)
        )
        outline.curve(
            to: NSPoint(x: 2.0, y: 9.0),
            controlPoint1: NSPoint(x: 13.0, y: 13.9),
            controlPoint2: NSPoint(x: 5.0, y: 13.9)
        )
        outline.close()
        outline.lineWidth = 1.5
        outline.lineJoinStyle = .round
        outline.stroke()

        let pupil = NSBezierPath(ovalIn: NSRect(x: 6.85, y: 6.85, width: 4.3, height: 4.3))
        pupil.lineWidth = 1.5
        pupil.stroke()
    }

    static let eye: NSImage = makeTemplate {
        strokeEyeContours()
    }

    static let eyeSlash: NSImage = makeTemplate {
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            let mask = CGMutablePath()
            mask.addRect(CGRect(x: 0, y: 0, width: 18, height: 18))
            let slashCut = CGMutablePath()
            slashCut.move(to: CGPoint(x: 3.1, y: 14.9))
            slashCut.addLine(to: CGPoint(x: 14.9, y: 3.1))
            mask.addPath(slashCut.copy(strokingWithWidth: 3.4, lineCap: .round, lineJoin: .round, miterLimit: 2))
            ctx.addPath(mask)
            ctx.clip(using: .evenOdd)
            strokeEyeContours()
            ctx.restoreGState()
        }

        let slash = NSBezierPath()
        slash.move(to: NSPoint(x: 3.2, y: 14.8))
        slash.line(to: NSPoint(x: 14.8, y: 3.2))
        slash.lineWidth = 1.5
        slash.lineCapStyle = .round
        slash.stroke()
    }

    static let copy: NSImage = makeTemplate {
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            let mask = CGMutablePath()
            mask.addRect(CGRect(x: 0, y: 0, width: 18, height: 18))
            mask.addRoundedRect(in: CGRect(x: 1.5, y: 4.5, width: 10.6, height: 11.4), cornerWidth: 2.9, cornerHeight: 2.9)
            ctx.addPath(mask)
            ctx.clip(using: .evenOdd)

            let back = NSBezierPath(roundedRect: NSRect(x: 6.0, y: 2.3, width: 9.4, height: 10.2), xRadius: 2.2, yRadius: 2.2)
            back.lineWidth = 1.5
            back.stroke()
            ctx.restoreGState()
        }

        let front = NSBezierPath(roundedRect: NSRect(x: 2.6, y: 5.5, width: 9.4, height: 10.2), xRadius: 2.2, yRadius: 2.2)
        front.lineWidth = 1.5
        front.stroke()
    }

    static func swatchImage(for color: MarkerColor) -> NSImage {
        let size = NSSize(width: 12, height: 12)
        let img = NSImage(size: size, flipped: false) { rect in
            let circle = rect.insetBy(dx: 1.0, dy: 1.0)
            ReticleTheme.badgeNS(for: color).setFill()
            NSBezierPath(ovalIn: circle).fill()
            NSColor.white.withAlphaComponent(0.75).setStroke()
            let border = NSBezierPath(ovalIn: circle.insetBy(dx: 0.4, dy: 0.4))
            border.lineWidth = 0.8
            border.stroke()
            return true
        }
        img.isTemplate = false
        return img
    }

    static let checkmark: NSImage = makeTemplate {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 4.2, y: 9.5))
        path.line(to: NSPoint(x: 7.6, y: 12.9))
        path.line(to: NSPoint(x: 14.0, y: 5.3))
        path.lineWidth = 1.75
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }

    static let trash: NSImage = makeTemplate {
        let lid = NSBezierPath()
        lid.move(to: NSPoint(x: 3.3, y: 5.0))
        lid.line(to: NSPoint(x: 14.7, y: 5.0))
        lid.move(to: NSPoint(x: 6.8, y: 5.0))
        lid.line(to: NSPoint(x: 6.8, y: 4.1))
        lid.appendArc(from: NSPoint(x: 6.8, y: 3.3), to: NSPoint(x: 7.7, y: 3.3), radius: 0.85)
        lid.line(to: NSPoint(x: 10.3, y: 3.3))
        lid.appendArc(from: NSPoint(x: 11.2, y: 3.3), to: NSPoint(x: 11.2, y: 4.1), radius: 0.85)
        lid.line(to: NSPoint(x: 11.2, y: 5.0))
        lid.lineWidth = 1.45
        lid.lineCapStyle = .round
        lid.lineJoinStyle = .round
        lid.stroke()

        let body = NSBezierPath()
        body.move(to: NSPoint(x: 4.5, y: 5.0))
        body.line(to: NSPoint(x: 5.0, y: 13.0))
        body.appendArc(from: NSPoint(x: 5.1, y: 14.6), to: NSPoint(x: 6.7, y: 14.6), radius: 1.6)
        body.line(to: NSPoint(x: 11.3, y: 14.6))
        body.appendArc(from: NSPoint(x: 12.9, y: 14.6), to: NSPoint(x: 13.0, y: 13.0), radius: 1.6)
        body.line(to: NSPoint(x: 13.5, y: 5.0))
        body.move(to: NSPoint(x: 7.5, y: 7.6))
        body.line(to: NSPoint(x: 7.5, y: 12.1))
        body.move(to: NSPoint(x: 10.5, y: 7.6))
        body.line(to: NSPoint(x: 10.5, y: 12.1))
        body.lineWidth = 1.45
        body.lineCapStyle = .round
        body.lineJoinStyle = .round
        body.stroke()
    }

    static let gear: NSImage = {
        if let base = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15.0, weight: .regular)
            let styled = base.withSymbolConfiguration(cfg) ?? base
            styled.isTemplate = true
            return styled
        }
        return windowFallback
    }()

    static let close: NSImage = makeTemplate {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 4.9, y: 4.9))
        path.line(to: NSPoint(x: 13.1, y: 13.1))
        path.move(to: NSPoint(x: 13.1, y: 4.9))
        path.line(to: NSPoint(x: 4.9, y: 13.1))
        path.lineWidth = 1.6
        path.lineCapStyle = .round
        path.stroke()
    }

    static func previewAppIcon() -> NSImage {
        let size = NSSize(width: 20, height: 20)
        let img = NSImage(size: size, flipped: true) { _ in
            let squircle = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 1.5, width: 17.0, height: 17.0), xRadius: 4.4, yRadius: 4.4)
            NSColor(srgbRed: 56.0 / 255.0, green: 58.0 / 255.0, blue: 64.0 / 255.0, alpha: 1.0).setFill()
            squircle.fill()
            NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.16).setStroke()
            squircle.lineWidth = 0.75
            squircle.stroke()

            let inner = NSBezierPath(ovalIn: NSRect(x: 7.0, y: 7.0, width: 6.0, height: 6.0))
            NSColor(srgbRed: 236.0 / 255.0, green: 238.0 / 255.0, blue: 242.0 / 255.0, alpha: 0.94).setFill()
            inner.fill()
            return true
        }
        img.isTemplate = false
        return img
    }
}

// MARK: - Top-Right Micro-Badges

@MainActor
private final class ToolbarCountBadgeView: NSView {
    private static let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
    private static let badgeHeight: CGFloat = 18
    private var displayCount: String { count > 99 ? "99+" : String(count) }

    private(set) var count: Int = 0
    private var badgeFillNS: NSColor = ToolbarTokens.badgeBlueNS
    private var widthConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect = .zero) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.badgeHeight).isActive = true
        let wc = widthAnchor.constraint(equalToConstant: Self.badgeHeight)
        wc.isActive = true
        self.widthConstraint = wc
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: computedWidth(), height: Self.badgeHeight)
    }

    func update(count newCount: Int, color: NSColor, animated: Bool) {
        let changed = newCount != count
        guard changed || color != badgeFillNS else { return }
        badgeFillNS = color
        count = max(0, newCount)
        if count <= 0 {
            isHidden = true
            return
        }
        isHidden = false
        widthConstraint?.constant = computedWidth()
        invalidateIntrinsicContentSize()
        needsDisplay = true
        if animated && changed {
            playBadgePop()
        }
    }

    private func computedWidth() -> CGFloat {
        guard count >= 10 else { return Self.badgeHeight }
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.badgeFont]
        let digitWidth = (displayCount as NSString).size(withAttributes: attrs).width
        return max(20, ceil(digitWidth) + 7)
    }

    private func playBadgePop() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer else { return }
        let cx = bounds.midX
        let cy = bounds.midY
        var start = CATransform3DMakeTranslation(cx, cy, 0)
        start = CATransform3DScale(start, 0.88, 0.88, 1.0)
        start = CATransform3DTranslate(start, -cx, -cy, 0)

        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: start)
        anim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        anim.duration = 0.15
        anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)
        layer.add(anim, forKey: "badgePop")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard count > 0, let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 0, bounds.height > 0 else {
            return
        }
        let inner = bounds
        let innerRadius = inner.height / 2.0
        let innerPath = CGPath(roundedRect: inner, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)
        ctx.addPath(innerPath)
        ctx.setFillColor(badgeFillNS.cgColor)
        ctx.fillPath()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.badgeFont,
            .foregroundColor: NSColor.white.cgColor,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): false,
        ]
        let attrStr = NSAttributedString(string: displayCount, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let tx = inner.midX - glyphBounds.midX
        let ty = inner.midY - glyphBounds.midY

        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: tx, y: ty)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

// MARK: - Toolbar Content

@MainActor
final class ToolbarContentView: NSView {
    private weak var coordinator: OverlayCoordinator?
    private var dragStartScreenPoint: NSPoint?
    private var panelStartOrigin: NSPoint?

    private let windowBtn = ToolbarWindowMenuButton()
    private let freezeBtn = ToolbarButton(icon: ToolbarIconArt.pause, showsOwnActiveCircle: true)
    private let visibilityBtn = ToolbarButton(icon: ToolbarIconArt.eye, showsOwnActiveCircle: true)

    private let modeGroupView = NSView()
    private let modeMenuBtn = ToolbarButton(icon: ToolbarIconArt.inspect, showsToolName: true)
    private var fullOnlyViews: [NSView] = []
    private var isCompact = false
    private var tools: [(mode: OverlayMode, button: ToolbarButton, label: String, key: String)] {
        [
            (.cursor, cursorBtn, "Interact", "1"),
            (.element, targetBtn, "Inspect", "V"),
            (.multiSelect, multiBtn, "Group", "M"),
            (.text, textBtn, "Text", "T"),
            (.region, regionBtn, "Area", "R"),
            (.layout, layoutBtn, "Layout", "L"),
        ]
    }
    private let modeIndicatorView = RoundedFillView(cornerRadius: 9, fillColor: ReticleTheme.pearlNS)
    private let cursorBtn = ToolbarButton(icon: ToolbarIconArt.cursor)
    private let targetBtn = ToolbarButton(icon: ToolbarIconArt.inspect)
    private let multiBtn = ToolbarButton(icon: ToolbarIconArt.multiSelect)
    private let textBtn = ToolbarButton(icon: ToolbarIconArt.text)
    private let regionBtn = ToolbarButton(icon: ToolbarIconArt.region)
    private let layoutBtn = ToolbarButton(icon: ToolbarIconArt.layout)

    private let copyBtn = ToolbarButton(icon: ToolbarIconArt.copy, showsCountBadge: true)
    private let clearBtn = ToolbarButton(icon: ToolbarIconArt.trash, dangerOnHover: true)
    private let settingsBtn = ToolbarSettingsMenuButton()
    private let closeBtn = ToolbarButton(icon: ToolbarIconArt.close)

    private let stack = NSStackView()
    private let tooltipPanel = ToolbarTooltipPanel()
    private var tooltipDelayWorkItem: DispatchWorkItem?
    private weak var hoveredTooltipSource: NSView?
    private var lastTooltipHideTime: CFAbsoluteTime = 0
    private var currentMode: OverlayMode = .element
    private var lastMode: OverlayMode?
    private var pendingAnimatedModeChange = false
    private var cachedAppPID: pid_t?
    private var cachedAppIcon: NSImage?
    private var lastCopyableCount = 0
    private var didFit = false
    private var copyRevertWorkItem: DispatchWorkItem?
    private var isShowingCopyCheckmark = false

    init(frame frameRect: NSRect, coordinator: OverlayCoordinator?) {
        self.coordinator = coordinator
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        setAccessibilityElement(true)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("Annotation tools")
        setupControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func layout() {
        super.layout()
        updateModeIndicator(animated: false)
    }

    func refreshModeIndicatorLayout() {
        layoutSubtreeIfNeeded()
        updateModeIndicator(animated: false)
    }

    private func setupControls() {
        windowBtn.onPopulateWindows = { [weak self] in
            self?.hideTooltipImmediately()
            return self?.coordinator?.availableTargetWindows() ?? []
        }
        windowBtn.onSelectWindow = { [weak self] win in
            self?.coordinator?.selectTargetWindow(win)
        }
        windowBtn.currentSelectionProvider = { [weak self] in
            guard let surface = self?.coordinator?.session?.surface ?? self?.coordinator?.bootstrap?.surface else {
                return (nil, nil)
            }
            return (surface.pid, surface.windowID)
        }
        bindTooltip(to: windowBtn) { [weak self] in
            let appName = (self?.coordinator?.session?.surface ?? self?.coordinator?.bootstrap?.surface)?
                .appName.trimmingCharacters(in: .whitespacesAndNewlines)
            let display = (appName?.isEmpty == false) ? appName! : "Window"
            return ("Switch window · \(display)", nil)
        }

        freezeBtn.target = self
        freezeBtn.action = #selector(toggleFreeze)
        bindTooltip(to: freezeBtn) { [weak self] in
            (self?.coordinator?.frozen == true) ? ("Resume Live", "P") : ("Freeze Screen", "P")
        }

        visibilityBtn.target = self
        visibilityBtn.action = #selector(toggleMarkersVisibility)
        bindTooltip(to: visibilityBtn) { [weak self] in
            (self?.coordinator?.markersHidden == true) ? ("Show Markers", "H") : ("Hide Markers", "H")
        }

        cursorBtn.target = self
        cursorBtn.action = #selector(selectCursorMode)
        bindTooltip(to: cursorBtn, accessibilityLabel: "Interact with App") { [weak self] in
            if let app = self?.coordinator, app.isCapturingInput, !app.frozen, !app.hasActiveMouseTap {
                return ("Interact with App · Hold ⌥ to scroll", "1")
            }
            return ("Interact with App", "1")
        }

        targetBtn.target = self
        targetBtn.action = #selector(selectTargetMode)
        bindTooltip(to: targetBtn) { ("Inspect Element", "V") }

        multiBtn.target = self
        multiBtn.action = #selector(selectMultiSelectMode)
        bindTooltip(to: multiBtn) { ("Multi-Select", "M") }

        textBtn.target = self
        textBtn.action = #selector(selectTextMode)
        bindTooltip(to: textBtn) { ("Select Text", "T") }

        regionBtn.target = self
        regionBtn.action = #selector(selectRegionMode)
        bindTooltip(to: regionBtn) { ("Capture Area", "R") }

        layoutBtn.target = self
        layoutBtn.action = #selector(selectLayoutMode)
        bindTooltip(to: layoutBtn) { ("Layout Move & Place", "L") }

        modeMenuBtn.target = self
        modeMenuBtn.action = #selector(showTools)
        modeMenuBtn.isHidden = true
        bindTooltip(to: modeMenuBtn) { ("Change tool", nil) }

        modeGroupView.wantsLayer = true
        modeGroupView.layer?.backgroundColor = NSColor.clear.cgColor
        modeGroupView.layer?.borderWidth = 0
        modeGroupView.layer?.masksToBounds = false
        modeGroupView.translatesAutoresizingMaskIntoConstraints = false

        modeIndicatorView.translatesAutoresizingMaskIntoConstraints = true
        modeIndicatorView.frame = NSRect(x: 0, y: 0, width: ToolbarTokens.buttonSize, height: ToolbarTokens.buttonSize)
        modeGroupView.addSubview(modeIndicatorView)

        let railStack = NSStackView(views: [cursorBtn, targetBtn, multiBtn, textBtn, regionBtn, layoutBtn])
        railStack.orientation = .horizontal
        railStack.alignment = .centerY
        railStack.spacing = ToolbarTokens.itemSpacing
        railStack.translatesAutoresizingMaskIntoConstraints = false
        modeGroupView.addSubview(railStack)
        NSLayoutConstraint.activate([
            railStack.topAnchor.constraint(equalTo: modeGroupView.topAnchor),
            railStack.bottomAnchor.constraint(equalTo: modeGroupView.bottomAnchor),
            railStack.leadingAnchor.constraint(equalTo: modeGroupView.leadingAnchor),
            railStack.trailingAnchor.constraint(equalTo: modeGroupView.trailingAnchor),
        ])

        copyBtn.target = self
        copyBtn.action = #selector(copyAction)
        bindTooltip(to: copyBtn) { [weak self] in
            guard let self else { return ("Copy Annotations", "⌘C") }
            if self.isShowingCopyCheckmark {
                return ("Copied to Clipboard", "⌘C")
            }
            let count = self.coordinator?.copyablePinCount ?? 0
            if count == 0 {
                return ("Add a pin to copy", nil)
            }
            let noun = count == 1 ? "Pin" : "Pins"
            return ("Copy \(count) \(noun)", "⌘C")
        }

        clearBtn.target = self
        clearBtn.action = #selector(clearAction)
        bindTooltip(to: clearBtn) { [weak self] in
            let count = self?.coordinator?.session?.annotations.count ?? 0
            return (count > 0 ? "Clear All" : "No Annotations", count > 0 ? "⌘⌫" : nil)
        }

        settingsBtn.onBuildActions = { [weak self] menu in
            self?.addToolbarActions(to: menu)
        }
        settingsBtn.onWillOpenMenu = { [weak self] in
            self?.hideTooltipImmediately()
        }
        settingsBtn.onSelectVerbosity = { [weak self] verbosity in
            self?.coordinator?.setVerbosity(verbosity)
        }
        settingsBtn.onSelectMarkerColor = { [weak self] color in
            self?.coordinator?.setMarkerColor(color)
        }
        settingsBtn.onToggleClearAfterCopy = { [weak self] in
            self?.coordinator?.toggleClearAfterCopy()
        }
        settingsBtn.onToggleClickMarkerToDelete = { [weak self] in
            self?.coordinator?.toggleClickMarkerToDelete()
        }
        settingsBtn.onToggleSingleKeyShortcuts = { [weak self] in
            self?.coordinator?.toggleSingleKeyShortcuts()
        }
        settingsBtn.onOpenPermissions = { [weak self] in
            self?.coordinator?.openPermissionsFromOverlay()
        }
        bindTooltip(to: settingsBtn) { ("Settings", nil) }

        closeBtn.target = self
        closeBtn.action = #selector(closeAction)
        bindTooltip(to: closeBtn) { ("Close", "Esc") }

        let targetDivider = makeDivider()
        let modeDivider = makeDivider()
        let actionDivider = makeDivider()
        fullOnlyViews = [windowBtn, targetDivider, modeGroupView, modeDivider, actionDivider, clearBtn]
        for view in [
            windowBtn,
            targetDivider,
            modeGroupView,
            modeMenuBtn,
            modeDivider,
            freezeBtn,
            visibilityBtn,
            actionDivider,
            copyBtn,
            clearBtn,
            settingsBtn,
            makeDivider(),
            closeBtn,
        ] {
            stack.addArrangedSubview(view)
        }
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = ToolbarTokens.itemSpacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func prepareForDismissal() {
        tooltipDelayWorkItem?.cancel()
        tooltipDelayWorkItem = nil
        copyRevertWorkItem?.cancel()
        copyRevertWorkItem = nil
        hoveredTooltipSource = nil
        tooltipPanel.orderOut(nil)
    }

    func hideTooltipImmediately() {
        tooltipDelayWorkItem?.cancel()
        tooltipDelayWorkItem = nil
        if tooltipPanel.isVisible {
            lastTooltipHideTime = CFAbsoluteTimeGetCurrent()
            tooltipPanel.hide()
        }
        hoveredTooltipSource = nil
    }

    private func bindTooltip(
        to button: ToolbarHoverReporting, accessibilityLabel: String? = nil,
        content: @escaping @MainActor () -> (String, String?)
    ) {
        let (title, shortcut) = content()
        button.setAccessibilityLabel(accessibilityLabel ?? title)
        button.setAccessibilityHelp(shortcut.map { "Shortcut \($0)" })
        button.onHoverChanged = { [weak self, weak button] hovered in
            guard let self, let view = button else { return }
            if hovered {
                self.scheduleTooltip(for: view, content: content)
            } else if self.hoveredTooltipSource === view {
                self.hideTooltipImmediately()
            }
        }
    }

    private func scheduleTooltip(for view: NSView, content: @escaping @MainActor () -> (String, String?)) {
        tooltipDelayWorkItem?.cancel()
        tooltipDelayWorkItem = nil
        hoveredTooltipSource = view
        guard ReticleTheme.popupMenuDepth == 0 else { return }

        let (title, shortcut) = content()
        let isWarm = tooltipPanel.isVisible || (CFAbsoluteTimeGetCurrent() - lastTooltipHideTime <= 0.35)
        if isWarm {
            presentTooltip(title: title, shortcut: shortcut, anchoredTo: view, animated: false)
            return
        }

        let work = DispatchWorkItem { [weak self, weak view] in
            MainActor.assumeIsolated {
                guard let self, let view, self.hoveredTooltipSource === view, ReticleTheme.popupMenuDepth == 0 else {
                    return
                }
                let (freshTitle, freshShortcut) = content()
                self.presentTooltip(title: freshTitle, shortcut: freshShortcut, anchoredTo: view, animated: true)
            }
        }
        tooltipDelayWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func presentTooltip(title: String, shortcut: String?, anchoredTo view: NSView, animated: Bool) {
        guard let hostWindow = view.window, hostWindow.isVisible else { return }
        let rectInWindow = view.convert(view.bounds, to: nil)
        let rectOnScreen = hostWindow.convertToScreen(rectInWindow)
        let singleKey = shortcut?.count == 1
        let hideShortcut = singleKey && coordinator?.singleKeyShortcutsEnabled == false
        tooltipPanel.show(title: title, shortcut: hideShortcut ? nil : shortcut, anchorScreenRect: rectOnScreen, screen: hostWindow.screen, animated: animated)
    }

    private func makeDivider() -> NSView {
        let divider = RoundedFillView(cornerRadius: 0.5, fillColor: ToolbarTokens.dividerNS)
        divider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            divider.widthAnchor.constraint(equalToConstant: 1.0),
            divider.heightAnchor.constraint(equalToConstant: 19),
        ])
        return divider
    }

    private func button(for mode: OverlayMode) -> ToolbarButton {
        switch mode {
        case .cursor: return cursorBtn
        case .element: return targetBtn
        case .multiSelect: return multiBtn
        case .text: return textBtn
        case .region: return regionBtn
        case .layout: return layoutBtn
        }
    }

    private func updateModeIndicator(animated: Bool) {
        guard !isCompact else { return }
        modeGroupView.layoutSubtreeIfNeeded()
        let activeBtn = button(for: currentMode)
        let targetFrame = activeBtn.convert(activeBtn.bounds, to: modeGroupView)
        guard !targetFrame.isEmpty else { return }

        let oldFrame = modeIndicatorView.frame
        let oldCenter = CGPoint(x: oldFrame.midX, y: oldFrame.midY)
        let newCenter = CGPoint(x: targetFrame.midX, y: targetFrame.midY)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if animated && !reduceMotion && oldFrame.width > 0 && hypot(newCenter.x - oldCenter.x, newCenter.y - oldCenter.y) > 0.5 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            modeIndicatorView.frame = targetFrame
            CATransaction.commit()

            if let layer = modeIndicatorView.layer {
                let dx = oldCenter.x - newCenter.x
                let dy = oldCenter.y - newCenter.y
                let slide = CABasicAnimation(keyPath: "transform")
                slide.fromValue = NSValue(caTransform3D: CATransform3DMakeTranslation(dx, dy, 0))
                slide.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                slide.duration = 0.085
                slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)
                layer.add(slide, forKey: "modeGlide")
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            modeIndicatorView.frame = targetFrame
            CATransaction.commit()
        }
    }

    func syncState() {
        guard let coordinator else { return }
        let surface = coordinator.session?.surface ?? coordinator.bootstrap?.surface
        if cachedAppPID != surface?.pid {
            cachedAppPID = surface?.pid
            cachedAppIcon = cachedAppPID.flatMap { NSRunningApplication(processIdentifier: $0)?.icon }
        }
        let appName = surface?.appName.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Window"
        let modeChanged = (lastMode != nil && lastMode != coordinator.mode)
        let shouldAnimateMode = modeChanged && pendingAnimatedModeChange
        pendingAnimatedModeChange = false

        applyState(
            ToolbarViewState(
                appName: appName.isEmpty ? "Window" : appName,
                appIcon: cachedAppIcon,
                mode: coordinator.mode,
                frozen: coordinator.frozen,
                markersHidden: coordinator.markersHidden,
                verbosity: coordinator.verbosity,
                markerColor: coordinator.markerColor,
                clearAfterCopy: coordinator.clearAfterCopy,
                clickMarkerToDelete: coordinator.clickMarkerToDelete,
                singleKeyShortcutsEnabled: coordinator.singleKeyShortcutsEnabled,
                annotationCount: coordinator.session?.annotations.count ?? 0,
                copyableCount: coordinator.copyablePinCount,
                allPermissionsGranted: coordinator.bootstrap?.permissions.allGranted ?? true,
                compact: ToolbarSize.preferred.usesCompactLayout(
                    targetWidth: coordinator.activeTargetWindowBounds?.cgRect.width,
                    screenWidth: window?.screen?.visibleFrame.width
                )
            ),
            animatedMode: shouldAnimateMode
        )
    }

    func applyState(_ state: ToolbarViewState, animatedMode: Bool) {
        currentMode = state.mode
        lastMode = state.mode

        windowBtn.updateIcon(state.appIcon)
        windowBtn.setAccessibilityLabel("Switch target window, \(state.appName)")
        windowBtn.setAccessibilityHelp(nil)
        settingsBtn.setAccessibilityHelp(state.allPermissionsGranted ? nil : "Manage optional permissions for live windows.")
        freezeBtn.setAccessibilityLabel(state.frozen ? "Resume live screen" : "Freeze screen")
        visibilityBtn.setAccessibilityLabel(state.markersHidden ? "Show pins" : "Hide pins")
        if state.compact != isCompact {
            isCompact = state.compact
            hideTooltipImmediately()
            for view in fullOnlyViews { view.isHidden = isCompact }
            modeMenuBtn.isHidden = !isCompact
            didFit = false
        }
        for tool in tools {
            var help = state.singleKeyShortcutsEnabled ? "Shortcut \(tool.key)" : nil
            if tool.mode == .cursor, !state.frozen, state.mode != .cursor, coordinator?.hasActiveMouseTap == false {
                help = (help.map { $0 + ". " } ?? "") + "Hold Option before scrolling to keep your current tool."
            }
            tool.button.setAccessibilityHelp(help)
            tool.button.setActive(state.mode == tool.mode)
            if isCompact && state.mode == tool.mode, let image = tool.button.glyphView.image {
                modeMenuBtn.setToolName(tool.label, icon: image)
            }
        }
        freezeBtn.setAccessibilityHelp(state.singleKeyShortcutsEnabled ? "Shortcut P" : nil)
        visibilityBtn.setAccessibilityHelp(state.singleKeyShortcutsEnabled ? "Shortcut H" : nil)

        freezeBtn.setIcon(state.frozen ? ToolbarIconArt.play : ToolbarIconArt.pause)
        freezeBtn.setActive(state.frozen)

        visibilityBtn.setIcon(state.markersHidden ? ToolbarIconArt.eyeSlash : ToolbarIconArt.eye)
        visibilityBtn.setActive(state.markersHidden)

        let count = max(0, state.copyableCount)
        let shouldPopBadge = count > lastCopyableCount && window != nil
        lastCopyableCount = count

        copyBtn.setIcon(isShowingCopyCheckmark ? ToolbarIconArt.checkmark : ToolbarIconArt.copy)
        let countLabel = count == 1 ? "1 pin" : "\(count) pins"
        copyBtn.setAccessibilityLabel(isShowingCopyCheckmark ? "Pins copied" : "Copy \(countLabel)")
        copyBtn.setAccessibilityHelp("Command C to copy. Command Shift C to copy and close.")
        copyBtn.setMuted(count == 0 && !isShowingCopyCheckmark)
        copyBtn.isEnabled = count > 0
        clearBtn.setAccessibilityLabel("Clear all pins")
        clearBtn.setAccessibilityHelp("Command Delete")
        copyBtn.setBadgeCount(count, color: ReticleTheme.toolbarBadgeNS(for: state.markerColor), animated: shouldPopBadge)

        clearBtn.isEnabled = state.annotationCount > 0

        settingsBtn.update(
            verbosity: state.verbosity,
            markerColor: state.markerColor,
            clearAfterCopy: state.clearAfterCopy,
            clickMarkerToDelete: state.clickMarkerToDelete,
            singleKeyShortcutsEnabled: state.singleKeyShortcutsEnabled
        )

        if window is ToolbarPanel, !didFit {
            fitPanelWidth()
            didFit = true
        }
        updateModeIndicator(animated: animatedMode)
    }

    func playCopySuccess() {
        copyRevertWorkItem?.cancel()
        isShowingCopyCheckmark = true
        syncState()

        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            copyBtn.playPop()
        }

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isShowingCopyCheckmark = false
                self.copyRevertWorkItem = nil
                self.syncState()
            }
        }
        copyRevertWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: work)
    }

    func playClearWiggle() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, clearBtn.isEnabled else { return }
        clearBtn.playWiggle()
    }

    private func fitPanelWidth() {
        guard let panel = window as? ToolbarPanel else { return }
        stack.layoutSubtreeIfNeeded()
        let desiredWidth = stack.fittingSize.width + ToolbarTokens.horizontalPadding * 2.0
        panel.fitWidth(desiredWidth)
    }

    // MARK: - Actions

    @objc private func showTools() {
        hideTooltipImmediately()
        let menu = NSMenu()
        menu.appearance = NSAppearance(named: .darkAqua)
        for tool in tools {
            let shortcut = coordinator?.singleKeyShortcutsEnabled == true ? tool.key.lowercased() : ""
            let item = NSMenuItem(
                title: tool.button.accessibilityLabel() ?? tool.label,
                action: tool.button.action,
                keyEquivalent: shortcut
            )
            item.keyEquivalentModifierMask = []
            item.target = self
            item.image = tool.button.glyphView.image
            item.state = tool.mode == currentMode ? .on : .off
            menu.addItem(item)
        }
        ReticleTheme.popupMenuDepth += 1
        defer { ReticleTheme.popupMenuDepth -= 1 }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: modeMenuBtn.bounds.height + 8), in: modeMenuBtn)
    }

    private func addToolbarActions(to menu: NSMenu) {
        guard let coordinator else { return }
        if isCompact {
            let app = coordinator.session?.surface.appName ?? "Window"
            menu.addItem(withTitle: "Target · \(app)", action: nil, keyEquivalent: "").submenu = windowBtn.makeWindowMenu()
            let clear = menu.addItem(withTitle: "Clear All Pins", action: #selector(clearAction), keyEquivalent: "\u{8}")
            clear.target = self
            clear.isEnabled = clearBtn.isEnabled
        }
        let undo = menu.addItem(withTitle: coordinator.undoRemovalTitle, action: #selector(undoRemoval), keyEquivalent: "z")
        undo.target = self
        undo.isEnabled = coordinator.canUndoRemoval
        let sizes = NSMenu()
        for (index, size) in ToolbarSize.allCases.enumerated() {
            let item = sizes.addItem(withTitle: size.rawValue, action: #selector(selectToolbarSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = size == .preferred ? .on : .off
        }
        menu.addItem(withTitle: "Toolbar Size", action: nil, keyEquivalent: "").submenu = sizes
        menu.addItem(.separator())
    }

    @objc private func selectToolbarSize(_ item: NSMenuItem) {
        guard ToolbarSize.allCases.indices.contains(item.tag) else { return }
        ToolbarSize.preferred = ToolbarSize.allCases[item.tag]
        syncState()
    }

    @objc private func undoRemoval() {
        coordinator?.undoRemoval()
    }

    @objc private func selectCursorMode() {
        pendingAnimatedModeChange = true
        coordinator?.setMode(.cursor)
    }

    @objc private func selectTargetMode() {
        pendingAnimatedModeChange = true
        coordinator?.setMode(.element)
    }

    @objc private func selectMultiSelectMode() {
        pendingAnimatedModeChange = true
        coordinator?.setMode(.multiSelect)
    }

    @objc private func selectLayoutMode() {
        pendingAnimatedModeChange = true
        coordinator?.setMode(.layout)
    }

    @objc private func toggleMarkersVisibility() {
        coordinator?.toggleMarkersVisibility()
    }

    @objc private func selectRegionMode() {
        pendingAnimatedModeChange = true
        coordinator?.setMode(.region)
    }

    @objc private func selectTextMode() {
        pendingAnimatedModeChange = true
        coordinator?.setMode(.text)
    }

    @objc private func toggleFreeze() {
        coordinator?.toggleFreeze()
    }

    @objc private func copyAction() {
        let dismiss = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        coordinator?.copyAllToPasteboard(andDismiss: dismiss)
    }

    @objc private func clearAction() {
        coordinator?.clearAnnotations()
    }

    @objc private func closeAction() {
        coordinator?.dismissOverlay()
    }

    // MARK: - Dragging

    override func mouseDown(with event: NSEvent) {
        hideTooltipImmediately()
        dragStartScreenPoint = NSEvent.mouseLocation
        panelStartOrigin = window?.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startMouse = dragStartScreenPoint,
              let startOrigin = panelStartOrigin,
              let panel = window as? ToolbarPanel else {
            return
        }
        let current = NSEvent.mouseLocation
        panel.setFrameOrigin(NSPoint(x: startOrigin.x + (current.x - startMouse.x), y: startOrigin.y + (current.y - startMouse.y)))
    }

    override func mouseUp(with event: NSEvent) {
        dragStartScreenPoint = nil
        panelStartOrigin = nil
        (window as? ToolbarPanel)?.persistCurrentOrigin()
    }
}

// MARK: - Hover Tooltip Panel

@MainActor
private protocol ToolbarHoverReporting: NSView {
    var onHoverChanged: ((Bool) -> Void)? { get set }
}

@MainActor
private final class ToolbarTooltipPanel: NSPanel {
    private let titleLabel = NSTextField(labelWithString: "")
    private let shortcutLabel = NSTextField(labelWithString: "")
    private let row = NSStackView()

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 26),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        self.isReleasedWhenClosed = false
        self.level = ReticleTheme.popoverWindowLevel
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.ignoresMouseEvents = true

        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = ReticleTheme.primaryInkNS
        titleLabel.lineBreakMode = .byClipping

        shortcutLabel.font = ReticleTheme.fontRegular(12)
        shortcutLabel.textColor = ToolbarTokens.shortcutInkNS
        shortcutLabel.lineBreakMode = .byClipping

        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 7
        row.addArrangedSubview(titleLabel)
        row.addArrangedSubview(shortcutLabel)
        row.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: container.topAnchor, constant: 5),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -5),
        ])

        self.contentView = ToolbarCapsuleSurfaceView(
            cornerRadius: ReticleTheme.radiusControl,
            scrimAlpha: 0.95,
            content: container
        )
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(title: String, shortcut: String?, anchorScreenRect: NSRect, screen: NSScreen?, animated: Bool) {
        titleLabel.stringValue = title
        if let shortcut, !shortcut.isEmpty {
            shortcutLabel.stringValue = shortcut
            shortcutLabel.isHidden = false
        } else {
            shortcutLabel.stringValue = ""
            shortcutLabel.isHidden = true
        }

        row.layoutSubtreeIfNeeded()
        let contentSize = row.fittingSize
        let size = NSSize(width: ceil(contentSize.width) + 20.0, height: ceil(contentSize.height) + 10.0)
        let visible = screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let rawX = anchorScreenRect.midX - size.width / 2.0
        let minX = visible.minX + 12.0
        let maxX = max(minX, visible.maxX - size.width - 12.0)
        let x = min(max(rawX, minX), maxX)

        var y = anchorScreenRect.maxY + 10.0
        var offsetY: CGFloat = -3.0
        if y + size.height + 8.0 > visible.maxY {
            y = anchorScreenRect.minY - size.height - 10.0
            offsetY = 3.0
        }

        let targetFrame = NSRect(origin: NSPoint(x: round(x), y: round(y)), size: size)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && !reduceMotion && !isVisible {
            var startFrame = targetFrame
            startFrame.origin.y += offsetY
            setFrame(startFrame, display: true)
            alphaValue = 0.0
            orderFrontRegardless()
            invalidateShadow()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)
                self.animator().alphaValue = 1.0
                self.animator().setFrame(targetFrame, display: true)
            }
        } else {
            alphaValue = 1.0
            setFrame(targetFrame, display: true)
            orderFrontRegardless()
            invalidateShadow()
        }
    }

    func hide() {
        orderOut(nil)
        alphaValue = 1.0
    }
}

// MARK: - Toolbar Buttons

@MainActor
private final class PassthroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, image.isTemplate, let tint = contentTintColor else {
            super.draw(dirtyRect)
            return
        }
        ReticleTheme.drawTemplate(image, tint: tint, in: bounds)
    }
}

extension ReticleTheme {
    @MainActor static func drawTemplate(_ image: NSImage, tint: NSColor, in bounds: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, image.size.width > 0, image.size.height > 0 else { return }
        let ratio = min(bounds.width / image.size.width, bounds.height / image.size.height)
        let target = NSRect(
            x: bounds.midX - image.size.width * ratio / 2,
            y: bounds.midY - image.size.height * ratio / 2,
            width: image.size.width * ratio,
            height: image.size.height * ratio
        )
        // Draw the template into the destination backing store at its actual scale.
        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        ctx.setBlendMode(.sourceIn)
        ctx.setFillColor(tint.cgColor)
        ctx.fill(bounds)
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }
}

@MainActor
private class ToolbarButton: NSButton, ToolbarHoverReporting {
    var onHoverChanged: ((Bool) -> Void)?

    private let showsOwnActiveCircle: Bool
    private let dangerOnHover: Bool
    private let circleFillView = RoundedFillView(cornerRadius: 9, fillColor: .clear)
    private var copyLabel: NSTextField?
    private var toolLabel: NSTextField?
    private var pressed = false
    private let buttonWidth: CGFloat
    let glyphView = PassthroughImageView()
    private var badgeView: ToolbarCountBadgeView?
    private var isActiveState = false
    private var isMutedState = false
    var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(
        icon: NSImage,
        iconBoxSize: CGFloat = ToolbarTokens.iconSize,
        showsOwnActiveCircle: Bool = false,
        dangerOnHover: Bool = false,
        showsCountBadge: Bool = false,
        showsWindowChevron: Bool = false,
        showsToolName: Bool = false
    ) {
        if showsToolName {
            self.buttonWidth = ToolbarTokens.toolWidth
        } else if showsCountBadge {
            self.buttonWidth = ToolbarTokens.copyWidth
        } else {
            self.buttonWidth = showsWindowChevron ? ToolbarTokens.windowWidth : ToolbarTokens.buttonSize
        }
        self.showsOwnActiveCircle = showsOwnActiveCircle
        self.dangerOnHover = dangerOnHover
        super.init(frame: .zero)

        self.title = ""
        self.image = nil
        self.isBordered = false
        self.bezelStyle = .regularSquare
        self.setButtonType(.momentaryChange)
        self.focusRingType = .exterior
        self.appearance = NSAppearance(named: .darkAqua)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor
        self.layer?.masksToBounds = false
        self.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: buttonWidth),
            heightAnchor.constraint(equalToConstant: ToolbarTokens.buttonSize),
        ])
        setContentHuggingPriority(.required, for: .horizontal)

        circleFillView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(circleFillView)
        NSLayoutConstraint.activate([
            circleFillView.topAnchor.constraint(equalTo: topAnchor),
            circleFillView.bottomAnchor.constraint(equalTo: bottomAnchor),
            circleFillView.leadingAnchor.constraint(equalTo: leadingAnchor),
            circleFillView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        glyphView.image = icon
        glyphView.imageScaling = .scaleProportionallyUpOrDown
        glyphView.imageAlignment = .alignCenter
        glyphView.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(glyphView)
        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            glyphView.widthAnchor.constraint(equalToConstant: iconBoxSize),
            glyphView.heightAnchor.constraint(equalToConstant: iconBoxSize),
        ])
        if showsToolName {
            let label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.textColor = ReticleTheme.obsidianNS
            row.addArrangedSubview(label)
            self.toolLabel = label
        }
        if showsWindowChevron || showsToolName, let icon = ReticleTheme.symbolImage("chevron.down", pointSize: 8, bold: true) {
            let arrow = PassthroughImageView()
            arrow.image = icon
            arrow.widthAnchor.constraint(equalToConstant: 9).isActive = true
            arrow.heightAnchor.constraint(equalToConstant: 10).isActive = true
            arrow.contentTintColor = showsToolName ? ReticleTheme.obsidianNS : ReticleTheme.secondaryInkNS
            row.addArrangedSubview(arrow)
        }
        if showsCountBadge {
            let label = NSTextField(labelWithString: "Copy")
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            row.addArrangedSubview(label)
            self.copyLabel = label
            let badge = ToolbarCountBadgeView()
            row.addArrangedSubview(badge)
            self.badgeView = badge
        }
        setAccessibilityChildren([])
        applyVisualState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: buttonWidth, height: ToolbarTokens.buttonSize)
    }

    override var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            if !isEnabled {
                isHovered = false
            }
            applyVisualState()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func draw(_ dirtyRect: NSRect) {
        // The entire row is one hit target. Its subviews draw the contents.
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyVisualState()
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyVisualState()
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        onHoverChanged?(false)
        guard isEnabled else { return }
        pressed = true
        applyVisualState()
        super.mouseDown(with: event)
        pressed = false
        applyVisualState()
    }

    func setToolName(_ name: String, icon: NSImage) {
        toolLabel?.stringValue = name
        setAccessibilityLabel("Change tool, \(name)")
        setIcon(icon)
    }

    func setIcon(_ icon: NSImage, tintable: Bool = true) {
        guard glyphView.image !== icon else { return }
        glyphView.image = icon
        if !tintable {
            glyphView.contentTintColor = nil
        } else {
            applyVisualState()
        }
    }

    func setActive(_ active: Bool) {
        guard active != isActiveState else { return }
        isActiveState = active
        setAccessibilitySelected(active)
        applyVisualState()
    }

    func setMuted(_ muted: Bool) {
        guard muted != isMutedState else { return }
        isMutedState = muted
        applyVisualState()
    }

    func setBadgeCount(_ count: Int, color: NSColor, animated: Bool) {
        badgeView?.update(count: count, color: color, animated: animated)
    }

    func playPop() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer else { return }
        let cx = bounds.midX
        let cy = bounds.midY
        var start = CATransform3DMakeTranslation(cx, cy, 0)
        start = CATransform3DScale(start, 0.88, 0.88, 1.0)
        start = CATransform3DTranslate(start, -cx, -cy, 0)
        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: start)
        anim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        anim.duration = 0.16
        anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)
        layer.add(anim, forKey: "copyPop")
    }

    func playWiggle() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer else { return }
        let anim = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        anim.values = [0.0, -0.14, 0.11, -0.05, 0.0]
        anim.keyTimes = [0.0, 0.25, 0.55, 0.80, 1.0]
        anim.duration = 0.22
        layer.add(anim, forKey: "clearWiggle")
    }

    func applyVisualState() {
        let shouldTint = glyphView.image?.isTemplate ?? true
        if toolLabel != nil {
            glyphView.contentTintColor = ReticleTheme.obsidianNS
            circleFillView.fillColor = pressed ? ReticleTheme.secondaryInkNS : ReticleTheme.pearlNS
        } else if let copyLabel {
            copyLabel.textColor = isMutedState ? ToolbarTokens.iconMutedNS : ReticleTheme.pearlNS
            glyphView.contentTintColor = copyLabel.textColor
            circleFillView.fillColor = .white.withAlphaComponent(pressed ? 0.22 : isHovered ? 0.17 : isMutedState ? 0.04 : 0.095)
        } else if !isEnabled {
            circleFillView.fillColor = .clear
            if shouldTint { glyphView.contentTintColor = ToolbarTokens.iconDisabledNS }
        } else if pressed {
            circleFillView.fillColor = dangerOnHover ? ToolbarTokens.dangerHoverCircleNS : ToolbarTokens.activeCircleHoverNS
        } else if showsOwnActiveCircle && isActiveState {
            circleFillView.fillColor = isHovered ? ToolbarTokens.activeCircleHoverNS : ToolbarTokens.activeCircleNS
            if shouldTint { glyphView.contentTintColor = ToolbarTokens.iconActiveNS }
        } else if !showsOwnActiveCircle && isActiveState {
            circleFillView.fillColor = .clear
            if shouldTint { glyphView.contentTintColor = ReticleTheme.obsidianNS }
        } else if isHovered {
            circleFillView.fillColor = dangerOnHover ? ToolbarTokens.dangerHoverCircleNS : ToolbarTokens.hoverCircleNS
            if shouldTint {
                glyphView.contentTintColor = dangerOnHover ? ReticleTheme.dangerNS : ToolbarTokens.iconActiveNS
            }
        } else {
            circleFillView.fillColor = .clear
            if shouldTint {
                glyphView.contentTintColor = isMutedState ? ToolbarTokens.iconMutedNS : ToolbarTokens.iconRestingNS
            }
        }
    }
}

@MainActor
private final class ToolbarWindowMenuButton: ToolbarButton {
    var onPopulateWindows: (() -> [FrontmostWindowInfo])?
    var onSelectWindow: ((FrontmostWindowInfo) -> Void)?
    var currentSelectionProvider: (() -> (pid: Int32?, windowID: UInt32?))?

    private var menuWindows: [FrontmostWindowInfo] = []

    init() {
        super.init(icon: ToolbarIconArt.windowFallback, iconBoxSize: 22, showsOwnActiveCircle: true, showsWindowChevron: true)
        self.glyphView.imageScaling = .scaleProportionallyUpOrDown
        self.target = self
        self.action = #selector(openWindowMenu)
    }

    func updateIcon(_ appIcon: NSImage?) {
        if let appIcon {
            setIcon(appIcon, tintable: false)
        } else {
            setIcon(ToolbarIconArt.windowFallback, tintable: true)
        }
    }

    func makeWindowMenu() -> NSMenu {
        menuWindows = onPopulateWindows?() ?? []
        let current = currentSelectionProvider?() ?? (nil, nil)

        let menu = NSMenu()
        menu.appearance = NSAppearance(named: .darkAqua)

        if menuWindows.isEmpty {
            let emptyItem = NSMenuItem(title: "No open windows", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for (idx, win) in menuWindows.enumerated() {
                let item = NSMenuItem(title: Self.menuTitle(for: win), action: #selector(pickWindow(_:)), keyEquivalent: "")
                item.target = self
                item.tag = idx
                item.image = Self.resizedAppIcon(forPID: win.pid)
                let isCurrent = (win.pid == current.0) && (current.1 == nil || win.windowID == current.1)
                item.state = isCurrent ? .on : .off
                menu.addItem(item)
            }
        }

        return menu
    }

    @objc private func openWindowMenu() {
        let menu = makeWindowMenu()
        let origin = NSPoint(x: 0, y: bounds.height + 8)
        setActive(true)
        ReticleTheme.popupMenuDepth += 1
        defer {
            ReticleTheme.popupMenuDepth = max(0, ReticleTheme.popupMenuDepth - 1)
            setActive(false)
        }
        menu.popUp(positioning: nil, at: origin, in: self)
    }

    @objc private func pickWindow(_ sender: NSMenuItem) {
        guard sender.tag >= 0 && sender.tag < menuWindows.count else { return }
        onSelectWindow?(menuWindows[sender.tag])
    }

    private static func menuTitle(for win: FrontmostWindowInfo) -> String {
        let app = win.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawWin = win.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let full = (!rawWin.isEmpty && rawWin.caseInsensitiveCompare(app) != .orderedSame) ? "\(app): \(rawWin)" : app
        return full.count > 42 ? String(full.prefix(39)) + "..." : full
    }

    private static func resizedAppIcon(forPID pid: Int32) -> NSImage? {
        let source = NSRunningApplication(processIdentifier: pid)?.icon ?? ToolbarIconArt.windowFallback
        let targetSize = NSSize(width: 16, height: 16)
        let resized = NSImage(size: targetSize, flipped: false) { rect in
            source.draw(in: rect)
            return true
        }
        resized.isTemplate = source.isTemplate
        return resized
    }
}

@MainActor
private final class ToolbarSettingsMenuButton: ToolbarButton {
    var onWillOpenMenu: (() -> Void)?
    var onBuildActions: ((NSMenu) -> Void)?
    var onSelectVerbosity: ((OutputVerbosity) -> Void)?
    var onSelectMarkerColor: ((MarkerColor) -> Void)?
    var onToggleClearAfterCopy: (() -> Void)?
    var onToggleClickMarkerToDelete: (() -> Void)?
    var onToggleSingleKeyShortcuts: (() -> Void)?
    var onOpenPermissions: (() -> Void)?

    private var currentVerbosity: OutputVerbosity = .standard
    private var currentMarkerColor: MarkerColor = .blue
    private var clearAfterCopy = false
    private var clickMarkerToDelete = false
    private var singleKeyShortcutsEnabled = true

    init() {
        super.init(icon: ToolbarIconArt.gear, showsOwnActiveCircle: true)
        self.target = self
        self.action = #selector(openMenu)
    }

    func update(
        verbosity: OutputVerbosity,
        markerColor: MarkerColor,
        clearAfterCopy: Bool,
        clickMarkerToDelete: Bool,
        singleKeyShortcutsEnabled: Bool
    ) {
        self.currentVerbosity = verbosity
        self.currentMarkerColor = markerColor
        self.clearAfterCopy = clearAfterCopy
        self.clickMarkerToDelete = clickMarkerToDelete
        self.singleKeyShortcutsEnabled = singleKeyShortcutsEnabled
    }

    @objc private func openMenu() {
        onWillOpenMenu?()
        let menu = NSMenu()
        menu.appearance = NSAppearance(named: .darkAqua)

        menu.autoenablesItems = false
        onBuildActions?(menu)
        let header = NSMenuItem(title: "Output Detail", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        for (idx, level) in OutputVerbosity.allCases.enumerated() {
            let item = NSMenuItem(
                title: level.rawValue.capitalized,
                action: #selector(pickVerbosity(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = idx
            item.state = (level == currentVerbosity) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let colorHeader = NSMenuItem(title: "Marker Color", action: nil, keyEquivalent: "")
        colorHeader.isEnabled = false
        menu.addItem(colorHeader)

        for (idx, color) in MarkerColor.allCases.enumerated() {
            let item = NSMenuItem(
                title: color.displayName,
                action: #selector(pickMarkerColor(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = idx
            item.image = ToolbarIconArt.swatchImage(for: color)
            item.state = (color == currentMarkerColor) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let clearItem = NSMenuItem(title: "Clear After Copy", action: #selector(toggleClearAfterCopy), keyEquivalent: "")
        clearItem.target = self
        clearItem.state = clearAfterCopy ? .on : .off
        menu.addItem(clearItem)

        let clickDeleteItem = NSMenuItem(title: "Click Marker to Delete", action: #selector(toggleClickMarkerToDelete), keyEquivalent: "")
        clickDeleteItem.target = self
        clickDeleteItem.state = clickMarkerToDelete ? .on : .off
        menu.addItem(clickDeleteItem)

        let shortcutsItem = NSMenuItem(title: "Single-Key Shortcuts", action: #selector(toggleSingleKeyShortcuts), keyEquivalent: "")
        shortcutsItem.target = self
        shortcutsItem.state = singleKeyShortcutsEnabled ? .on : .off
        menu.addItem(shortcutsItem)

        menu.addItem(.separator())

        let permItem = NSMenuItem(
            title: OnboardingWindowController.permissionsMenuTitle,
            action: #selector(triggerPermissions),
            keyEquivalent: ""
        )
        permItem.target = self
        permItem.image = ReticleTheme.symbolImage("hand.raised", pointSize: 13, bold: false)
        menu.addItem(permItem)

        let origin = NSPoint(x: 0, y: bounds.height + 8)
        setActive(true)
        ReticleTheme.popupMenuDepth += 1
        defer {
            ReticleTheme.popupMenuDepth = max(0, ReticleTheme.popupMenuDepth - 1)
            setActive(false)
        }
        menu.popUp(positioning: nil, at: origin, in: self)
    }

    @objc private func pickVerbosity(_ sender: NSMenuItem) {
        guard sender.tag >= 0 && sender.tag < OutputVerbosity.allCases.count else { return }
        let selected = OutputVerbosity.allCases[sender.tag]
        currentVerbosity = selected
        onSelectVerbosity?(selected)
    }

    @objc private func pickMarkerColor(_ sender: NSMenuItem) {
        guard sender.tag >= 0 && sender.tag < MarkerColor.allCases.count else { return }
        let selected = MarkerColor.allCases[sender.tag]
        currentMarkerColor = selected
        onSelectMarkerColor?(selected)
    }

    @objc private func toggleClearAfterCopy() {
        onToggleClearAfterCopy?()
    }

    @objc private func toggleClickMarkerToDelete() {
        onToggleClickMarkerToDelete?()
    }

    @objc private func toggleSingleKeyShortcuts() {
        onToggleSingleKeyShortcuts?()
    }

    @objc private func triggerPermissions() {
        onOpenPermissions?()
    }
}
