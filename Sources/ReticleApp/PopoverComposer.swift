import AppKit
import CoreGraphics
import CoreText
import Foundation
import QuartzCore
import ReticleCore
import ReticleInspect

enum PopoverPlacementSide {
    case right
    case left
    case below
    case above
}

/// The editor is already at its hit-test position on the first frame.
/// Only its backing layer travels the last few points from the selection.
struct ComposerMotion {
    let side: PopoverPlacementSide
    let closing: Bool
    var duration: TimeInterval { closing ? 0.10 : 0.12 }

    func sample(at time: TimeInterval) -> (offset: CGPoint, opacity: CGFloat) {
        let t = min(1, max(0, time / duration))
        let distance = closing ? 4 * t * t : 5 * pow(1 - t, 3)
        let offset: CGPoint
        switch side {
        case .right: offset = CGPoint(x: -distance, y: 0)
        case .left: offset = CGPoint(x: distance, y: 0)
        case .below: offset = CGPoint(x: 0, y: distance)
        case .above: offset = CGPoint(x: 0, y: -distance)
        }
        return (offset, closing ? 1 - t * t : 1 - 0.30 * pow(1 - t, 3))
    }

    var animation: CAAnimationGroup {
        let samples = (0...6).map { sample(at: duration * Double($0) / 6) }
        let transform = CAKeyframeAnimation(keyPath: "transform")
        transform.values = samples.map { NSValue(caTransform3D: CATransform3DMakeTranslation($0.offset.x, $0.offset.y, 0)) }
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = samples.map { $0.opacity }
        transform.duration = duration
        opacity.duration = duration
        let group = CAAnimationGroup()
        group.animations = [transform, opacity]
        group.duration = duration
        group.isRemovedOnCompletion = !closing
        group.fillMode = .forwards
        return group
    }
}

private enum ComposerTokens {
    static let width: CGFloat = 302
    static let cornerRadius: CGFloat = 15
    static let padding: CGFloat = 13
    static let minEditorHeight: CGFloat = 52
    static let maxEditorHeight: CGFloat = 116.0
    static let scrimNS = NSColor(srgbRed: 20.0 / 255.0, green: 20.0 / 255.0, blue: 23.0 / 255.0, alpha: 0.96)
    static let placeholderInkNS = NSColor.white.withAlphaComponent(0.64)
    static let hintInkNS = NSColor(srgbRed: 0.68, green: 0.69, blue: 0.72, alpha: 1)
    static let mutedButtonNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.10)
    static let hoverCircleNS = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.085)
    static let dangerHoverCircleNS = ReticleTheme.dangerNS.withAlphaComponent(0.16)
}

@MainActor
public final class PopoverComposerPanel: NSPanel {
    private static let defaultWidth: CGFloat = ComposerTokens.width

    private weak var coordinator: OverlayCoordinator?
    private let composerView: PopoverComposerView
    private let surfaceContainer: ComposerSurfaceView
    private var lastAnchorCG: RectF?
    private var closing = false
    private var side = PopoverPlacementSide.right
    private var presentationID: UInt = 0
    var isPresented: Bool { isVisible && !closing }
    var hasUnsubmittedInput: Bool { composerView.hasUnsubmittedInput }

    public var onClosed: (() -> Void)?

    public var currentAnnotationID: String? {
        composerView.currentAnnotation?.id
    }

    public init(coordinator: OverlayCoordinator) {
        self.coordinator = coordinator
        let initialSize = NSSize(width: Self.defaultWidth, height: 132)
        self.composerView = PopoverComposerView(
            frame: NSRect(origin: .zero, size: initialSize),
            coordinator: coordinator
        )
        self.surfaceContainer = ComposerSurfaceView(
            cornerRadius: ComposerTokens.cornerRadius,
            content: composerView
        )

        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isReleasedWhenClosed = false
        self.level = ReticleTheme.popoverWindowLevel
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.contentView = surfaceContainer
        self.setAccessibilityLabel("Pin editor")
        self.appearance = NSAppearance(named: .darkAqua)

        self.composerView.onPreferredHeightChanged = { [weak self] in
            self?.resizeToFitContent()
        }
    }

    public override var canBecomeKey: Bool {
        !closing
    }

    public override var canBecomeMain: Bool {
        false
    }

    public static func defaultDraftComment(for draft: AnnotationDraft) -> String {
        TargetPipeline.defaultRearrangeComment(
            bounds: draft.bounds,
            proposedBounds: draft.proposedBounds,
            targetCount: draft.targets.count,
            layoutIntent: draft.layoutIntent
        )
    }

    public func showDraft(_ draft: AnnotationDraft, pinNumber: Int, anchorCG: RectF) {
        lastAnchorCG = anchorCG
        composerView.configureForDraft(
            draft,
            pinNumber: pinNumber,
            markerColor: coordinator?.markerColor ?? .blue
        ) { [weak self] in
            self?.closeComposer()
        }
        presentAnchored(aroundCG: anchorCG)
    }

    public func updateDisplayedDraftMetadata(_ draft: AnnotationDraft) {
        guard isPresented else { return }
        composerView.refreshDraftMetadata(draft)
        resizeToFitContent()
    }

    public func showAnnotation(_ annotation: Annotation, anchorCG: RectF) {
        lastAnchorCG = anchorCG
        composerView.configureForExisting(
            annotation,
            markerColor: coordinator?.markerColor ?? .blue
        ) { [weak self] in
            self?.closeComposer()
        }
        presentAnchored(aroundCG: anchorCG)
    }

    public func updateDisplayedAnnotation(_ annotation: Annotation) {
        guard annotation.id == currentAnnotationID else { return }
        composerView.refreshExisting(annotation, markerColor: coordinator?.markerColor ?? .blue)
        resizeToFitContent()
    }

    public func playEmptyShake() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let layer = surfaceContainer.layer else {
            return
        }
        let anim = CAKeyframeAnimation(keyPath: "transform.translation.x")
        anim.values = [0.0, -5.0, 5.0, -3.5, 2.5, -1.0, 0.0]
        anim.keyTimes = [0.0, 0.16, 0.34, 0.52, 0.70, 0.86, 1.0]
        anim.duration = 0.22
        layer.add(anim, forKey: "emptyShake")
    }

    public func closeComposer() {
        guard isPresented else { return }
        closing = true
        ignoresMouseEvents = true
        makeFirstResponder(nil)
        lastAnchorCG = nil
        surfaceContainer.layer?.removeAnimation(forKey: "presentComposer")
        surfaceContainer.layer?.removeAnimation(forKey: "emptyShake")
        if onClosed != nil, let layer = surfaceContainer.layer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let id = presentationID
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    guard let self, self.closing, self.presentationID == id else { return }
                    self.finishClosing()
                }
            }
            layer.add(ComposerMotion(side: side, closing: true).animation, forKey: "dismissComposer")
            CATransaction.commit()
        } else {
            finishClosing()
        }
        // Saving, focus transfer and hit testing never wait on the animation.
        onClosed?()
    }

    private func finishClosing() {
        orderOut(nil)
        surfaceContainer.layer?.removeAnimation(forKey: "dismissComposer")
        closing = false
        ignoresMouseEvents = false
    }

    /// Renders an offscreen `@2x` PNG preview comparing draft (with quote) and edit states over light and dark backdrops.
    public static func renderPreviewPNG(to outputPath: String) -> Bool {
        let surface = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Arc",
            displayScale: 2.0
        )
        let lengthy = CommandLine.arguments.contains("--long-target")
        let typed = lengthy || CommandLine.arguments.contains("--typed-draft")
        let draftTarget = typed ? TargetElementMeta(
            role: "AXButton",
            title: lengthy ? "Set the default shipping address for your next delivery to Montréal, Québec" : "Primary",
            screenRect: RectF(x: 120, y: 120, width: 76, height: 32)
        ) : TargetElementMeta(
            role: "AXHeading",
            cssSelector: "div.hero > h1",
            screenRect: RectF(x: 120, y: 120, width: 420, height: 48)
        )
        let draft = AnnotationDraft(
            kind: typed ? .element : .textSelection,
            bounds: draftTarget.screenRect,
            targets: [draftTarget],
            quotedText: typed ? nil : "make every software shipped secure",
            surface: surface
        )
        let editTarget = TargetElementMeta(
            role: "AXImage",
            identifier: "proofCanvas",
            cssSelector: lengthy ? "#main > section.catalogue > div.product-grid > button[data-action=apply-changes]" : "#proofCanvas",
            screenRect: RectF(x: 200, y: 280, width: 640, height: 320)
        )
        let existing = Annotation(
            id: "ann_preview_2",
            pinNumber: 2,
            sessionId: "ses_preview",
            kind: .element,
            status: .pending,
            comment: "Tighten caption padding to 12pt and match top header contrast.",
            bounds: editTarget.screenRect,
            targets: [editTarget]
        )

        let draftView = PopoverComposerView(frame: NSRect(x: 0, y: 0, width: defaultWidth, height: 150), coordinator: nil)
        draftView.configureForDraft(
            draft,
            pinNumber: 1,
            markerColor: .blue,
            initialText: typed ? "Match the button height to the field beside it." : nil
        ) {}
        draftView.layoutSubtreeIfNeeded()
        let draftSize = NSSize(width: defaultWidth, height: draftView.preferredHeight())
        draftView.frame = NSRect(origin: .zero, size: draftSize)
        let draftCard = ComposerSurfaceView(cornerRadius: ComposerTokens.cornerRadius, content: draftView)

        let editView = PopoverComposerView(frame: NSRect(x: 0, y: 0, width: defaultWidth, height: 150), coordinator: nil)
        editView.configureForExisting(existing, markerColor: .blue) {}
        editView.layoutSubtreeIfNeeded()
        let editSize = NSSize(width: defaultWidth, height: editView.preferredHeight())
        editView.frame = NSRect(origin: .zero, size: editSize)
        let editCard = ComposerSurfaceView(cornerRadius: ComposerTokens.cornerRadius, content: editView)

        let rowH = max(draftSize.height, editSize.height) + 48.0
        let canvasSize = NSSize(width: defaultWidth * 2.0 + 72.0, height: rowH)
        let draftFrame = NSRect(
            x: 24.0,
            y: round((rowH - draftSize.height) / 2.0),
            width: draftSize.width,
            height: draftSize.height
        )
        let editFrame = NSRect(
            x: 48.0 + defaultWidth,
            y: round((rowH - editSize.height) / 2.0),
            width: editSize.width,
            height: editSize.height
        )
        draftCard.frame = draftFrame
        editCard.frame = editFrame

        let canvas = ComposerPreviewCanvasView(
            frame: NSRect(origin: .zero, size: canvasSize),
            cardFrames: [draftFrame, editFrame],
            cornerRadius: ComposerTokens.cornerRadius
        )
        canvas.addSubview(draftCard)
        canvas.addSubview(editCard)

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
        window.layoutIfNeeded()
        draftView.focusEditor(in: window)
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

    private func resizeToFitContent() {
        guard isPresented else { return }
        composerView.layoutSubtreeIfNeeded()
        let desiredHeight = composerView.preferredHeight()
        var current = frame
        let delta = desiredHeight - current.size.height
        guard abs(delta) > 0.5 else { return }
        let visible = screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if side != .above { current.origin.y = max(visible.minY + 12.0, current.origin.y - delta) }
        current.size.height = desiredHeight
        if current.maxY > visible.maxY - 12.0 {
            current.origin.y = visible.maxY - 12.0 - desiredHeight
        }
        setFrame(current, display: true)
        invalidateShadow()
    }

    private func presentAnchored(aroundCG anchorCG: RectF) {
        presentationID &+= 1
        closing = false
        ignoresMouseEvents = false
        surfaceContainer.layer?.removeAnimation(forKey: "dismissComposer")
        composerView.layoutSubtreeIfNeeded()
        let desiredHeight = composerView.preferredHeight()
        let size = NSSize(width: Self.defaultWidth, height: desiredHeight)

        let anchorAppKit = AXInspector.cgToAppKit(rect: anchorCG)
        let screenFrame = screenContaining(rect: anchorAppKit)?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let placement = clampedOrigin(around: anchorAppKit, size: size, inside: screenFrame)
        side = placement.side
        setFrame(NSRect(origin: placement.origin, size: size), display: true)
        composerView.layoutSubtreeIfNeeded()
        invalidateShadow()

        // Make the insertion point and the text legible on the first frame.
        alphaValue = 1
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        composerView.focusEditor(in: self)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = surfaceContainer.layer {
            layer.add(ComposerMotion(side: side, closing: false).animation, forKey: "presentComposer")
        }
    }

    private func screenContaining(rect: NSRect) -> NSScreen? {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main
    }

    func clampedOrigin(
        around anchor: NSRect,
        size: NSSize,
        inside bounds: NSRect
    ) -> (origin: NSPoint, side: PopoverPlacementSide) {
        let gap: CGFloat = 10
        let pad: CGFloat = 12

        var x = anchor.maxX + gap
        var y = anchor.maxY - size.height
        var side: PopoverPlacementSide = .right

        // Keep the whole row visible for comparisons between neighboring controls.
        if anchor.height <= 96, anchor.minY - gap - size.height >= bounds.minY + pad {
            x = anchor.midX - size.width / 2
            y = anchor.minY - gap - size.height
            side = .below
        } else if x + size.width + pad > bounds.maxX {
            let leftCandidate = anchor.minX - size.width - gap
            if leftCandidate >= bounds.minX + pad {
                x = leftCandidate
                side = .left
            } else {
                x = anchor.midX - size.width / 2.0
                y = anchor.minY - size.height - gap
                side = .below
                if y < bounds.minY + pad {
                    // Leave space for the pin above the selected rectangle.
                    y = anchor.maxY + gap + 28
                    side = .above
                }
            }
        }

        let minX = bounds.minX + pad
        let maxX = max(minX, bounds.maxX - size.width - pad)
        let minY = bounds.minY + pad
        let maxY = max(minY, bounds.maxY - size.height - pad)

        return (
            NSPoint(x: min(max(x, minX), maxX), y: min(max(y, minY), maxY)),
            side
        )
    }
}

// MARK: - Single-Surface Obsidian Card

@MainActor
private final class ComposerSurfaceView: NSView {
    private let cornerRadius: CGFloat

    init(cornerRadius: CGFloat, content: NSView) {
        self.cornerRadius = cornerRadius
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

        let scrim = NSView()
        scrim.wantsLayer = true
        scrim.layer?.backgroundColor = ComposerTokens.scrimNS.cgColor
        scrim.layer?.cornerRadius = cornerRadius
        scrim.layer?.cornerCurve = .continuous
        scrim.layer?.masksToBounds = true
        scrim.translatesAutoresizingMaskIntoConstraints = false

        let rim = SpecularRimView(cornerRadius: cornerRadius)
        rim.translatesAutoresizingMaskIntoConstraints = false

        content.translatesAutoresizingMaskIntoConstraints = false

        addSubview(effectView)
        addSubview(scrim)
        addSubview(content)
        addSubview(rim)

        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),

            scrim.topAnchor.constraint(equalTo: topAnchor),
            scrim.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrim.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: trailingAnchor),

            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),

            rim.topAnchor.constraint(equalTo: topAnchor),
            rim.bottomAnchor.constraint(equalTo: bottomAnchor),
            rim.leadingAnchor.constraint(equalTo: leadingAnchor),
            rim.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
private final class ComposerPreviewCanvasView: NSView {
    private let cardFrames: [NSRect]
    private let cornerRadius: CGFloat

    init(frame: NSRect, cardFrames: [NSRect], cornerRadius: CGFloat) {
        self.cardFrames = cardFrames
        self.cornerRadius = cornerRadius
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let halfW = bounds.width / 2.0
        ctx.setFillColor(NSColor(srgbRed: 243.0 / 255.0, green: 244.0 / 255.0, blue: 247.0 / 255.0, alpha: 1.0).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: halfW, height: bounds.height))
        ctx.setFillColor(NSColor(srgbRed: 14.0 / 255.0, green: 15.0 / 255.0, blue: 19.0 / 255.0, alpha: 1.0).cgColor)
        ctx.fill(CGRect(x: halfW, y: 0, width: bounds.width - halfW, height: bounds.height))

        for (idx, rect) in cardFrames.enumerated() {
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -6),
                blur: 18.0,
                color: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: idx == 0 ? 0.24 : 0.52).cgColor
            )
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil))
            ctx.setFillColor(ComposerTokens.scrimNS.cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }
    }
}

// MARK: - High-Contrast Pin Badge

@MainActor
private final class PinNumberBadgeView: NSView {
    private var label: String = "1"
    private var widthConstraint: NSLayoutConstraint?
    private var status: AnnotationStatus = .pending
    private var markerColor: MarkerColor = .blue

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        translatesAutoresizingMaskIntoConstraints = false
        let width = widthAnchor.constraint(equalToConstant: 20)
        widthConstraint = width
        NSLayoutConstraint.activate([width, heightAnchor.constraint(equalToConstant: 20)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(pinNumber: Int, status: AnnotationStatus, markerColor: MarkerColor) {
        self.status = status
        self.markerColor = markerColor
        self.label = (status == .resolved) ? "✓" : "\(pinNumber)"
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Pin \(pinNumber), \(status.rawValue)")
        widthConstraint?.constant = 20 + CGFloat(max(0, label.count - 2)) * 6
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, bounds.width > 0 else { return }
        let bgColor: CGColor
        let ringColor: CGColor
        let fgColor: CGColor

        switch status {
        case .pending:
            bgColor = ReticleTheme.textHighlightNS(for: markerColor, alpha: 0.23).cgColor
            ringColor = ReticleTheme.strokeNS(for: markerColor, alpha: 0.76).cgColor
            fgColor = ReticleTheme.pearlBrightCG
        case .acknowledged:
            bgColor = ReticleTheme.surfaceHoverNS.cgColor
            ringColor = ReticleTheme.strokeNS(for: markerColor).cgColor
            fgColor = ReticleTheme.pearlBrightCG
        case .resolved:
            bgColor = ReticleTheme.resolvedBgCG
            ringColor = ReticleTheme.resolvedRingCG
            fgColor = ReticleTheme.pearlBrightCG
        case .dismissed:
            bgColor = ReticleTheme.dismissedBgCG
            ringColor = ReticleTheme.hairlineCG
            fgColor = ReticleTheme.secondaryInkCG
        }

        let insetRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        ctx.saveGState()
        ctx.setFillColor(bgColor)
        let ring = insetRect.insetBy(dx: 0.625, dy: 0.625)
        ctx.addPath(CGPath(roundedRect: ring, cornerWidth: ring.height / 2, cornerHeight: ring.height / 2, transform: nil))
        ctx.setStrokeColor(ringColor)
        ctx.setLineWidth(1.25)
        ctx.drawPath(using: .fillStroke)

        let fontSize: CGFloat = label.count >= 2 ? 9.5 : 11.0
        let attrs: [NSAttributedString.Key: Any] = [
            .font: ReticleTheme.tabularDigits(fontSize, bold: true),
            .foregroundColor: fgColor,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): false,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: bounds.midX - glyphBounds.midX, y: bounds.midY - glyphBounds.midY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

// MARK: - Composer View

@MainActor
final class PopoverComposerView: NSView {
    private weak var coordinator: OverlayCoordinator?
    private var draft: AnnotationDraft?
    private(set) var currentAnnotation: Annotation?
    private var isReplyMode: Bool = false
    private var editorHasChanges = false
    var hasUnsubmittedInput: Bool { editorHasChanges || commentTextView.hasMarkedText() }
    private var isSubmittingReply = false
    private var markerColor: MarkerColor = .blue
    private var onClose: (() -> Void)?
    var onPreferredHeightChanged: (() -> Void)?

    private let rootStack = NSStackView()
    private let pinBadge = PinNumberBadgeView(frame: .zero)
    private let headerTitleLabel = NSTextField(labelWithString: "")
    private let copyCropButton = ComposerIconButton(symbolName: "doc.on.doc", size: 24)
    private let deleteButton = ComposerIconButton(symbolName: "trash", size: 24, dangerOnHover: true)
    private let cancelButton = ComposerIconButton(symbolName: "xmark", size: 24)

    private let quotedContainer = NSView()
    private let quotedLabel = NSTextField(wrappingLabelWithString: "")
    private let quoteRule = NSView()

    private let threadScrollView = NSScrollView()
    private let threadStack = NSStackView()
    private var threadHeightConstraint: NSLayoutConstraint?

    private let editorShell = NSView()
    private let editorScrollView = NSScrollView()
    private let commentTextView = ComposerTextView()
    private var editorHeightConstraint: NSLayoutConstraint?

    private let hintLabel = NSTextField(labelWithString: "⇧↩  New line")
    private let primarySubmitButton = SubmitButton()

    private let contentWidth: CGFloat = ComposerTokens.width - ComposerTokens.padding * 2.0

    init(frame frameRect: NSRect = .zero, coordinator: OverlayCoordinator?) {
        self.coordinator = coordinator
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        buildUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildUI() {
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: ComposerTokens.padding),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -ComposerTokens.padding),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ComposerTokens.padding),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ComposerTokens.padding),
        ])

        // 1. Compact Header Row
        headerTitleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        headerTitleLabel.maximumNumberOfLines = 1
        headerTitleLabel.cell?.usesSingleLineMode = true
        headerTitleLabel.textColor = ReticleTheme.pearlNS.withAlphaComponent(0.88)
        headerTitleLabel.lineBreakMode = .byTruncatingMiddle
        headerTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        copyCropButton.target = self
        copyCropButton.action = #selector(copyCropPressed)
        copyCropButton.toolTip = "Copy pin image"
        copyCropButton.setAccessibilityLabel("Copy pin image")

        deleteButton.target = self
        deleteButton.action = #selector(deletePressed)
        deleteButton.toolTip = "Delete pin"
        deleteButton.setAccessibilityLabel("Delete pin")

        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed)
        cancelButton.toolTip = "Close (Esc)"
        cancelButton.setAccessibilityLabel("Close editor")
        cancelButton.setAccessibilityHelp("Press Escape to close without saving.")

        let trailingActions = NSStackView(views: [copyCropButton, deleteButton, cancelButton])
        trailingActions.orientation = .horizontal
        trailingActions.alignment = .centerY
        trailingActions.spacing = 2

        let headerRow = NSStackView(views: [pinBadge, headerTitleLabel, NSView(), trailingActions])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 7
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // 2. Quoted text strip (shown only when quotedText is non-empty)
        quotedContainer.wantsLayer = true
        quotedContainer.layer?.cornerRadius = ReticleTheme.radiusMicro
        quotedContainer.layer?.cornerCurve = .continuous
        quotedContainer.translatesAutoresizingMaskIntoConstraints = false
        quotedContainer.isHidden = true

        quotedLabel.font = ReticleTheme.fontRegular(12)
        quotedLabel.textColor = ReticleTheme.primaryInkNS
        quotedLabel.maximumNumberOfLines = 2
        quotedLabel.lineBreakMode = .byTruncatingTail
        quotedLabel.preferredMaxLayoutWidth = contentWidth - 18.0
        quotedLabel.translatesAutoresizingMaskIntoConstraints = false

        quoteRule.wantsLayer = true
        quoteRule.layer?.cornerRadius = 1.5
        quoteRule.translatesAutoresizingMaskIntoConstraints = false
        quotedContainer.addSubview(quoteRule)
        quotedContainer.addSubview(quotedLabel)
        NSLayoutConstraint.activate([
            quoteRule.leadingAnchor.constraint(equalTo: quotedContainer.leadingAnchor),
            quoteRule.widthAnchor.constraint(equalToConstant: 3),
            quoteRule.topAnchor.constraint(equalTo: quotedContainer.topAnchor, constant: 2),
            quoteRule.bottomAnchor.constraint(equalTo: quotedContainer.bottomAnchor, constant: -2),
            quotedLabel.leadingAnchor.constraint(equalTo: quotedContainer.leadingAnchor, constant: 10),
            quotedLabel.trailingAnchor.constraint(equalTo: quotedContainer.trailingAnchor, constant: -9),
            quotedLabel.topAnchor.constraint(equalTo: quotedContainer.topAnchor, constant: 5),
            quotedLabel.bottomAnchor.constraint(equalTo: quotedContainer.bottomAnchor, constant: -5),
        ])

        // 3. Thread area (strictly hidden unless MCP agent messages exist)
        threadStack.orientation = .vertical
        threadStack.alignment = .leading
        threadStack.spacing = 6
        threadStack.translatesAutoresizingMaskIntoConstraints = false

        let threadClip = NSView()
        threadClip.translatesAutoresizingMaskIntoConstraints = false
        threadClip.addSubview(threadStack)
        NSLayoutConstraint.activate([
            threadStack.topAnchor.constraint(equalTo: threadClip.topAnchor),
            threadStack.leadingAnchor.constraint(equalTo: threadClip.leadingAnchor),
            threadStack.trailingAnchor.constraint(equalTo: threadClip.trailingAnchor),
            threadStack.bottomAnchor.constraint(equalTo: threadClip.bottomAnchor),
            threadClip.widthAnchor.constraint(equalToConstant: contentWidth),
        ])

        threadScrollView.documentView = threadClip
        threadScrollView.hasVerticalScroller = true
        threadScrollView.autohidesScrollers = true
        threadScrollView.drawsBackground = false
        threadScrollView.translatesAutoresizingMaskIntoConstraints = false
        let threadH = threadScrollView.heightAnchor.constraint(equalToConstant: 0)
        threadH.priority = .defaultHigh
        threadH.isActive = true
        self.threadHeightConstraint = threadH
        threadScrollView.isHidden = true

        // 4. Give the insertion point breathing room, including when a scrollbar is visible.
        commentTextView.frame = NSRect(x: 0, y: 0, width: contentWidth, height: ComposerTokens.minEditorHeight)
        commentTextView.minSize = NSSize(width: 0, height: ComposerTokens.minEditorHeight)
        commentTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        commentTextView.isVerticallyResizable = true
        commentTextView.isHorizontallyResizable = false
        commentTextView.autoresizingMask = [.width]
        commentTextView.textContainer?.lineFragmentPadding = 1
        commentTextView.textContainer?.containerSize = NSSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude)
        commentTextView.textContainer?.widthTracksTextView = true
        commentTextView.isEditable = true
        commentTextView.isSelectable = true
        commentTextView.allowsUndo = true
        commentTextView.usesAdaptiveColorMappingForDarkAppearance = false
        commentTextView.backgroundColor = .clear
        commentTextView.drawsBackground = false
        commentTextView.textColor = ReticleTheme.primaryInkNS
        commentTextView.insertionPointColor = ReticleTheme.pearlBrightNS
        commentTextView.font = ReticleTheme.fontRegular(14)
        commentTextView.isRichText = false
        commentTextView.isAutomaticQuoteSubstitutionEnabled = false
        commentTextView.isAutomaticDashSubstitutionEnabled = false
        commentTextView.textContainerInset = NSSize(width: 8, height: 7)
        commentTextView.placeholderText = "Add feedback…"
        commentTextView.typingAttributes = [
            .font: ReticleTheme.fontRegular(14),
            .foregroundColor: ReticleTheme.primaryInkNS,
        ]
        commentTextView.onSubmit = { [weak self] in self?.submitPressed() }
        commentTextView.onCancel = { [weak self] in self?.cancelPressed() }
        commentTextView.onTextChanged = { [weak self] in
            self?.editorHasChanges = true
            self?.updateSubmitState()
            self?.updateEditorHeight(notifyPanel: true)
        }

        editorShell.wantsLayer = true
        editorShell.layer?.cornerRadius = ReticleTheme.radiusControl
        editorShell.layer?.cornerCurve = .continuous
        editorShell.layer?.masksToBounds = true
        editorShell.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        editorShell.layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor
        editorShell.layer?.borderWidth = 1
        commentTextView.focusRingType = .none
        commentTextView.onFocusChanged = { [weak self] focused in
            guard let self else { return }
            let tint = ReticleTheme.strokeNS(for: self.markerColor, alpha: 0.85)
            self.editorShell.layer?.borderColor = (focused ? tint : NSColor.white.withAlphaComponent(0.11)).cgColor
        }
        editorShell.translatesAutoresizingMaskIntoConstraints = false
        editorShell.addSubview(editorScrollView)
        editorScrollView.documentView = commentTextView
        editorScrollView.hasVerticalScroller = true
        editorScrollView.autohidesScrollers = true
        editorScrollView.drawsBackground = false
        editorScrollView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            editorScrollView.leadingAnchor.constraint(equalTo: editorShell.leadingAnchor),
            editorScrollView.trailingAnchor.constraint(equalTo: editorShell.trailingAnchor),
            editorScrollView.topAnchor.constraint(equalTo: editorShell.topAnchor),
            editorScrollView.bottomAnchor.constraint(equalTo: editorShell.bottomAnchor),
        ])
        let edH = editorShell.heightAnchor.constraint(equalToConstant: ComposerTokens.minEditorHeight)
        edH.isActive = true
        self.editorHeightConstraint = edH

        // 5. Minimal footer bar
        hintLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        hintLabel.textColor = ComposerTokens.hintInkNS

        primarySubmitButton.target = self
        primarySubmitButton.action = #selector(submitPressed)
        commentTextView.nextKeyView = primarySubmitButton
        primarySubmitButton.nextKeyView = copyCropButton
        copyCropButton.nextKeyView = deleteButton
        deleteButton.nextKeyView = cancelButton
        cancelButton.nextKeyView = commentTextView

        let footer = NSStackView(views: [hintLabel, NSView(), primarySubmitButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.heightAnchor.constraint(equalToConstant: 28).isActive = true
        footer.translatesAutoresizingMaskIntoConstraints = false

        rootStack.addArrangedSubview(headerRow)
        rootStack.addArrangedSubview(quotedContainer)
        rootStack.addArrangedSubview(threadScrollView)
        rootStack.addArrangedSubview(editorShell)
        rootStack.addArrangedSubview(footer)

        for v in [headerRow, quotedContainer, threadScrollView, editorShell, footer] {
            v.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        }
        rootStack.setCustomSpacing(8, after: headerRow)
        rootStack.setCustomSpacing(10, after: editorShell)
    }

    override func layout() {
        super.layout()
        let cw = editorScrollView.contentSize.width
        // NSTextContainer tracks the text view width and subtracts its insets.
        if cw > 0 && abs(commentTextView.frame.size.width - cw) > 0.5 {
            commentTextView.frame.size.width = cw
        }
    }

    private func applyQuotedText(_ quoted: String?) {
        guard let quoted, !quoted.isEmpty else {
            quotedContainer.isHidden = true
            return
        }
        let isRedacted = quoted == ReticleConstants.redactedSecureFieldValue
        let tint = isRedacted ? ReticleTheme.tertiaryInkNS : ReticleTheme.textHighlightNS(for: markerColor)
        quotedLabel.stringValue = isRedacted ? quoted : "“\(quoted)”"
        quotedLabel.textColor = isRedacted ? ReticleTheme.secondaryInkNS : ReticleTheme.pearlNS
        quotedLabel.toolTip = isRedacted ? nil : quoted
        quotedContainer.layer?.backgroundColor = tint.withAlphaComponent(isRedacted ? 0.05 : 0.09).cgColor
        quoteRule.layer?.backgroundColor = tint.cgColor
        quotedContainer.isHidden = false
    }

    func configureForDraft(
        _ draft: AnnotationDraft,
        pinNumber: Int,
        markerColor: MarkerColor,
        initialText: String? = nil,
        onClose: @escaping () -> Void
    ) {
        self.draft = draft
        self.currentAnnotation = nil
        self.isReplyMode = false
        self.markerColor = markerColor
        self.onClose = onClose

        pinBadge.configure(pinNumber: pinNumber, status: .pending, markerColor: markerColor)
        headerTitleLabel.stringValue = compactTargetLabel(
            targets: draft.targets,
            bounds: draft.bounds,
            proposedBounds: draft.proposedBounds,
            kind: draft.kind,
            layoutIntent: draft.layoutIntent
        )
        headerTitleLabel.toolTip = headerTitleLabel.stringValue
        applyQuotedText(draft.quotedText)

        copyCropButton.isHidden = true
        deleteButton.isHidden = true
        threadScrollView.isHidden = true

        let prefill = initialText ?? PopoverComposerPanel.defaultDraftComment(for: draft)
        commentTextView.placeholderText = draft.layoutIntent == .rearrange
            ? "Describe this move…"
            : (draft.layoutIntent == .placement ? "What should go here…" : "Add feedback…")
        configureEditor(action: "Add pin", text: prefill)
    }

    private func configureEditor(action: String, text: String?) {
        if let text {
            commentTextView.breakUndoCoalescing()
            commentTextView.undoManager?.removeAllActions()
            commentTextView.string = text
            commentTextView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            commentTextView.typingAttributes = [
                .font: ReticleTheme.fontRegular(14),
                .foregroundColor: ReticleTheme.primaryInkNS,
            ]
            editorHasChanges = false
        }
        commentTextView.setAccessibilityLabel(isReplyMode ? "Reply" : "Feedback")
        let result = isReplyMode ? "reply" : (draft != nil ? "add a pin" : "update this pin")
        commentTextView.setAccessibilityHelp("Return to \(result). Shift Return for a new line.")
        primarySubmitButton.configure(action: action, accent: ReticleTheme.toolbarBadgeNS(for: markerColor))
        updateSubmitState()
        updateEditorHeight(notifyPanel: false)
        commentTextView.needsDisplay = true
    }

    func refreshDraftMetadata(_ draft: AnnotationDraft) {
        guard self.draft != nil else { return }
        self.draft = draft
        headerTitleLabel.stringValue = compactTargetLabel(
            targets: draft.targets,
            bounds: draft.bounds,
            proposedBounds: draft.proposedBounds,
            kind: draft.kind,
            layoutIntent: draft.layoutIntent
        )
        headerTitleLabel.toolTip = headerTitleLabel.stringValue
        applyQuotedText(draft.quotedText)
    }

    func configureForExisting(
        _ annotation: Annotation,
        markerColor: MarkerColor,
        onClose: @escaping () -> Void
    ) {
        self.draft = nil
        self.currentAnnotation = nil
        self.markerColor = markerColor
        self.onClose = onClose

        copyCropButton.isHidden = false
        deleteButton.isHidden = false
        refreshExisting(annotation, markerColor: markerColor)
    }

    func refreshExisting(_ annotation: Annotation, markerColor: MarkerColor) {
        // A store refresh for the same pin may arrive in the middle of an edit or an IME session.
        let preserveInput = currentAnnotation?.id == annotation.id && !isSubmittingReply && hasUnsubmittedInput
        self.currentAnnotation = annotation
        self.markerColor = markerColor
        if !preserveInput {
            isReplyMode = annotation.thread.last?.needsClarification == true
        }

        pinBadge.configure(pinNumber: annotation.pinNumber, status: annotation.status, markerColor: markerColor)
        headerTitleLabel.stringValue = compactTargetLabel(
            targets: annotation.targets,
            bounds: annotation.bounds,
            proposedBounds: annotation.proposedBounds,
            kind: annotation.kind,
            layoutIntent: annotation.layoutIntent
        )
        headerTitleLabel.toolTip = headerTitleLabel.stringValue
        applyQuotedText(annotation.quotedText)

        for view in threadStack.arrangedSubviews {
            threadStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        if annotation.thread.isEmpty {
            threadScrollView.isHidden = true
            threadHeightConstraint?.constant = 0
        } else {
            threadScrollView.isHidden = false
            if isReplyMode && annotation.thread.first?.body != annotation.comment {
                appendThreadRow(author: "user", body: annotation.comment, needsClarification: false, showDivider: true)
            }
            for (idx, msg) in annotation.thread.enumerated() {
                appendThreadRow(
                    author: msg.author,
                    body: msg.body,
                    needsClarification: msg.needsClarification,
                    showDivider: idx < annotation.thread.count - 1
                )
            }
            threadStack.layoutSubtreeIfNeeded()
            // Fit complete messages from the latest question back. A single long message scrolls.
            let limit: CGFloat = 108
            var visibleHeight: CGFloat = 0
            for case let row as NSStackView in threadStack.arrangedSubviews.reversed() {
                let gap = visibleHeight == 0 ? 0 : 2 * threadStack.spacing + 1
                let next = visibleHeight + gap + ceil(row.fittingSize.height)
                if visibleHeight > 0 && next > limit { break }
                visibleHeight = min(next, limit)
            }
            threadHeightConstraint?.constant = max(24, visibleHeight)
        }

        commentTextView.placeholderText = isReplyMode ? "Reply…" : "Edit note…"
        configureEditor(
            action: isReplyMode ? "Reply" : "Update",
            text: preserveInput ? nil : (isReplyMode ? "" : annotation.comment)
        )
    }

    private func appendThreadRow(author: String, body: String, needsClarification: Bool, showDivider: Bool) {
        let isAgent = author.lowercased() == "agent"
        let header = NSTextField(labelWithString: isAgent ? "Agent" : "You")
        header.font = ReticleTheme.fontBold(12)
        header.textColor = isAgent ? ReticleTheme.primaryInkNS : ReticleTheme.secondaryInkNS

        let topRow = NSStackView(views: [header])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 6

        if needsClarification {
            let dot = NSView()
            dot.wantsLayer = true
            dot.layer?.backgroundColor = ReticleTheme.toolbarBadgeNS(for: markerColor).cgColor
            dot.layer?.cornerRadius = 3
            dot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: 6),
                dot.heightAnchor.constraint(equalToConstant: 6),
            ])
            let badgeLabel = NSTextField(labelWithString: "Question")
            badgeLabel.font = ReticleTheme.fontRegular(12)
            badgeLabel.textColor = ReticleTheme.secondaryInkNS
            topRow.addArrangedSubview(dot)
            topRow.addArrangedSubview(badgeLabel)
        }

        let msgLabel = NSTextField(wrappingLabelWithString: body)
        msgLabel.font = ReticleTheme.fontRegular(12)
        msgLabel.textColor = ReticleTheme.primaryInkNS
        msgLabel.preferredMaxLayoutWidth = contentWidth

        let block = NSStackView(views: [topRow, msgLabel])
        block.orientation = .vertical
        block.alignment = .leading
        block.spacing = 2
        threadStack.addArrangedSubview(block)
        block.widthAnchor.constraint(equalTo: threadStack.widthAnchor).isActive = true

        if showDivider {
            let sep = NSView()
            sep.wantsLayer = true
            sep.layer?.backgroundColor = ReticleTheme.hairlineSubtleCG
            sep.translatesAutoresizingMaskIntoConstraints = false
            sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
            threadStack.addArrangedSubview(sep)
            sep.widthAnchor.constraint(equalTo: threadStack.widthAnchor).isActive = true
        }
    }

    private func updateSubmitState() {
        let hasText = commentTextView.string.contains { !$0.isWhitespace }
        hintLabel.stringValue = "⇧↩  New line"
        hintLabel.textColor = ComposerTokens.hintInkNS
        primarySubmitButton.setActive(hasText)
    }

    private func updateEditorHeight(notifyPanel: Bool) {
        guard let layoutManager = commentTextView.layoutManager,
              let textContainer = commentTextView.textContainer else {
            return
        }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer).height + commentTextView.textContainerInset.height * 2.0 + 4.0
        let clamped = min(max(ceil(used), ComposerTokens.minEditorHeight), ComposerTokens.maxEditorHeight)
        if let constraint = editorHeightConstraint, abs(constraint.constant - clamped) > 0.5 {
            constraint.constant = clamped
            if notifyPanel {
                onPreferredHeightChanged?()
            }
        }
    }

    func focusEditor(in panel: NSWindow) {
        if panel.makeFirstResponder(commentTextView) {
            commentTextView.onFocusChanged?(true)
        }
    }

    func preferredHeight() -> CGFloat {
        updateEditorHeight(notifyPanel: false)
        rootStack.layoutSubtreeIfNeeded()
        let fitted = ceil(rootStack.fittingSize.height) + ComposerTokens.padding * 2.0
        return min(max(fitted, 118.0), 380.0)
    }

    private func compactTargetLabel(
        targets: [TargetElementMeta],
        bounds: RectF,
        proposedBounds: RectF?,
        kind: AnnotationKind,
        layoutIntent: LayoutIntent
    ) -> String {
        if layoutIntent == .rearrange, let dest = proposedBounds, !dest.isEmpty {
            let dx = Int((dest.x - bounds.x).rounded())
            let dy = Int((dest.y - bounds.y).rounded())
            let dxStr = dx >= 0 ? "+\(dx)" : "\(dx)"
            let dyStr = dy >= 0 ? "+\(dy)" : "\(dy)"
            return "Move → \(dxStr), \(dyStr)"
        }
        let dims = "\(Int(bounds.width.rounded()))×\(Int(bounds.height.rounded()))"
        if layoutIntent == .placement {
            return "Place · \(dims)"
        }
        if targets.count > 1 {
            return "\(targets.count) elements · \(dims)"
        }
        if let first = targets.first {
            for rawLabel in [first.label, first.title].compactMap({ $0 }) {
                let clean = rawLabel.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard !clean.isEmpty else { continue }
                if first.role == "AXButton" || first.role == "button" {
                    return "\(clean) · Button"
                }
                return clean
            }
            if let css = first.cssSelector, !css.isEmpty {
                return css
            }
            if let rawID = first.identifier {
                let cleanID = AXInspector.sanitizeHierarchyIdentifier(rawID)
                if !cleanID.isEmpty {
                    return "#\(cleanID)"
                }
            }
            if let role = first.role, !role.isEmpty {
                let displayRole = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
                return "\(displayRole) · \(dims)"
            }
        }
        return kind == .textSelection ? "Text · \(dims)" : dims
    }

    // MARK: - Actions

    @objc private func submitPressed() {
        let body = commentTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else {
            hintLabel.stringValue = isReplyMode ? "Enter a reply first" : "Enter feedback first"
            hintLabel.textColor = ReticleTheme.primaryInkNS
            if let window {
                NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                    .announcement: hintLabel.stringValue,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ])
            }
            (window as? PopoverComposerPanel)?.playEmptyShake()
            return
        }

        if let draft {
            coordinator?.saveNewAnnotation(from: draft, comment: body)
            return
        }

        if let currentAnnotation {
            if isReplyMode {
                // The coordinator refreshes the thread only on success. Keep a failed reply editable.
                isSubmittingReply = true
                defer { isSubmittingReply = false }
                coordinator?.sendThreadReply(annotationID: currentAnnotation.id, body: body)
            } else {
                coordinator?.updateAnnotationComment(id: currentAnnotation.id, comment: body)
            }
        }
    }

    @objc private func cancelPressed() { onClose?() }
    @objc private func copyCropPressed() {
        guard let id = currentAnnotation?.id else { return }
        coordinator?.copySingleAnnotationCrop(id: id)
    }
    @objc private func deletePressed() {
        guard let id = currentAnnotation?.id else { return }
        coordinator?.deleteAnnotation(id: id)
    }
}

// MARK: - Controls

@MainActor
private final class ComposerTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onTextChanged: (() -> Void)?
    var placeholderText: String = ""
    var onFocusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChanged?(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { onFocusChanged?(false) }
        return accepted
    }

    override func didChangeText() {
        super.didChangeText()
        onTextChanged?()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholderText.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: ReticleTheme.fontRegular(14),
            .foregroundColor: ComposerTokens.placeholderInkNS,
        ]
        let padding = textContainer?.lineFragmentPadding ?? 1
        let origin = NSPoint(
            x: textContainerOrigin.x + padding,
            y: textContainerOrigin.y
        )
        NSAttributedString(string: placeholderText, attributes: attrs).draw(at: origin)
    }

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == 48, !event.modifierFlags.contains(.option) {
            if event.modifierFlags.contains(.shift) {
                window?.selectPreviousKeyView(self)
            } else {
                window?.selectNextKeyView(self)
            }
            return
        }
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if event.modifierFlags.contains(.shift) {
                insertNewline(nil)
            } else {
                onSubmit?()
            }
            return
        }
        super.keyDown(with: event)
    }
}

@MainActor
private final class SubmitButton: NSButton {
    private var isHovered = false
    private var isReady = false
    private var accentColor: NSColor = ReticleTheme.badgeNS(for: .blue)
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect = .zero) {
        super.init(frame: frameRect)
        self.title = ""
        self.isBordered = false
        self.bezelStyle = .regularSquare
        self.focusRingType = .exterior
        self.wantsLayer = true
        self.layer?.cornerRadius = 8
        self.layer?.cornerCurve = .continuous
        self.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 82),
            heightAnchor.constraint(equalToConstant: 28),
        ])
        self.font = .systemFont(ofSize: 12.5, weight: .semibold)
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(action: String, accent: NSColor) {
        accentColor = accent
        title = action
        setAccessibilityLabel(action)
        setAccessibilityHelp("Press Return")
        toolTip = "\(action) (Return)"
        applyStyle()
    }

    override func draw(_ dirtyRect: NSRect) {
        let label = NSAttributedString(string: "\(title)  ↩", attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: isReady ? ReticleTheme.pearlBrightNS : ReticleTheme.tertiaryInkNS,
        ])
        let size = label.size()
        label.draw(at: NSPoint(x: round(bounds.midX - size.width / 2), y: round(bounds.midY - size.height / 2)))
    }

    func setActive(_ ready: Bool) {
        guard ready != isReady || isEnabled != ready else { return }
        isReady = ready
        isEnabled = ready
        applyStyle()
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
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseDown(with event: NSEvent) {
        alphaValue = 0.72
        super.mouseDown(with: event)
        alphaValue = 1
    }

    private func applyStyle() {
        needsDisplay = true
        if isReady {
            let base = accentColor.usingColorSpace(.sRGB) ?? accentColor
            let fill = isHovered ? (base.blended(withFraction: 0.14, of: .white) ?? base) : base
            layer?.backgroundColor = fill.cgColor
            contentTintColor = ReticleTheme.pearlBrightNS
        } else {
            layer?.backgroundColor = ComposerTokens.mutedButtonNS.cgColor
            contentTintColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.42)
        }
    }
}

@MainActor
private final class ComposerIconButton: NSButton {
    private let symbolName: String
    private let dangerOnHover: Bool
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(symbolName: String, size: CGFloat = 24, dangerOnHover: Bool = false) {
        self.symbolName = symbolName
        self.dangerOnHover = dangerOnHover
        super.init(frame: .zero)
        self.title = ""
        self.isBordered = false
        self.bezelStyle = .regularSquare
        self.focusRingType = .exterior
        self.wantsLayer = true
        self.layer?.cornerRadius = size / 2.0
        self.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
        ])
        self.image = ReticleTheme.symbolImage(symbolName, pointSize: 12, bold: false)
        self.imagePosition = .imageOnly
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseDown(with event: NSEvent) {
        alphaValue = 0.72
        super.mouseDown(with: event)
        alphaValue = 1
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, let tint = contentTintColor else { return }
        let side: CGFloat = symbolName == "xmark" ? 13 : 16
        let target = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        ReticleTheme.drawTemplate(image, tint: tint, in: target)
    }

    private func applyStyle() {
        needsDisplay = true
        if dangerOnHover && isHovered {
            layer?.backgroundColor = ComposerTokens.dangerHoverCircleNS.cgColor
            contentTintColor = ReticleTheme.dangerNS
        } else if isHovered {
            layer?.backgroundColor = ComposerTokens.hoverCircleNS.cgColor
            contentTintColor = ReticleTheme.primaryInkNS
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            contentTintColor = ReticleTheme.secondaryInkNS
        }
    }
}
