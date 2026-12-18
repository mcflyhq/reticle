import AppKit
import CoreGraphics
import CoreText
import Foundation
import ReticleCore
import ReticleInspect

@MainActor
public final class OverlayCanvasPanel: NSPanel {
    public let canvasView: OverlayCanvasView

    public init(contentRect: NSRect, coordinator: OverlayCoordinator) {
        self.canvasView = OverlayCanvasView(frame: NSRect(origin: .zero, size: contentRect.size), coordinator: coordinator)
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isReleasedWhenClosed = false
        self.level = ReticleTheme.canvasWindowLevel
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.acceptsMouseMovedEvents = true
        self.contentView = canvasView
    }

    public override var canBecomeKey: Bool {
        canvasView.canBecomeKeyPanel
    }

    public override var canBecomeMain: Bool {
        false
    }
}

final class CanvasAction: NSAccessibilityElement {
    let activate: @MainActor @Sendable () -> Bool

    init(activate: @escaping @MainActor @Sendable () -> Bool) {
        self.activate = activate
        super.init()
    }

    override func accessibilityPerformPress() -> Bool {
        let callback = activate
        if Thread.isMainThread {
            return MainActor.assumeIsolated { callback() }
        }
        Task { @MainActor in _ = callback() }
        return true
    }
}

@MainActor
public class OverlayCanvasView: NSView {
    private weak var coordinator: OverlayCoordinator?
    private var trackingArea: NSTrackingArea?
    var onSelection: (RectF) -> Void

    private var currentCursorLocal: NSPoint?
    private let horizontalGuide = CALayer()
    private let verticalGuide = CALayer()
    private var accessibilityActions: [String: CanvasAction] = [:]
    private var dragStartLocal: NSPoint?
    private var dragCurrentLocal: NSPoint?
    private var dragAnchorTextRectLocal: NSRect?
    private var layoutDragSourceElements: [TargetElementMeta] = []
    private var layoutDragStartLocal: CGPoint = .zero
    private var pressedMultiSelectBar: Bool = false
    private var isDraggingSelection: Bool = false

    private enum OffViewportEdge {
        case above
        case below
    }

    private enum MultiBarButton {
        case similar
        case comment
        case clear
    }

    private var lastAboveClueRect: CGRect?
    private var lastBelowClueRect: CGRect?
    private var hoveredOffViewportEdge: OffViewportEdge?
    private var lastMultiBarBounds: CGRect?
    private var lastMultiSimilarRect: CGRect?
    private var lastMultiCommentRect: CGRect?
    private var lastMultiClearRect: CGRect?
    private var hoveredMultiBarButton: MultiBarButton?

    public init(frame frameRect: NSRect, coordinator: OverlayCoordinator) {
        self.coordinator = coordinator
        self.onSelection = { [weak coordinator] in coordinator?.handleCanvasDragCompleted(rectCG: $0) }
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .onSetNeedsDisplay
        self.layer?.backgroundColor = NSColor.clear.cgColor
        for guide in [horizontalGuide, verticalGuide] {
            guide.isHidden = true
            guide.backgroundColor = NSColor.white.withAlphaComponent(0.24).cgColor
            guide.borderColor = NSColor.black.withAlphaComponent(0.30).cgColor
            self.layer?.addSublayer(guide)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Reticle annotations")
    }

    // Keep stable identities for assistive clients even when a pin moves with its web page.
    public override func accessibilityChildren() -> [Any]? {
        guard let coordinator, coordinator.isCapturingInput, !coordinator.isComposerVisible else {
            accessibilityActions.removeAll()
            return []
        }
        var visible: [String: CanvasAction] = [:]
        var actions: [CanvasAction] = []
        func add(id: String, label: String, frame: CGRect, perform: @escaping @MainActor @Sendable () -> Bool) {
            guard !frame.isEmpty, frame.intersects(bounds) else { return }
            let action = accessibilityActions[id] ?? CanvasAction(activate: perform)
            action.setAccessibilityParent(self)
            action.setAccessibilityRole(.button)
            action.setAccessibilityLabel(label)
            action.setAccessibilityFrameInParentSpace(frame)
            visible[id] = action
            actions.append(action)
        }
        for item in coordinator.projectedAnnotationsForActiveCanvas() where item.visibility == .visible {
            let annotation = item.annotation
            let id = annotation.id
            let label = "Open pin \(annotation.pinNumber), \(annotation.status.rawValue). \(annotation.comment)"
            add(id: id, label: label, frame: pinBadgeRect(for: item)) { [weak coordinator] in
                guard let coordinator, coordinator.isCapturingInput, !coordinator.isComposerVisible,
                      let current = coordinator.projectedAnnotationsForActiveCanvas().first(where: {
                          $0.annotation.id == id && $0.visibility == .visible
                      }) else { return false }
                // VoiceOver activation always opens the editor, even in click-to-delete mode.
                coordinator.openComposerForExistingAnnotation(current.annotation)
                return true
            }
        }
        if let frame = lastMultiCommentRect {
            add(id: "comment", label: "Comment on selection", frame: frame) { [weak coordinator] in
                coordinator?.commitMultiSelectionDraft()
                return coordinator != nil
            }
        }
        if let frame = lastMultiSimilarRect {
            add(id: "similar", label: "Select similar elements", frame: frame) { [weak coordinator] in
                coordinator?.selectSimilarElements()
                return coordinator != nil
            }
        }
        if let frame = lastMultiClearRect {
            add(id: "clear", label: "Clear selection", frame: frame) { [weak coordinator] in
                coordinator?.clearMultiSelection()
                return coordinator != nil
            }
        }
        accessibilityActions = visible
        return actions
    }

    public func invalidateHoverTransition(
        from oldElement: TargetElementMeta?,
        to newElement: TargetElementMeta?
    ) {
        guard let coordinator else {
            needsDisplay = true
            return
        }
        if coordinator.mode == .region {
            needsDisplay = true
            return
        }
        func expandedDirtyRect(for element: TargetElementMeta?) -> NSRect? {
            guard let element, !element.screenRect.isEmpty else { return nil }
            let local = cgToLocalRect(element.screenRect)
            // A tag can extend left of a small control at the right edge of the display.
            let tag = Self.hoverTagFrame(target: local, preferredWidth: .greatestFiniteMagnitude, within: bounds)
            let expanded = local.union(tag).insetBy(dx: -10, dy: -10).intersection(bounds)
            return (!expanded.isNull && !expanded.isEmpty) ? expanded : nil
        }
        var dirty: NSRect = .null
        if let oldRect = expandedDirtyRect(for: oldElement) {
            dirty = oldRect
        }
        if let newRect = expandedDirtyRect(for: newElement) {
            dirty = dirty.isNull ? newRect : dirty.union(newRect)
        }
        if !dirty.isNull && !dirty.isEmpty {
            setNeedsDisplay(dirty)
        } else {
            needsDisplay = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public var canBecomeKeyPanel: Bool {
        coordinator?.isCapturingInput ?? false
    }

    public override var acceptsFirstResponder: Bool {
        true
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        guard let coordinator, coordinator.isCapturingInput else { return }
        let cursor: NSCursor
        if hoveredMultiBarButton != nil || coordinator.hoveredPinAnnotationID != nil {
            cursor = .pointingHand
        } else if isDraggingSelection && !layoutDragSourceElements.isEmpty {
            cursor = .closedHand
        } else {
            let overSelectedMulti: Bool = {
                guard let local = currentCursorLocal,
                      (coordinator.mode == .multiSelect || coordinator.mode == .layout) else {
                    return false
                }
                return coordinator.multiSelectedElements.contains {
                    cgToLocalRect($0.screenRect).insetBy(dx: -4, dy: -4).contains(local)
                }
            }()
            switch coordinator.mode {
            case .text:
                cursor = .iBeam
            case .layout:
                cursor = (overSelectedMulti || coordinator.hoveredElement != nil) ? .openHand : .crosshair
            case .multiSelect:
                cursor = overSelectedMulti ? .openHand : .crosshair
            default:
                cursor = .crosshair
            }
        }
        addCursorRect(bounds, cursor: cursor)
    }

    // MARK: - Mouse & Keyboard Events

    var isTrackingPointer: Bool {
        dragStartLocal != nil || pressedMultiSelectBar
    }

    // The target of a trackpad scroll is decided at .began. A scrollWheel
    // callback may be too late, so listen for contact on the canvas first.
    // Do not retain trackpad locations, device IDs or individual touches.
    private func trackContacts(_ event: NSEvent) {
        let count = event.touches(matching: .touching, in: self).filter {
            $0.type == .indirect && !$0.isResting
        }.count
        coordinator?.canvasTouchCountChanged(count, pointer: NSEvent.mouseLocation)
    }

    public override func touchesBegan(with event: NSEvent) { trackContacts(event) }
    public override func touchesMoved(with event: NSEvent) { trackContacts(event) }
    public override func touchesEnded(with event: NSEvent) { trackContacts(event) }
    public override func touchesCancelled(with event: NSEvent) {
        // AppKit may cancel the touch sequence when it recognizes a gesture.
        coordinator?.canvasTouchSequenceCancelled()
    }

    public override func flagsChanged(with event: NSEvent) {
        coordinator?.setOptionPassThrough(event.modifierFlags.contains(.option))
        super.flagsChanged(with: event)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard let coordinator, coordinator.isCapturingInput, !isTrackingPointer else { return }
        let location = event.cgEvent?.location ?? localToCGPoint(convert(event.locationInWindow, from: nil))
        coordinator.handleCanvasWheel(event, at: location)
    }

    public override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        updateHover(local, cgPoint: localToCGPoint(local))
    }

    public func updateExternalHover(atCGPoint cgPoint: CGPoint) {
        updateHover(cgToLocalPoint(cgPoint), cgPoint: cgPoint)
    }

    private func updateHover(_ local: NSPoint, cgPoint: CGPoint) {
        guard let coordinator, coordinator.isCapturingInput else { return }
        currentCursorLocal = local
        let previousPin = coordinator.hoveredPinAnnotationID
        coordinator.handleMouseMoved(atCGPoint: cgPoint)
        if previousPin != coordinator.hoveredPinAnnotationID {
            window?.invalidateCursorRects(for: self)
        }
        updateOffViewportEdgeHover(localPoint: local)
        updateMultiBarHover(localPoint: local)
        updateRegionGuides()
    }

    /// Moving the two thin layers leaves the frozen screenshot and all pinned notes intact.
    private func updateRegionGuides() {
        guard let coordinator, coordinator.mode == .region, coordinator.isCapturingInput,
              !isDraggingSelection, !coordinator.isComposerVisible,
              coordinator.hoveredPinAnnotationID == nil, let point = currentCursorLocal,
              bounds.contains(point) else {
            if !horizontalGuide.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                horizontalGuide.isHidden = true
                verticalGuide.isHidden = true
                CATransaction.commit()
            }
            return
        }
        let scale = max(1, window?.backingScaleFactor ?? 2)
        let pixel = 1 / scale
        let x = floor(point.x * scale) * pixel
        let y = floor(point.y * scale) * pixel
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        horizontalGuide.isHidden = false
        verticalGuide.isHidden = false
        horizontalGuide.borderWidth = pixel
        verticalGuide.borderWidth = pixel
        // Once there are pins to review, idle crosshairs stay local. A deliberate
        // drag still gets the full alignment guides from draw(_:).
        let reviewing = coordinator.session?.annotations.isEmpty == false
        let extent = reviewing ? bounds.intersection(CGRect(x: x - 19, y: y - 19, width: 38, height: 38)) : bounds
        horizontalGuide.frame = CGRect(x: extent.minX, y: y - pixel, width: extent.width, height: 3 * pixel)
        verticalGuide.frame = CGRect(x: x - pixel, y: extent.minY, width: 3 * pixel, height: extent.height)
        CATransaction.commit()
    }

    public override func mouseExited(with event: NSEvent) {
        if currentCursorLocal != nil || hoveredOffViewportEdge != nil || hoveredMultiBarButton != nil {
            currentCursorLocal = nil
            updateRegionGuides()
            hoveredOffViewportEdge = nil
            hoveredMultiBarButton = nil
            needsDisplay = true
        }
    }

    public override func rightMouseDown(with event: NSEvent) {
        guard let coordinator, coordinator.isCapturingInput else {
            super.rightMouseDown(with: event)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        coordinator.handleCanvasSecondaryClick(atCGPoint: localToCGPoint(local))
    }

    public override func mouseDown(with event: NSEvent) {
        guard let coordinator, coordinator.isCapturingInput else { return }
        window?.makeKey()
        beginPointer(convert(event.locationInWindow, from: nil), shiftHeld: event.modifierFlags.contains(.shift))
    }

    public func beginExternalPointer(atCGPoint cgPoint: CGPoint, shiftHeld: Bool = false) {
        beginPointer(cgToLocalPoint(cgPoint), shiftHeld: shiftHeld)
    }

    private func beginPointer(_ local: NSPoint, shiftHeld: Bool) {
        guard let coordinator, coordinator.isCapturingInput else { return }
        currentCursorLocal = local
        if let barRect = lastMultiBarBounds, barRect.contains(local) {
            pressedMultiSelectBar = true
            dragStartLocal = nil
            dragCurrentLocal = nil
            layoutDragSourceElements = []
            isDraggingSelection = false
            return
        }
        pressedMultiSelectBar = false
        dragStartLocal = local
        dragCurrentLocal = local
        captureTextDragAnchor(at: local, coordinator: coordinator)
        captureLayoutDragSource(at: local, shiftHeld: shiftHeld, coordinator: coordinator)
        isDraggingSelection = false
        updateRegionGuides()
    }

    public override func mouseDragged(with event: NSEvent) {
        updatePointer(convert(event.locationInWindow, from: nil))
    }

    public func updateExternalPointer(atCGPoint cgPoint: CGPoint) {
        updatePointer(cgToLocalPoint(cgPoint))
    }

    static func crossedDragThreshold(from start: CGPoint, to point: CGPoint, mode: OverlayMode) -> Bool {
        abs(point.x - start.x) >= (mode == .text ? 4 : 6) || abs(point.y - start.y) >= 6
    }

    private func updatePointer(_ local: NSPoint) {
        guard let coordinator, coordinator.isCapturingInput, let start = dragStartLocal else { return }
        let previous = dragCurrentLocal
        guard previous != local else { return }
        currentCursorLocal = local
        dragCurrentLocal = local
        if !isDraggingSelection {
            guard Self.crossedDragThreshold(from: start, to: local, mode: coordinator.mode) else {
                updateRegionGuides()
                return
            }
            isDraggingSelection = true
            updateRegionGuides()
            if !layoutDragSourceElements.isEmpty { window?.invalidateCursorRects(for: self) }
        } else if coordinator.mode == .text, let previous {
            let old = currentSelectionLocalRect(start: start, current: previous, coordinator: coordinator)
            let new = currentSelectionLocalRect(start: start, current: local, coordinator: coordinator)
            setNeedsDisplay(old.union(new).insetBy(dx: -4, dy: -4))
            return
        }
        needsDisplay = true
    }

    public override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let multiHeld = event.modifierFlags.contains(.command) || event.modifierFlags.contains(.shift)
        endPointer(local, cgPoint: localToCGPoint(local), commandHeld: multiHeld)
    }

    public func endExternalPointer(atCGPoint cgPoint: CGPoint, commandHeld: Bool) {
        endPointer(cgToLocalPoint(cgPoint), cgPoint: cgPoint, commandHeld: commandHeld)
    }

    // A disabled event tap might never send the mouse-up. Release the
    // selection without saving a partial drag or triggering the multi bar.
    func cancelPointerTracking() {
        if !layoutDragSourceElements.isEmpty { window?.invalidateCursorRects(for: self) }
        dragStartLocal = nil
        dragCurrentLocal = nil
        dragAnchorTextRectLocal = nil
        layoutDragSourceElements = []
        layoutDragStartLocal = .zero
        pressedMultiSelectBar = false
        isDraggingSelection = false
        updateRegionGuides()
        needsDisplay = true
    }

    private func endPointer(_ local: NSPoint, cgPoint: CGPoint, commandHeld: Bool) {
        defer { cancelPointerTracking() }
        guard let coordinator, coordinator.isCapturingInput else { return }
        currentCursorLocal = local
        if pressedMultiSelectBar {
            _ = handleMultiSelectBarClick(at: local, coordinator: coordinator)
            return
        }

        guard let start = dragStartLocal else { return }
        // A fast drag can arrive as down/up with no intermediate sample.
        if isDraggingSelection || Self.crossedDragThreshold(from: start, to: local, mode: coordinator.mode) {
            if !layoutDragSourceElements.isEmpty {
                coordinator.handleLayoutGroupRearrangeCompleted(
                    elements: layoutDragSourceElements,
                    moveDeltaCG: groupDragDeltaCG(to: local)
                )
            } else {
                let rect = currentSelectionLocalRect(start: start, current: local, coordinator: coordinator)
                onSelection(localToCGRect(rect))
            }
        } else {
            coordinator.handleCanvasClick(atCGPoint: cgPoint, commandHeld: commandHeld)
        }
    }

    private func captureLayoutDragSource(
        at local: NSPoint,
        shiftHeld: Bool,
        coordinator: OverlayCoordinator
    ) {
        guard !shiftHeld else {
            layoutDragSourceElements = []
            layoutDragStartLocal = .zero
            return
        }
        if coordinator.mode == .multiSelect || coordinator.mode == .layout {
            let selected = coordinator.multiSelectedElements
            if !selected.isEmpty,
               selected.contains(where: { cgToLocalRect($0.screenRect).insetBy(dx: -4, dy: -4).contains(local) }) {
                layoutDragSourceElements = selected
                layoutDragStartLocal = local
                return
            }
        }
        if coordinator.mode == .layout {
            if let hovered = coordinator.hoveredElement,
               cgToLocalRect(hovered.screenRect).insetBy(dx: -4, dy: -4).contains(local) {
                layoutDragSourceElements = [hovered]
                layoutDragStartLocal = local
                return
            }
            if let resolved = coordinator.resolveLayoutDraggableElement(atCGPoint: localToCGPoint(local)) {
                layoutDragSourceElements = [resolved]
                layoutDragStartLocal = local
                return
            }
        }
        layoutDragSourceElements = []
        layoutDragStartLocal = .zero
    }

    private func groupDragDeltaCG(to local: NSPoint) -> CGPoint {
        guard !layoutDragSourceElements.isEmpty else { return .zero }
        // AppKit and CG use the same point units and opposite vertical axes.
        return CGPoint(x: local.x - layoutDragStartLocal.x, y: layoutDragStartLocal.y - local.y)
    }

    private func updateMultiBarHover(localPoint: NSPoint) {
        let next: MultiBarButton?
        if let r = lastMultiCommentRect, r.contains(localPoint) {
            next = .comment
        } else if let r = lastMultiSimilarRect, r.contains(localPoint) {
            next = .similar
        } else if let r = lastMultiClearRect, r.contains(localPoint) {
            next = .clear
        } else {
            next = nil
        }
        if next != hoveredMultiBarButton {
            hoveredMultiBarButton = next
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
    }

    private func handleMultiSelectBarClick(at localPoint: NSPoint, coordinator: OverlayCoordinator) -> Bool {
        if let r = lastMultiCommentRect, r.contains(localPoint) {
            coordinator.commitMultiSelectionDraft()
            return true
        }
        if let r = lastMultiSimilarRect, r.contains(localPoint) {
            coordinator.selectSimilarElements()
            return true
        }
        if let r = lastMultiClearRect, r.contains(localPoint) {
            coordinator.clearMultiSelection()
            return true
        }
        return lastMultiBarBounds?.contains(localPoint) ?? false
    }

    private func updateOffViewportEdgeHover(localPoint: NSPoint) {
        let next: OffViewportEdge?
        if let r = lastAboveClueRect, r.contains(localPoint) {
            next = .above
        } else if let r = lastBelowClueRect, r.contains(localPoint) {
            next = .below
        } else {
            next = nil
        }
        if next != hoveredOffViewportEdge {
            hoveredOffViewportEdge = next
            needsDisplay = true
        }
    }

    private func captureTextDragAnchor(at local: NSPoint, coordinator: OverlayCoordinator) {
        if coordinator.mode == .text, let hovered = coordinator.hoveredElement {
            let hLocal = cgToLocalRect(hovered.screenRect)
            dragAnchorTextRectLocal = hLocal.insetBy(dx: -6, dy: -6).contains(local) ? hLocal : nil
        } else {
            dragAnchorTextRectLocal = nil
        }
    }

    private func currentSelectionLocalRect(
        start: NSPoint,
        current: NSPoint,
        coordinator: OverlayCoordinator
    ) -> NSRect {
        if coordinator.mode == .text {
            let anchor = dragAnchorTextRectLocal.map(RectF.init(cgRect:))
            let resolved = TargetPipeline.resolveTextSelectionRect(
                start: start,
                current: current,
                anchorElementRect: anchor
            ).cgRect
            let clamped = resolved.intersection(bounds)
            return clamped.isNull ? resolved : clamped
        }
        return NSRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
    }

    public func playFreezeSnap() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let hostLayer = self.layer else {
            return
        }
        let rect = bounds.insetBy(dx: 2.0, dy: 2.0)
        guard !rect.isNull, rect.width > 20, rect.height > 20 else { return }

        let arm: CGFloat = 24.0
        let path = CGMutablePath()
        // Top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY - arm))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + arm, y: rect.maxY))
        // Top-right
        path.move(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))
        // Bottom-left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + arm))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + arm, y: rect.minY))
        // Bottom-right
        path.move(to: CGPoint(x: rect.maxX - arm, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + arm))

        let flashLayer = CAShapeLayer()
        flashLayer.frame = bounds
        flashLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        flashLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        flashLayer.path = path
        flashLayer.fillColor = nil
        flashLayer.strokeColor = ReticleTheme.pearlCG
        flashLayer.lineWidth = 2.0
        flashLayer.lineCap = .round
        flashLayer.lineJoin = .round
        hostLayer.addSublayer(flashLayer)

        let timing = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)
        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 0.975
        scaleAnim.toValue = 1.0
        scaleAnim.duration = 0.18
        scaleAnim.timingFunction = timing

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.55
        opacityAnim.toValue = 0.0
        opacityAnim.duration = 0.18
        opacityAnim.timingFunction = timing

        let group = CAAnimationGroup()
        group.animations = [scaleAnim, opacityAnim]
        group.duration = 0.18
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak flashLayer] in
            flashLayer?.removeFromSuperlayer()
        }
        flashLayer.add(group, forKey: "freezeSnap")
        CATransaction.commit()
    }

    public func playPinDropped(annotation: Annotation) {
        guard window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let hostLayer = layer else {
            return
        }
        guard let item = coordinator?.projectedAnnotationsForActiveCanvas().first(where: {
            $0.annotation.id == annotation.id && $0.visibility == .visible
        }) else { return }
        let badgeRect = pinBadgeRect(for: item)
        guard !badgeRect.isEmpty else { return }
        let center = CGPoint(x: badgeRect.midX, y: badgeRect.midY)
        let localBounds = CGRect(origin: .zero, size: badgeRect.size)
        let timing = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)

        let ringLayer = CAShapeLayer()
        ringLayer.frame = badgeRect
        ringLayer.path = CGPath(ellipseIn: localBounds, transform: nil)
        ringLayer.fillColor = nil
        ringLayer.strokeColor = ReticleTheme.pearlCG
        ringLayer.lineWidth = 1.5
        hostLayer.addSublayer(ringLayer)

        let ringScale = CABasicAnimation(keyPath: "transform.scale")
        ringScale.fromValue = 0.90
        ringScale.toValue = 1.90
        ringScale.duration = 0.26
        ringScale.timingFunction = timing

        let ringOpacity = CABasicAnimation(keyPath: "opacity")
        ringOpacity.fromValue = 0.72
        ringOpacity.toValue = 0.0
        ringOpacity.duration = 0.26
        ringOpacity.timingFunction = timing

        let ringGroup = CAAnimationGroup()
        ringGroup.animations = [ringScale, ringOpacity]
        ringGroup.duration = 0.26
        ringGroup.isRemovedOnCompletion = false
        ringGroup.fillMode = .forwards

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak ringLayer] in
            ringLayer?.removeFromSuperlayer()
        }
        ringLayer.add(ringGroup, forKey: "pinRing")
        CATransaction.commit()

        let dotLayer = CAShapeLayer()
        let dotBounds = CGRect(origin: .zero, size: CGSize(width: 14, height: 14))
        dotLayer.bounds = dotBounds
        dotLayer.position = center
        dotLayer.path = CGPath(ellipseIn: dotBounds, transform: nil)
        dotLayer.fillColor = ReticleTheme.pearlCG
        hostLayer.addSublayer(dotLayer)

        let dotScale = CAKeyframeAnimation(keyPath: "transform.scale")
        dotScale.values = [0.84, 1.18, 1.0]
        dotScale.keyTimes = [0.0, 0.45, 1.0]
        dotScale.duration = 0.22
        dotScale.timingFunctions = [timing, timing]

        let dotOpacity = CABasicAnimation(keyPath: "opacity")
        dotOpacity.fromValue = 0.55
        dotOpacity.toValue = 0.0
        dotOpacity.duration = 0.22
        dotOpacity.timingFunction = timing

        let dotGroup = CAAnimationGroup()
        dotGroup.animations = [dotScale, dotOpacity]
        dotGroup.duration = 0.22
        dotGroup.isRemovedOnCompletion = false
        dotGroup.fillMode = .forwards

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak dotLayer] in
            dotLayer?.removeFromSuperlayer()
        }
        dotLayer.add(dotGroup, forKey: "pinDotPop")
        CATransaction.commit()
    }

    public override func keyDown(with event: NSEvent) {
        if coordinator?.handleLocalKeyDown(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - Drawing

    public override func draw(_ dirtyRect: NSRect) {
        guard let coordinator,
              let ctx = NSGraphicsContext.current?.cgContext else {
            return
        }
        ctx.saveGState()
        ctx.clip(to: dirtyRect)
        defer { ctx.restoreGState() }

        // 1. Frozen Retina backdrop or live target-window aperture frame.
        if coordinator.frozen, let frozenCG = coordinator.bootstrap?.frozenImage?.cgImage {
            ctx.saveGState()
            ctx.interpolationQuality = .high
            ctx.draw(frozenCG, in: bounds)
            drawTargetApertureOrScreenFrame(in: ctx, coordinator: coordinator)
            ctx.restoreGState()
        } else if coordinator.isCapturingInput {
            ctx.saveGState()
            drawTargetApertureOrScreenFrame(in: ctx, coordinator: coordinator)
            ctx.restoreGState()
        }

        let markerColor = coordinator.markerColor
        let markerStrokeCG = ReticleTheme.strokeNS(for: markerColor, alpha: 0.95).cgColor
        let markerFillCG = ReticleTheme.badgeNS(for: markerColor, alpha: 0.08).cgColor
        let isComposerOpen = coordinator.isComposerVisible
        updateRegionGuides()

        // 2. Existing multi-select elements before commit (with compact index pills).
        let activeMulti = coordinator.multiSelectedElements
        if !activeMulti.isEmpty && !(isDraggingSelection && !layoutDragSourceElements.isEmpty) {
            let activeViewportCG = coordinator.bootstrap?.warmUp?.webArea?.frame
                ?? coordinator.activeTargetWindowBounds
                ?? coordinator.bootstrap?.displayBounds
            let multiClip = activeViewportCG.map { cgToLocalRect($0).intersection(bounds) }
            ctx.saveGState()
            if let multiClip, !multiClip.isNull, !multiClip.isEmpty {
                ctx.clip(to: multiClip)
            }
            for (idx, elem) in activeMulti.enumerated() {
                let local = cgToLocalRect(elem.screenRect)
                drawHighlightBox(
                    in: ctx,
                    rect: local,
                    stroke: markerStrokeCG,
                    fill: ReticleTheme.badgeNS(for: markerColor, alpha: 0.12).cgColor,
                    dashed: false,
                    drawTicks: true,
                    lineWidth: 2.0
                )
                drawMultiIndexBadge(in: ctx, index: idx + 1, markerColor: markerColor, nearLocalRect: local)
            }
            ctx.restoreGState()
        }

        // 3. Live-projected session annotations + off-viewport edge clues.
        let projected = coordinator.projectedAnnotationsForActiveCanvas()
        var aboveItems: [ProjectedCanvasAnnotation] = []
        var belowItems: [ProjectedCanvasAnnotation] = []
        var hoveredPinPreview: (annotation: Annotation, badgeRect: CGRect)? = nil

        for item in projected {
            let annotation = item.annotation
            switch item.visibility {
            case .scrolledAbove:
                aboveItems.append(item)
                continue
            case .scrolledBelow:
                belowItems.append(item)
                continue
            case .visible:
                break
            }

            let local = cgToLocalRect(item.bounds)
            let isSelected = annotation.id == coordinator.activeAnnotationID
            let isHoveredPin = annotation.id == coordinator.hoveredPinAnnotationID
            let isLayoutRegion = annotation.layoutIntent == .placement || annotation.layoutIntent == .rearrange
            var cullRect = local.insetBy(dx: -40.0, dy: -40.0)
            if let proposedCG = item.proposedBounds, !proposedCG.isEmpty {
                cullRect = cullRect.union(cgToLocalRect(proposedCG).insetBy(dx: -40.0, dy: -40.0))
            }
            if annotation.kind == .multiElement && item.targetRects.count > 1 {
                for tr in item.targetRects where !tr.isEmpty {
                    cullRect = cullRect.union(cgToLocalRect(tr).insetBy(dx: -40.0, dy: -40.0))
                }
            }
            if !isHoveredPin && !cullRect.intersects(dirtyRect) {
                continue
            }
            let clipLocal = item.viewport.map { cgToLocalRect($0).intersection(bounds) }
            let edgeAlpha: CGFloat = {
                guard let clipLocal, !clipLocal.isNull, !clipLocal.isEmpty else { return 1.0 }
                let fadeBand: CGFloat = 26.0
                if local.minY >= clipLocal.minY + fadeBand && local.maxY <= clipLocal.maxY - fadeBand {
                    return 1.0
                }
                let bottomClearance = local.maxY - clipLocal.minY
                let topClearance = clipLocal.maxY - local.minY
                let minClearance = min(bottomClearance, topClearance)
                return max(0.0, min(1.0, (minClearance - 2.0) / 24.0))
            }()
            guard edgeAlpha > 0.01 else { continue }

            ctx.saveGState()
            if let clipLocal, !clipLocal.isNull, !clipLocal.isEmpty {
                ctx.clip(to: clipLocal)
            }
            if edgeAlpha < 0.999 {
                ctx.setAlpha(edgeAlpha)
            }
            let clampToCanvas = coordinator.frozen || clipLocal == nil
            if annotation.kind == .textSelection {
                let rawLines = (item.textLineBounds?.isEmpty == false ? item.textLineBounds! : [item.bounds])
                drawTextSelectionHighlight(
                    in: ctx,
                    localLineRects: rawLines.map(cgToLocalRect),
                    markerColor: markerColor,
                    style: .committed(selected: isSelected || isHoveredPin)
                )
            } else if annotation.kind == .multiElement && item.targetRects.count > 1 {
                let localTargets = item.targetRects.map(cgToLocalRect).filter { !$0.isEmpty }
                for targetLocal in localTargets {
                    drawHighlightBox(
                        in: ctx,
                        rect: targetLocal,
                        stroke: markerStrokeCG,
                        fill: annotation.layoutIntent == .placement
                            ? ReticleTheme.badgeNS(for: markerColor, alpha: 0.10).cgColor
                            : markerFillCG,
                        dashed: isLayoutRegion,
                        drawTicks: isSelected || isHoveredPin,
                        lineWidth: (isSelected || isHoveredPin) ? 2.0 : 1.5,
                        clampToCanvas: clampToCanvas
                    )
                }
            } else {
                drawHighlightBox(
                    in: ctx,
                    rect: local,
                    stroke: markerStrokeCG,
                    fill: annotation.layoutIntent == .placement
                        ? ReticleTheme.badgeNS(for: markerColor, alpha: 0.10).cgColor
                        : markerFillCG,
                    dashed: annotation.kind == .region || isLayoutRegion,
                    drawTicks: isSelected || isHoveredPin,
                    lineWidth: (isSelected || isHoveredPin) ? 2.0 : 1.5,
                    clampToCanvas: clampToCanvas
                )
            }

            if annotation.layoutIntent == .rearrange, let proposedCG = item.proposedBounds, !proposedCG.isEmpty {
                let destLocal = cgToLocalRect(proposedCG)
                if annotation.kind == .multiElement && item.targetRects.count > 1 {
                    let moveDX = destLocal.minX - local.minX
                    let moveDY = destLocal.minY - local.minY
                    let localTargets = item.targetRects.map(cgToLocalRect).filter { !$0.isEmpty }
                    drawMultiLayoutRearrangeOverlay(
                        in: ctx,
                        sourceLocals: localTargets,
                        unionSourceLocal: local,
                        dxLocal: moveDX,
                        dyLocal: moveDY,
                        markerColor: markerColor,
                        drawSources: false
                    )
                } else {
                    drawLayoutRearrangeOverlay(
                        in: ctx,
                        sourceLocal: local,
                        destLocal: destLocal,
                        markerColor: markerColor,
                        drawSource: false
                    )
                }
            }

            let badgeRect = pinBadgeRect(for: item)
            drawPinBadge(
                in: ctx,
                pinNumber: annotation.pinNumber,
                status: annotation.status,
                markerColor: markerColor,
                needsClarification: annotation.thread.last?.needsClarification == true,
                badgeRect: badgeRect
            )
            ctx.restoreGState()
            if !badgeRect.isEmpty && isHoveredPin && !isComposerOpen && !isDraggingSelection {
                if let clipLocal, !clipLocal.isNull, !clipLocal.isEmpty, !clipLocal.contains(CGPoint(x: badgeRect.midX, y: badgeRect.midY)) {
                    continue
                }
                hoveredPinPreview = (annotation, badgeRect)
            }
        }

        let clueViewportCG = aboveItems.first?.viewport
            ?? belowItems.first?.viewport
            ?? coordinator.bootstrap?.warmUp?.webArea?.frame
            ?? coordinator.activeTargetWindowBounds
            ?? coordinator.bootstrap?.displayBounds
        let clueViewportLocal = clueViewportCG.map { cgToLocalRect($0).intersection(bounds) } ?? bounds
        lastAboveClueRect = drawOffViewportCluePill(
            in: ctx,
            items: aboveItems,
            edge: .above,
            viewportLocal: clueViewportLocal,
            markerColor: markerColor,
            isHovered: hoveredOffViewportEdge == .above && !isComposerOpen && !isDraggingSelection
        )
        lastBelowClueRect = drawOffViewportCluePill(
            in: ctx,
            items: belowItems,
            edge: .below,
            viewportLocal: clueViewportLocal,
            markerColor: markerColor,
            isHovered: hoveredOffViewportEdge == .below && !isComposerOpen && !isDraggingSelection
        )

        // 3b. Active pending draft highlight + preview pin while composer is open.
        if let projDraft = coordinator.projectedPendingDraftForActiveCanvas(),
           projDraft.visibility == .visible {
            let draft = projDraft.draft
            let pinNum = projDraft.pinNumber
            let localDraft = cgToLocalRect(projDraft.bounds)
            let draftClipLocal = projDraft.viewport.map { cgToLocalRect($0).intersection(bounds) }
            let clampDraftToCanvas = coordinator.frozen || draftClipLocal == nil
            ctx.saveGState()
            if let draftClipLocal, !draftClipLocal.isNull, !draftClipLocal.isEmpty {
                ctx.clip(to: draftClipLocal)
            }
            if draft.kind == .textSelection {
                let rawLines = (projDraft.textLineBounds?.isEmpty == false ? projDraft.textLineBounds! : [projDraft.bounds])
                drawTextSelectionHighlight(
                    in: ctx,
                    localLineRects: rawLines.map(cgToLocalRect),
                    markerColor: markerColor,
                    style: .activeWithHandles
                )
            } else if draft.kind == .multiElement && projDraft.targetRects.count > 1 {
                let localTargets = projDraft.targetRects.map(cgToLocalRect).filter { !$0.isEmpty }
                if draft.layoutIntent == .rearrange, let proposedCG = projDraft.proposedBounds, !proposedCG.isEmpty {
                    let destLocal = cgToLocalRect(proposedCG)
                    drawMultiLayoutRearrangeOverlay(
                        in: ctx,
                        sourceLocals: localTargets,
                        unionSourceLocal: localDraft,
                        dxLocal: destLocal.minX - localDraft.minX,
                        dyLocal: destLocal.minY - localDraft.minY,
                        markerColor: markerColor,
                        drawSources: true
                    )
                } else {
                    for targetLocal in localTargets {
                        drawHighlightBox(
                            in: ctx,
                            rect: targetLocal,
                            stroke: markerStrokeCG,
                            fill: ReticleTheme.badgeNS(for: markerColor, alpha: 0.12).cgColor,
                            dashed: false,
                            drawTicks: true,
                            lineWidth: 2.0,
                            clampToCanvas: clampDraftToCanvas
                        )
                    }
                }
            } else if draft.layoutIntent == .rearrange, let proposedCG = projDraft.proposedBounds, !proposedCG.isEmpty {
                drawLayoutRearrangeOverlay(
                    in: ctx,
                    sourceLocal: localDraft,
                    destLocal: cgToLocalRect(proposedCG),
                    markerColor: markerColor,
                    drawSource: true
                )
            } else {
                drawHighlightBox(
                    in: ctx,
                    rect: localDraft,
                    stroke: markerStrokeCG,
                    fill: ReticleTheme.badgeNS(for: markerColor, alpha: 0.10).cgColor,
                    dashed: draft.kind == .region || draft.layoutIntent == .placement,
                    drawTicks: true,
                    lineWidth: 2.0,
                    clampToCanvas: clampDraftToCanvas
                )
            }
            drawPinBadge(
                in: ctx,
                pinNumber: pinNum,
                status: .pending,
                markerColor: markerColor,
                needsClarification: false,
                isDraft: true,
                badgeRect: Self.badgeRect(
                    target: localDraft,
                    group: draft.kind == .multiElement ? projDraft.targetRects.map(cgToLocalRect) : [],
                    viewport: draftClipLocal ?? bounds
                )
            )
            ctx.restoreGState()
        }

        // 4. Figma-style alignment guides (only while capturing non-text modes and no composer is open).
        if coordinator.isCapturingInput && !isComposerOpen {
            if isDraggingSelection, coordinator.mode != .text, layoutDragSourceElements.isEmpty, let start = dragStartLocal, let current = dragCurrentLocal {
                let dragRect = currentSelectionLocalRect(start: start, current: current, coordinator: coordinator)
                drawCrosshairGuides(
                    in: ctx,
                    xs: [dragRect.minX, dragRect.maxX],
                    ys: [dragRect.minY, dragRect.maxY],
                    alphaScale: 1.0
                )
            }
        }

        // 5. Live hover highlight.
        if coordinator.isCapturingInput,
           !isDraggingSelection,
           !isComposerOpen,
           let hovered = coordinator.hoveredElement {
            let local = cgToLocalRect(hovered.screenRect)
            if !local.isEmpty {
                if coordinator.mode == .element || coordinator.mode == .multiSelect || coordinator.mode == .layout {
                    drawHighlightBox(
                        in: ctx,
                        rect: local,
                        stroke: markerStrokeCG,
                        fill: markerFillCG,
                        dashed: coordinator.mode == .layout,
                        drawTicks: true,
                        lineWidth: 1.5
                    )
                    drawHoverTargetTag(in: ctx, element: hovered, targetRect: local)
                } else if coordinator.mode == .text {
                    drawTextSelectionHighlight(
                        in: ctx,
                        localLineRects: [local],
                        markerColor: markerColor,
                        style: .hoverPreview
                    )
                }
            }
        }

        // 6. Active drag marquee / region / layout rearrange / text selection box + coordinate readout.
        if isDraggingSelection, !layoutDragSourceElements.isEmpty, let current = dragCurrentLocal {
            let sourceLocals = layoutDragSourceElements.map { cgToLocalRect($0.screenRect) }
            let unionLocal = sourceLocals.dropFirst().reduce(sourceLocals[0]) { $0.union($1) }
            let dxLocal = current.x - layoutDragStartLocal.x
            let dyLocal = current.y - layoutDragStartLocal.y
            let destUnionLocal = unionLocal.offsetBy(dx: dxLocal, dy: dyLocal)
            if sourceLocals.count == 1 {
                drawLayoutRearrangeOverlay(
                    in: ctx,
                    sourceLocal: sourceLocals[0],
                    destLocal: destUnionLocal,
                    markerColor: markerColor,
                    drawSource: true
                )
            } else {
                drawMultiLayoutRearrangeOverlay(
                    in: ctx,
                    sourceLocals: sourceLocals,
                    unionSourceLocal: unionLocal,
                    dxLocal: dxLocal,
                    dyLocal: dyLocal,
                    markerColor: markerColor,
                    drawSources: true
                )
            }
            let deltaCG = groupDragDeltaCG(to: current)
            drawMoveDeltaPill(
                in: ctx,
                dx: Int(deltaCG.x.rounded()),
                dy: Int(deltaCG.y.rounded()),
                count: sourceLocals.count,
                nearLocalRect: destUnionLocal
            )
        } else if isDraggingSelection, let start = dragStartLocal, let current = dragCurrentLocal {
            let dragRect = currentSelectionLocalRect(start: start, current: current, coordinator: coordinator)
            if coordinator.mode == .text {
                drawTextSelectionHighlight(
                    in: ctx,
                    localLineRects: [dragRect],
                    markerColor: markerColor,
                    style: .activeWithHandles
                )
            } else {
                drawHighlightBox(
                    in: ctx,
                    rect: dragRect,
                    stroke: markerStrokeCG,
                    fill: ReticleTheme.badgeNS(for: markerColor, alpha: 0.10).cgColor,
                    dashed: coordinator.mode == .region || coordinator.mode == .multiSelect || coordinator.mode == .layout,
                    drawTicks: true,
                    lineWidth: 1.75
                )
                drawDimensionPill(in: ctx, localRect: dragRect, start: start, current: current)
            }
        }

        // 6a. Floating clickable Multi-Select action bar.
        if !activeMulti.isEmpty && !isDraggingSelection && !isComposerOpen {
            let localRects = activeMulti.map { cgToLocalRect($0.screenRect) }
            let unionLocal = localRects.dropFirst().reduce(localRects[0]) { $0.union($1) }
            let similarCount = coordinator.similarSelectableElements().count
            drawFloatingMultiSelectBar(
                in: ctx,
                selectedCount: activeMulti.count,
                similarCount: similarCount,
                unionLocal: unionLocal,
                markerColor: markerColor
            )
        } else {
            lastMultiBarBounds = nil
            lastMultiSimilarRect = nil
            lastMultiCommentRect = nil
            lastMultiClearRect = nil
            hoveredMultiBarButton = nil
        }

        // 6b. Instant pin marker hover preview tooltip.
        if let preview = hoveredPinPreview {
            drawPinHoverPreview(in: ctx, annotation: preview.annotation, badgeRect: preview.badgeRect, markerColor: markerColor)
        }

        // 7. Top-center floating toast / status banner.
        if let banner = coordinator.statusBannerMessage, !banner.isEmpty {
            drawStatusBanner(in: ctx, message: banner, tone: coordinator.statusBannerTone)
        }
    }

    // MARK: - Vector Drawing Helpers

    private func drawTargetApertureOrScreenFrame(
        in ctx: CGContext,
        coordinator: OverlayCoordinator
    ) {
        if let winCG = coordinator.activeTargetWindowBounds, !winCG.isEmpty {
            let winLocal = cgToLocalRect(winCG).intersection(bounds)
            let isNonFullscreen = !winLocal.isNull
                && winLocal.width >= 40.0
                && winLocal.height >= 40.0
                && (winLocal.width < bounds.width - 24.0 || winLocal.height < bounds.height - 60.0)
            if isNonFullscreen {
                let radius: CGFloat = 10.0
                let outerPath = CGMutablePath()
                outerPath.addRect(bounds)
                outerPath.addRoundedRect(in: winLocal, cornerWidth: radius, cornerHeight: radius)
                ctx.addPath(outerPath)
                ctx.setFillColor(NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.22).cgColor)
                ctx.fillPath(using: .evenOdd)

                let strokeRect = winLocal.insetBy(dx: 0.5, dy: 0.5)
                let borderPath = CGPath(
                    roundedRect: strokeRect,
                    cornerWidth: max(0, radius - 0.5),
                    cornerHeight: max(0, radius - 0.5),
                    transform: nil
                )
                ctx.addPath(borderPath)
                ctx.setStrokeColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14).cgColor)
                ctx.setLineWidth(1.0)
                ctx.strokePath()
                return
            }
        }
        guard coordinator.frozen else { return }
        let inset = bounds.insetBy(dx: 0.5, dy: 0.5)
        guard !inset.isNull, inset.width > 0, inset.height > 0 else { return }
        ctx.setStrokeColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18).cgColor)
        ctx.setLineWidth(1.0)
        ctx.stroke(inset)
    }

    private func drawCrosshairGuides(
        in ctx: CGContext,
        xs: [CGFloat],
        ys: [CGFloat],
        alphaScale: CGFloat
    ) {
        ctx.saveGState()
        let shadowStroke = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.18 * alphaScale).cgColor
        let lightStroke = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16 * alphaScale).cgColor

        for pass in 0..<2 {
            ctx.setStrokeColor(pass == 0 ? shadowStroke : lightStroke)
            ctx.setLineWidth(pass == 0 ? 1.5 : 0.5)
            for x in xs {
                let snappedX = floor(x) + 0.5
                ctx.move(to: CGPoint(x: snappedX, y: bounds.minY))
                ctx.addLine(to: CGPoint(x: snappedX, y: bounds.maxY))
            }
            for y in ys {
                let snappedY = floor(y) + 0.5
                ctx.move(to: CGPoint(x: bounds.minX, y: snappedY))
                ctx.addLine(to: CGPoint(x: bounds.maxX, y: snappedY))
            }
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawCornerTicks(
        in ctx: CGContext,
        minX: CGFloat,
        maxX: CGFloat,
        minY: CGFloat,
        maxY: CGFloat,
        tick: CGFloat
    ) {
        // Top-left
        ctx.move(to: CGPoint(x: minX, y: maxY - tick))
        ctx.addLine(to: CGPoint(x: minX, y: maxY))
        ctx.addLine(to: CGPoint(x: minX + tick, y: maxY))
        // Top-right
        ctx.move(to: CGPoint(x: maxX - tick, y: maxY))
        ctx.addLine(to: CGPoint(x: maxX, y: maxY))
        ctx.addLine(to: CGPoint(x: maxX, y: maxY - tick))
        // Bottom-left
        ctx.move(to: CGPoint(x: minX, y: minY + tick))
        ctx.addLine(to: CGPoint(x: minX, y: minY))
        ctx.addLine(to: CGPoint(x: minX + tick, y: minY))
        // Bottom-right
        ctx.move(to: CGPoint(x: maxX - tick, y: minY))
        ctx.addLine(to: CGPoint(x: maxX, y: minY))
        ctx.addLine(to: CGPoint(x: maxX, y: minY + tick))
        ctx.strokePath()
    }

    private func drawHighlightBox(
        in ctx: CGContext,
        rect: CGRect,
        stroke: CGColor,
        fill: CGColor,
        dashed: Bool,
        drawTicks: Bool,
        lineWidth: CGFloat = 1.0,
        clampToCanvas: Bool = true
    ) {
        let fillRect: CGRect
        let strokeRect: CGRect
        if clampToCanvas {
            guard let geom = ImageRenderer.outsetStrokeGeometry(
                for: rect,
                lineWidth: lineWidth,
                gap: ImageRenderer.highlightGapPoints,
                canvasSize: bounds.size
            ) else {
                return
            }
            fillRect = geom.fillRect
            strokeRect = geom.strokeRect
        } else {
            guard rect.width > 0, rect.height > 0 else { return }
            let gap = ImageRenderer.highlightGapPoints
            let halfStroke = lineWidth / 2.0
            fillRect = rect.insetBy(dx: -gap, dy: -gap)
            strokeRect = rect.insetBy(dx: -(gap + halfStroke), dy: -(gap + halfStroke))
        }

        ctx.saveGState()
        ctx.setFillColor(fill)
        ctx.fill(fillRect)

        if dashed {
            ctx.setLineDash(phase: 0, lengths: [6, 4])
        }
        ctx.setStrokeColor(ReticleTheme.outerHaloCG)
        ctx.setLineWidth(lineWidth + 1.5)
        ctx.stroke(strokeRect)

        ctx.setStrokeColor(stroke)
        ctx.setLineWidth(lineWidth)
        ctx.stroke(strokeRect)

        if drawTicks && strokeRect.width >= 10 && strokeRect.height >= 10 {
            ctx.setLineDash(phase: 0, lengths: [])
            ctx.setStrokeColor(ReticleTheme.pearlBrightCG)
            ctx.setLineWidth(1.5)
            let tick = min(7.0, min(strokeRect.width, strokeRect.height) * 0.25)
            drawCornerTicks(
                in: ctx,
                minX: strokeRect.minX,
                maxX: strokeRect.maxX,
                minY: strokeRect.minY,
                maxY: strokeRect.maxY,
                tick: tick
            )
        }
        ctx.restoreGState()
    }

    private enum TextHighlightStyle {
        case hoverPreview
        case activeWithHandles
        case committed(selected: Bool)
    }

    private func drawTextSelectionHighlight(
        in ctx: CGContext,
        localLineRects: [CGRect],
        markerColor: MarkerColor = .blue,
        style: TextHighlightStyle
    ) {
        let bands: [CGRect] = localLineRects.compactMap { raw in
            guard !raw.isNull, !raw.isEmpty else { return nil }
            let padded = raw.insetBy(dx: -1.5, dy: -0.5).intersection(bounds)
            guard !padded.isNull, padded.width >= 1.0, padded.height >= 1.0 else { return nil }
            return padded
        }
        guard !bands.isEmpty else { return }

        let accentCG = ReticleTheme.textHighlightNS(for: markerColor, alpha: 0.95).cgColor
        let fillAlpha: CGFloat
        let drawCarets: Bool

        switch style {
        case .hoverPreview:
            fillAlpha = 0.18
            drawCarets = false
        case .activeWithHandles:
            fillAlpha = 0.34
            drawCarets = true
        case .committed(let selected):
            fillAlpha = selected ? 0.38 : 0.30
            drawCarets = selected
        }

        let fillColor = ReticleTheme.textHighlightNS(for: markerColor, alpha: fillAlpha).cgColor

        ctx.saveGState()
        ctx.setFillColor(fillColor)
        for band in bands {
            let radius = min(2.5, band.height * 0.18)
            let path = CGPath(roundedRect: band, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
        }

        if drawCarets {
            let ordered = bands.sorted { lhs, rhs in
                if abs(lhs.maxY - rhs.maxY) > 1.0 {
                    return lhs.maxY > rhs.maxY
                }
                return lhs.minX < rhs.minX
            }
            if let first = ordered.first, let last = ordered.last {
                let startX = max(bounds.minX + 1.0, min(bounds.maxX - 1.0, first.minX))
                let endX = max(bounds.minX + 1.0, min(bounds.maxX - 1.0, last.maxX))
                ctx.setStrokeColor(accentCG)
                ctx.setLineWidth(2.0)
                ctx.setLineCap(.round)
                ctx.move(to: CGPoint(x: startX, y: first.minY))
                ctx.addLine(to: CGPoint(x: startX, y: first.maxY))
                ctx.move(to: CGPoint(x: endX, y: last.minY))
                ctx.addLine(to: CGPoint(x: endX, y: last.maxY))
                ctx.strokePath()
            }
        }
        ctx.restoreGState()
    }

    private func drawLayoutRearrangeOverlay(
        in ctx: CGContext,
        sourceLocal: CGRect,
        destLocal: CGRect,
        markerColor: MarkerColor,
        drawSource: Bool
    ) {
        let strokeCG = ReticleTheme.strokeNS(for: markerColor, alpha: 0.95).cgColor
        if drawSource {
            drawHighlightBox(
                in: ctx,
                rect: sourceLocal,
                stroke: ReticleTheme.strokeNS(for: markerColor, alpha: 0.58).cgColor,
                fill: ReticleTheme.badgeNS(for: markerColor, alpha: 0.05).cgColor,
                dashed: true,
                drawTicks: false,
                lineWidth: 1.5
            )
        }
        drawHighlightBox(
            in: ctx,
            rect: destLocal,
            stroke: strokeCG,
            fill: ReticleTheme.badgeNS(for: markerColor, alpha: 0.14).cgColor,
            dashed: true,
            drawTicks: true,
            lineWidth: 1.75
        )
        ImageRenderer.drawRearrangeArrow(
            in: ctx,
            from: sourceLocal,
            to: destLocal,
            strokeColor: strokeCG,
            haloColor: ReticleTheme.outerHaloCG,
            scale: 1.0
        )
    }

    /// The draft, saved pin, click target and drop animation must agree even as a group scrolls.
    /// A fixed stroke allowance keeps hovering from moving the badge under the pointer.
    static func badgeRect(target: CGRect, group: [CGRect], viewport: CGRect) -> CGRect {
        guard !viewport.isEmpty else { return .null }
        let visible = group.filter { !$0.isEmpty && $0.intersects(viewport) }
        let anchor: CGRect
        if let top = visible.map(\.maxY).max(),
           let first = visible.filter({ $0.maxY >= top - 2 }).min(by: { $0.minX < $1.minX }) {
            anchor = first
        } else {
            anchor = target
        }
        let local = anchor.offsetBy(dx: -viewport.minX, dy: -viewport.minY)
        let outset = ImageRenderer.highlightGapPoints + 2
        return ImageRenderer.pinBadgeRectCG(
            forBottomLeftRect: local.insetBy(dx: -outset, dy: -outset),
            badgeSize: 24,
            gap: 2,
            margin: 2,
            canvasSize: viewport.size
        ).offsetBy(dx: viewport.minX, dy: viewport.minY)
    }

    private func pinBadgeRect(for item: ProjectedCanvasAnnotation) -> CGRect {
        Self.badgeRect(
            target: cgToLocalRect(item.bounds),
            group: item.annotation.kind == .multiElement ? item.targetRects.map(cgToLocalRect) : [],
            viewport: item.viewport.map { cgToLocalRect($0).intersection(bounds) } ?? bounds
        )
    }

    func pinHitRectCG(for item: ProjectedCanvasAnnotation) -> CGRect {
        let local = pinBadgeRect(for: item)
        return local.isNull ? .null : localToCGRect(local).cgRect
    }

    private func drawPinBadge(
        in ctx: CGContext,
        pinNumber: Int,
        status: AnnotationStatus,
        markerColor: MarkerColor,
        needsClarification: Bool,
        isDraft: Bool = false,
        badgeRect: CGRect
    ) {
        guard !badgeRect.isEmpty else { return }
        let bgColor: CGColor
        let ringColor: CGColor
        let ringWidth: CGFloat
        let fgColor: NSColor
        let label: String

        switch status {
        case .pending:
            let accent = ReticleTheme.badgeNS(for: markerColor, alpha: 1.0)
            bgColor = isDraft ? ReticleTheme.pearlBrightCG : accent.cgColor
            ringColor = isDraft ? accent.cgColor : ReticleTheme.pearlBrightCG
            ringWidth = 1.75
            fgColor = isDraft ? ReticleTheme.obsidianNS : ReticleTheme.pearlBrightNS
            label = "\(pinNumber)"
        case .acknowledged:
            bgColor = ReticleTheme.surfaceHoverNS.cgColor
            ringColor = ReticleTheme.strokeNS(for: markerColor, alpha: 1.0).cgColor
            ringWidth = 1.5
            fgColor = ReticleTheme.pearlBrightNS
            label = "\(pinNumber)"
        case .resolved:
            bgColor = ReticleTheme.resolvedBgCG
            ringColor = ReticleTheme.resolvedRingCG
            ringWidth = 1.25
            fgColor = ReticleTheme.pearlBrightNS
            label = "✓"
        case .dismissed:
            bgColor = ReticleTheme.dismissedBgCG
            ringColor = ReticleTheme.obsidianNS.withAlphaComponent(0.92).cgColor
            ringWidth = 1.25
            fgColor = ReticleTheme.secondaryInkNS
            label = "\(pinNumber)"
        }

        ctx.saveGState()
        ctx.setFillColor(NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.24).cgColor)
        ctx.fillEllipse(in: badgeRect.offsetBy(dx: 0, dy: -1.5).insetBy(dx: -1.25, dy: -1.25))
        ctx.setFillColor(NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.22).cgColor)
        ctx.fillEllipse(in: badgeRect.offsetBy(dx: 0, dy: -0.75).insetBy(dx: -0.4, dy: -0.4))
        ctx.setFillColor(bgColor)
        ctx.fillEllipse(in: badgeRect)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28).cgColor)
        ctx.setLineWidth(0.75)
        ctx.strokeEllipse(in: badgeRect.insetBy(dx: -0.375, dy: -0.375))

        ctx.setStrokeColor(ringColor)
        ctx.setLineWidth(ringWidth)
        ctx.strokeEllipse(in: badgeRect.insetBy(dx: ringWidth / 2.0, dy: ringWidth / 2.0))

        // Clarification indicator dot for acknowledged threads needing user clarification.
        if needsClarification {
            let dotRect = CGRect(x: badgeRect.maxX - 5.5, y: badgeRect.maxY - 5.5, width: 6, height: 6)
            ctx.setFillColor(ReticleTheme.primaryInkCG)
            ctx.fillEllipse(in: dotRect)
            ctx.setStrokeColor(ReticleTheme.obsidianCG)
            ctx.setLineWidth(1.0)
            ctx.strokeEllipse(in: dotRect)
        }
        ctx.restoreGState()

        let fontSize: CGFloat = label.count == 1 ? 12 : min(10.5, 27 / CGFloat(label.count))
        let attrs: [NSAttributedString.Key: Any] = [
            .font: ReticleTheme.tabularDigits(fontSize, bold: true),
            .foregroundColor: fgColor.cgColor,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): false,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(
            x: badgeRect.midX - glyphBounds.midX,
            y: badgeRect.midY - glyphBounds.midY
        )
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private func drawOffViewportCluePill(
        in ctx: CGContext,
        items: [ProjectedCanvasAnnotation],
        edge: OffViewportEdge,
        viewportLocal: CGRect,
        markerColor: MarkerColor,
        isHovered: Bool
    ) -> CGRect? {
        guard !items.isEmpty, viewportLocal.width >= 120, viewportLocal.height >= 80 else {
            return nil
        }
        let arrow = (edge == .above) ? "↑" : "↓"
        let directionWord = (edge == .above) ? "above" : "below"
        let labelText: String
        if items.count == 1 {
            let ann = items[0].annotation
            let clean = ann.comment.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            let short = clean.count > 28 ? String(clean.prefix(25)) + "..." : clean
            labelText = "\(arrow) #\(ann.pinNumber) \(short)"
        } else {
            let pins = items.prefix(4).map { "#\($0.annotation.pinNumber)" }.joined(separator: ", ")
            let suffix = items.count > 4 ? "…" : ""
            labelText = "\(arrow) \(pins)\(suffix) · \(items.count) \(directionWord)"
        }

        let attr = NSAttributedString(
            string: labelText,
            attributes: [
                .font: ReticleTheme.tabularDigits(12, bold: true),
                .foregroundColor: ReticleTheme.primaryInkNS,
            ]
        )
        let textSize = attr.size()
        let dotSpace: CGFloat = 14.0
        let pillW = min(viewportLocal.width - 24.0, ceil(textSize.width) + 22.0 + dotSpace)
        let pillH: CGFloat = 26.0
        let pillX = round(viewportLocal.midX - pillW / 2.0)
        let pillY: CGFloat = (edge == .above)
            ? round(viewportLocal.maxY - pillH - 10.0)
            : round(viewportLocal.minY + 10.0)
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        let dotCG = ReticleTheme.toolbarBadgeNS(for: markerColor).cgColor
        drawGlassTag(in: ctx, rect: pillRect, attributedText: attr, textSize: textSize, dotColor: dotCG)

        if isHovered && items.count > 1 {
            let summaryLines = items.prefix(5).map { item -> String in
                let clean = item.annotation.comment.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                let short = clean.count > 36 ? String(clean.prefix(33)) + "..." : clean
                return "#\(item.annotation.pinNumber)  \(short)"
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3.0
            let previewAttr = NSAttributedString(
                string: summaryLines.joined(separator: "\n"),
                attributes: [
                    .font: ReticleTheme.tabularDigits(12, bold: false),
                    .foregroundColor: ReticleTheme.primaryInkNS,
                    .paragraphStyle: paragraph,
                ]
            )
            let box = previewAttr.boundingRect(
                with: NSSize(width: 260, height: 180),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            let cardW = ceil(box.width) + 22.0
            let cardH = ceil(box.height) + 14.0
            let cardX = min(max(round(pillRect.midX - cardW / 2.0), 8.0), max(8.0, bounds.width - cardW - 8.0))
            let cardY = (edge == .above)
                ? max(8.0, pillRect.minY - cardH - 6.0)
                : min(bounds.height - cardH - 8.0, pillRect.maxY + 6.0)
            drawMultilinePreviewCard(in: ctx, rect: CGRect(x: cardX, y: cardY, width: cardW, height: cardH), attributedText: previewAttr)
        }

        return pillRect
    }

    private func drawPinHoverPreview(
        in ctx: CGContext,
        annotation: Annotation,
        badgeRect: CGRect,
        markerColor: MarkerColor
    ) {
        let cleanComment = annotation.comment.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanComment.isEmpty else { return }
        let clipped = cleanComment.count > 110 ? String(cleanComment.prefix(107)) + "..." : cleanComment
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2.0
        paragraph.lineBreakMode = .byWordWrapping

        let attr = NSMutableAttributedString(
            string: "#\(annotation.pinNumber) ",
            attributes: [
                .font: ReticleTheme.tabularDigits(12, bold: true),
                .foregroundColor: ReticleTheme.strokeNS(for: markerColor, alpha: 1.0),
                .paragraphStyle: paragraph,
            ]
        )
        attr.append(NSAttributedString(
            string: clipped,
            attributes: [
                .font: ReticleTheme.fontRegular(12),
                .foregroundColor: ReticleTheme.primaryInkNS,
                .paragraphStyle: paragraph,
            ]
        ))

        let measured = attr.boundingRect(
            with: NSSize(width: 236.0, height: 42.0),
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        )
        let cardW = min(260.0, ceil(measured.width) + 20.0)
        let cardH = min(56.0, ceil(measured.height) + 12.0)
        let gap: CGFloat = 8.0
        var cardX = badgeRect.maxX + gap
        if cardX + cardW + 8.0 > bounds.maxX {
            cardX = max(8.0, badgeRect.minX - cardW - gap)
        }
        let cardY = min(max(badgeRect.midY - cardH / 2.0, 8.0), max(8.0, bounds.height - cardH - 8.0))
        drawMultilinePreviewCard(in: ctx, rect: CGRect(x: round(cardX), y: round(cardY), width: cardW, height: cardH), attributedText: attr)
    }

    private func drawMultilinePreviewCard(in ctx: CGContext, rect: CGRect, attributedText: NSAttributedString) {
        let radius = ReticleTheme.radiusControl
        ctx.saveGState()
        let shadowOuter = rect.offsetBy(dx: 0, dy: -2.0).insetBy(dx: -1.5, dy: -1.5)
        ctx.addPath(CGPath(roundedRect: shadowOuter, cornerWidth: radius + 1.5, cornerHeight: radius + 1.5, transform: nil))
        ctx.setFillColor(NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.18).cgColor)
        ctx.fillPath()
        let shadowInner = rect.offsetBy(dx: 0, dy: -1.0).insetBy(dx: -0.5, dy: -0.5)
        ctx.addPath(CGPath(roundedRect: shadowInner, cornerWidth: radius + 0.5, cornerHeight: radius + 0.5, transform: nil))
        ctx.setFillColor(NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.26).cgColor)
        ctx.fillPath()
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(NSColor(srgbRed: 20.0 / 255.0, green: 20.0 / 255.0, blue: 23.0 / 255.0, alpha: 0.96).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        let strokeRect = rect.insetBy(dx: 0.5, dy: 0.5)
        ctx.addPath(CGPath(roundedRect: strokeRect, cornerWidth: radius - 0.5, cornerHeight: radius - 0.5, transform: nil))
        ctx.setStrokeColor(ReticleTheme.hairlineNS.cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        let textRect = rect.insetBy(dx: 10.0, dy: 6.0)
        attributedText.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
    }

    private func drawMultiIndexBadge(
        in ctx: CGContext,
        index: Int,
        markerColor: MarkerColor,
        nearLocalRect rect: CGRect
    ) {
        let size: CGFloat = 17.0
        let originX = min(max(rect.minX - 2.0, 4.0), max(4.0, bounds.width - size - 4.0))
        let originY = min(max(rect.maxY - size + 6.0, 4.0), max(4.0, bounds.height - size - 4.0))
        let pillRect = CGRect(x: originX, y: originY, width: size, height: size)

        ctx.saveGState()
        ctx.setFillColor(ReticleTheme.badgeNS(for: markerColor, alpha: 1.0).cgColor)
        ctx.fillEllipse(in: pillRect)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: pillRect.insetBy(dx: 0.75, dy: 0.75))

        let label = "\(index)"
        let font = ReticleTheme.fontBold(index < 10 ? 9.5 : min(8.5, 19 / CGFloat(label.count)))
        let attr = NSAttributedString(string: label, attributes: [
            .font: font,
            .foregroundColor: NSColor.white.cgColor,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): false,
        ])
        let line = CTLineCreateWithAttributedString(attr)
        let glyph = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: pillRect.midX - glyph.midX, y: pillRect.midY - glyph.midY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private func drawMultiLayoutRearrangeOverlay(
        in ctx: CGContext,
        sourceLocals: [CGRect],
        unionSourceLocal: CGRect,
        dxLocal: CGFloat,
        dyLocal: CGFloat,
        markerColor: MarkerColor,
        drawSources: Bool
    ) {
        let strokeCG = ReticleTheme.strokeNS(for: markerColor, alpha: 0.95).cgColor
        let destFillCG = ReticleTheme.badgeNS(for: markerColor, alpha: 0.14).cgColor
        if drawSources {
            for src in sourceLocals {
                drawHighlightBox(
                    in: ctx,
                    rect: src,
                    stroke: ReticleTheme.strokeNS(for: markerColor, alpha: 0.55).cgColor,
                    fill: ReticleTheme.badgeNS(for: markerColor, alpha: 0.05).cgColor,
                    dashed: true,
                    drawTicks: false,
                    lineWidth: 1.4
                )
            }
        }
        for src in sourceLocals {
            let dest = src.offsetBy(dx: dxLocal, dy: dyLocal)
            drawHighlightBox(
                in: ctx,
                rect: dest,
                stroke: strokeCG,
                fill: destFillCG,
                dashed: true,
                drawTicks: true,
                lineWidth: 1.85
            )
        }
        ImageRenderer.drawRearrangeArrow(
            in: ctx,
            from: unionSourceLocal,
            to: unionSourceLocal.offsetBy(dx: dxLocal, dy: dyLocal),
            strokeColor: strokeCG,
            haloColor: ReticleTheme.outerHaloNS.cgColor,
            scale: 1.0
        )
    }

    private func drawFloatingMultiSelectBar(
        in ctx: CGContext,
        selectedCount: Int,
        similarCount: Int,
        unionLocal: CGRect,
        markerColor: MarkerColor
    ) {
        let barH: CGFloat = 34.0
        let btnH: CGFloat = 24.0
        let padX: CGFloat = 10.0
        let gap: CGFloat = 6.0

        let countAttr = NSAttributedString(
            string: "\(selectedCount) selected",
            attributes: [
                .font: ReticleTheme.fontRegular(12),
                .foregroundColor: ReticleTheme.secondaryInkNS,
            ]
        )
        let countSize = countAttr.size()

        let similarAttr: NSAttributedString? = similarCount > 0
            ? NSAttributedString(
                string: "Similar +\(similarCount)",
                attributes: [
                    .font: ReticleTheme.fontBold(11.5),
                    .foregroundColor: ReticleTheme.primaryInkNS,
                ]
            )
            : nil
        let similarSize = similarAttr?.size() ?? .zero
        let similarW: CGFloat = similarAttr != nil ? ceil(similarSize.width) + 16.0 : 0.0

        let commentAttr = NSAttributedString(
            string: "Comment ↩",
            attributes: [
                .font: ReticleTheme.fontBold(11.5),
                .foregroundColor: NSColor.white,
            ]
        )
        let commentSize = commentAttr.size()
        let commentW = ceil(commentSize.width) + 18.0
        let clearW: CGFloat = 24.0

        var totalW = padX + ceil(countSize.width) + gap + commentW + gap + clearW + 6.0
        if similarW > 0 {
            totalW += similarW + gap
        }

        let barX = min(max(unionLocal.midX - totalW / 2.0, 12.0), max(12.0, bounds.width - totalW - 12.0))
        let belowY = unionLocal.minY - barH - 10.0
        let aboveY = unionLocal.maxY + 10.0
        let barY: CGFloat
        if belowY >= 74.0 {
            barY = belowY
        } else if aboveY + barH <= bounds.height - 14.0 {
            barY = aboveY
        } else {
            barY = max(74.0, min(bounds.height - barH - 14.0, unionLocal.minY + 10.0))
        }
        let barRect = CGRect(x: round(barX), y: round(barY), width: ceil(totalW), height: barH)
        let radius = barH / 2.0
        let barPath = CGPath(roundedRect: barRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 16, color: NSColor.black.withAlphaComponent(0.42).cgColor)
        ctx.addPath(barPath)
        ctx.setFillColor(NSColor(srgbRed: 15.0 / 255.0, green: 15.0 / 255.0, blue: 18.0 / 255.0, alpha: 0.96).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(barPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.14).cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        var cursorX = barRect.minX + padX
        let countY = barRect.midY - countSize.height / 2.0
        countAttr.draw(at: NSPoint(x: cursorX, y: countY))
        cursorX += ceil(countSize.width) + gap

        let btnY = barRect.midY - btnH / 2.0
        if let similarAttr, similarW > 0 {
            let simRect = CGRect(x: cursorX, y: btnY, width: similarW, height: btnH)
            let simPath = CGPath(roundedRect: simRect, cornerWidth: btnH / 2.0, cornerHeight: btnH / 2.0, transform: nil)
            ctx.addPath(simPath)
            let alpha: CGFloat = hoveredMultiBarButton == .similar ? 0.18 : 0.10
            ctx.setFillColor(NSColor.white.withAlphaComponent(alpha).cgColor)
            ctx.fillPath()
            similarAttr.draw(at: NSPoint(x: simRect.midX - similarSize.width / 2.0, y: simRect.midY - similarSize.height / 2.0))
            lastMultiSimilarRect = simRect
            cursorX += similarW + gap
        } else {
            lastMultiSimilarRect = nil
        }

        let commentRect = CGRect(x: cursorX, y: btnY, width: commentW, height: btnH)
        let commentPath = CGPath(roundedRect: commentRect, cornerWidth: btnH / 2.0, cornerHeight: btnH / 2.0, transform: nil)
        ctx.addPath(commentPath)
        let commentColor = hoveredMultiBarButton == .comment
            ? ReticleTheme.strokeNS(for: markerColor, alpha: 1.0)
            : ReticleTheme.badgeNS(for: markerColor, alpha: 1.0)
        ctx.setFillColor(commentColor.cgColor)
        ctx.fillPath()
        commentAttr.draw(at: NSPoint(x: commentRect.midX - commentSize.width / 2.0, y: commentRect.midY - commentSize.height / 2.0))
        lastMultiCommentRect = commentRect
        cursorX += commentW + gap

        let clearRect = CGRect(x: cursorX, y: btnY, width: clearW, height: clearW)
        if hoveredMultiBarButton == .clear {
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.14).cgColor)
            ctx.fillEllipse(in: clearRect)
        }
        let cross: CGFloat = 3.5
        ctx.setStrokeColor(ReticleTheme.secondaryInkNS.cgColor)
        ctx.setLineWidth(1.4)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: clearRect.midX - cross, y: clearRect.midY - cross))
        ctx.addLine(to: CGPoint(x: clearRect.midX + cross, y: clearRect.midY + cross))
        ctx.move(to: CGPoint(x: clearRect.midX - cross, y: clearRect.midY + cross))
        ctx.addLine(to: CGPoint(x: clearRect.midX + cross, y: clearRect.midY - cross))
        ctx.strokePath()
        lastMultiClearRect = clearRect
        lastMultiBarBounds = barRect
        ctx.restoreGState()
    }

    private func drawMoveDeltaPill(in ctx: CGContext, dx: Int, dy: Int, count: Int = 1, nearLocalRect rect: CGRect) {
        let dxStr = dx >= 0 ? "+\(dx)" : "\(dx)"
        let dyStr = dy >= 0 ? "+\(dy)" : "\(dy)"
        let title = count > 1 ? "Move \(count)" : "Move"
        let attr = NSMutableAttributedString(
            string: title,
            attributes: [
                .font: ReticleTheme.fontBold(12),
                .foregroundColor: ReticleTheme.primaryInkNS,
            ]
        )
        attr.append(NSAttributedString(
            string: " · \(dxStr), \(dyStr)",
            attributes: [
                .font: ReticleTheme.tabularDigits(12, bold: false),
                .foregroundColor: ReticleTheme.secondaryInkNS,
            ]
        ))
        let size = attr.size()
        let pillW = ceil(size.width) + 18.0
        let pillH: CGFloat = 24.0
        let pillX = min(max(rect.minX, 8.0), max(8.0, bounds.width - pillW - 8.0))
        let pillY = rect.minY >= pillH + 12.0
            ? rect.minY - pillH - 6.0
            : min(bounds.height - pillH - 8.0, rect.maxY + 6.0)
        drawGlassTag(in: ctx, rect: CGRect(x: pillX, y: pillY, width: pillW, height: pillH), attributedText: attr, textSize: size, dotColor: nil)
    }

    static func hoverTagFrame(target: CGRect, preferredWidth: CGFloat, within bounds: CGRect) -> CGRect {
        let visible = bounds.insetBy(dx: 8, dy: 8)
        let width = min(316, preferredWidth, visible.width)
        let height: CGFloat = 26
        let x = min(max(target.minX, visible.minX), visible.maxX - width)
        let below = target.minY - height - 6
        let y = below >= visible.minY ? below : min(visible.maxY - height, target.maxY + 6)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func drawHoverTargetTag(in ctx: CGContext, element: TargetElementMeta, targetRect: CGRect) {
        var primaryParts: [String] = []
        let displayRole = element.role.map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 }

        for raw in [element.label, element.title].compactMap({ $0 }) {
            let clean = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !clean.isEmpty else { continue }
            let short = clean.count > 28 ? String(clean.prefix(27)) + "…" : clean
            primaryParts.append("“\(short)”")
            break
        }
        if primaryParts.isEmpty, let css = element.cssSelector, !css.isEmpty {
            primaryParts.append(css)
        } else if primaryParts.isEmpty, let rawID = element.identifier {
            let cleanID = AXInspector.sanitizeHierarchyIdentifier(rawID)
            if !cleanID.isEmpty {
                primaryParts.append("#\(cleanID)")
            }
        }
        if primaryParts.isEmpty, let displayRole, !displayRole.isEmpty {
            primaryParts.append(displayRole)
        }

        let dimsText = "\(Int(element.screenRect.width.rounded()))×\(Int(element.screenRect.height.rounded()))"
        let attr = NSMutableAttributedString()
        if !primaryParts.isEmpty {
            attr.append(NSAttributedString(
                string: primaryParts.joined(separator: " · "),
                attributes: [
                    .font: ReticleTheme.fontBold(12),
                    .foregroundColor: ReticleTheme.primaryInkNS,
                ]
            ))
            attr.append(NSAttributedString(
                string: " · \(dimsText)",
                attributes: [
                    .font: ReticleTheme.tabularDigits(12, bold: false),
                    .foregroundColor: ReticleTheme.secondaryInkNS,
                ]
            ))
        } else {
            attr.append(NSAttributedString(
                string: dimsText,
                attributes: [
                    .font: ReticleTheme.tabularDigits(12, bold: true),
                    .foregroundColor: ReticleTheme.primaryInkNS,
                ]
            ))
        }

        let size = attr.size()
        let pillRect = Self.hoverTagFrame(target: targetRect, preferredWidth: ceil(size.width) + 18, within: bounds)
        drawGlassTag(in: ctx, rect: pillRect, attributedText: attr, textSize: size, dotColor: nil)
    }

    /// Keep the readout behind the starting edge so it never leads the pointer
    /// across the very pixels the user is trying to measure.
    static func dimensionTagFrame(
        selection: CGRect, start: CGPoint, current: CGPoint, size: CGSize, within bounds: CGRect
    ) -> CGRect {
        let safe = bounds.insetBy(dx: 8, dy: 8)
        let width = min(size.width, safe.width)
        let height = min(size.height, safe.height)
        let rightward = current.x >= start.x
        let downward = current.y <= start.y
        let x = min(max(rightward ? start.x : start.x - width, safe.minX), safe.maxX - width)
        let y = min(max(downward ? start.y - height : start.y, safe.minY), safe.maxY - height)
        let above = CGRect(x: x, y: selection.maxY + 10, width: width, height: height)
        let below = CGRect(x: x, y: selection.minY - 10 - height, width: width, height: height)
        let left = CGRect(x: selection.minX - 10 - width, y: y, width: width, height: height)
        let right = CGRect(x: selection.maxX + 10, y: y, width: width, height: height)
        let choices = [downward ? above : below, rightward ? left : right,
                       downward ? below : above, rightward ? right : left]
        return choices.first(where: safe.contains) ?? CGRect(x: x, y: y, width: width, height: height)
    }

    private func drawDimensionPill(in ctx: CGContext, localRect: CGRect, start: CGPoint, current: CGPoint) {
        let cgRect = localToCGRect(localRect)
        let dims = "\(Int(cgRect.width.rounded()))×\(Int(cgRect.height.rounded()))"
        let coords = " · \(Int(cgRect.x.rounded())), \(Int(cgRect.y.rounded()))"

        let attr = NSMutableAttributedString(
            string: dims,
            attributes: [
                .font: ReticleTheme.tabularDigits(12, bold: true),
                .foregroundColor: ReticleTheme.primaryInkNS,
            ]
        )
        attr.append(NSAttributedString(
            string: coords,
            attributes: [
                .font: ReticleTheme.tabularDigits(12, bold: false),
                .foregroundColor: ReticleTheme.secondaryInkNS,
            ]
        ))

        let size = attr.size()
        let rect = Self.dimensionTagFrame(
            selection: localRect, start: start, current: current,
            size: CGSize(width: ceil(size.width) + 18, height: 24), within: bounds
        )
        drawGlassTag(in: ctx, rect: rect, attributedText: attr, textSize: size, dotColor: nil)
    }

    private func drawStatusBanner(in ctx: CGContext, message: String, tone: BannerTone) {
        let dotColor: NSColor
        switch tone {
        case .neutral:
            dotColor = ReticleTheme.secondaryInkNS
        case .accent:
            dotColor = ReticleTheme.pearlBrightNS
        case .caution:
            dotColor = ReticleTheme.primaryInkNS
        case .danger:
            dotColor = ReticleTheme.dangerNS
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: ReticleTheme.fontRegular(12),
            .foregroundColor: ReticleTheme.primaryInkNS,
        ]
        let attr = NSAttributedString(string: message, attributes: attrs)
        let size = attr.size()
        let dotSpace: CGFloat = 14
        let pillW = min(bounds.width - 32, ceil(size.width) + 22 + dotSpace)
        let pillH: CGFloat = 28
        let pillX = (bounds.width - pillW) / 2.0
        let pillY = max(12.0, bounds.height - pillH - 46.0)
        drawGlassTag(
            in: ctx,
            rect: CGRect(x: pillX, y: pillY, width: pillW, height: pillH),
            attributedText: attr,
            textSize: size,
            dotColor: dotColor.cgColor
        )
    }

    private func drawGlassTag(
        in ctx: CGContext,
        rect: CGRect,
        attributedText: NSAttributedString,
        textSize: CGSize,
        dotColor: CGColor?
    ) {
        let radius = ReticleTheme.radiusControl

        ctx.saveGState()
        let shadowOuter = rect.offsetBy(dx: 0, dy: -2.0).insetBy(dx: -1.5, dy: -1.5)
        ctx.addPath(CGPath(roundedRect: shadowOuter, cornerWidth: radius + 1.5, cornerHeight: radius + 1.5, transform: nil))
        ctx.setFillColor(NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.18).cgColor)
        ctx.fillPath()
        let shadowInner = rect.offsetBy(dx: 0, dy: -1.0).insetBy(dx: -0.5, dy: -0.5)
        ctx.addPath(CGPath(roundedRect: shadowInner, cornerWidth: radius + 0.5, cornerHeight: radius + 0.5, transform: nil))
        ctx.setFillColor(NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.26).cgColor)
        ctx.fillPath()
        let fillPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(fillPath)
        ctx.setFillColor(ReticleTheme.obsidianNS.withAlphaComponent(0.90).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        // Top-lit milled specular hairline gradient
        ctx.saveGState()
        let strokeRect = rect.insetBy(dx: 0.5, dy: 0.5)
        let strokePath = CGPath(
            roundedRect: strokeRect,
            cornerWidth: max(0, radius - 0.5),
            cornerHeight: max(0, radius - 0.5),
            transform: nil
        )
        ctx.addPath(strokePath)
        ctx.setLineWidth(1.0)
        ctx.replacePathWithStrokedPath()
        ctx.clip()

        let space = CGColorSpaceCreateDeviceRGB()
        let gradColors = [
            NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18).cgColor,
            NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.05).cgColor,
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: space, colors: gradColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.midX, y: rect.maxY),
                end: CGPoint(x: rect.midX, y: rect.minY),
                options: []
            )
        }
        ctx.restoreGState()

        let leading: CGFloat = dotColor == nil ? 0 : 14
        let textWidth = max(0, min(textSize.width, rect.width - 18 - leading))
        let start = rect.midX - (textWidth + leading) / 2
        if let dotColor {
            ctx.saveGState()
            ctx.setFillColor(dotColor)
            ctx.fillEllipse(in: CGRect(x: start, y: rect.midY - 3, width: 6, height: 6))
            ctx.restoreGState()
        }
        let origin = NSPoint(x: start + leading, y: rect.midY - textSize.height / 2)
        guard textWidth < textSize.width else {
            attributedText.draw(at: origin)
            return
        }
        let clipped = NSMutableAttributedString(attributedString: attributedText)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        clipped.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: clipped.length))
        clipped.draw(with: NSRect(origin: origin, size: NSSize(width: textWidth, height: ceil(textSize.height))),
                     options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    // MARK: - Coordinate Conversion (Local AppKit <-> Global CG Top-Left)

    private func localToCGPoint(_ local: NSPoint) -> CGPoint {
        let winOrigin = window?.frame.origin ?? .zero
        let globalAppKit = CGPoint(x: winOrigin.x + local.x, y: winOrigin.y + local.y)
        return AXInspector.appKitToCG(point: globalAppKit)
    }

    private func localToCGRect(_ localRect: NSRect) -> RectF {
        let winOrigin = window?.frame.origin ?? .zero
        let globalAppKit = localRect.offsetBy(dx: winOrigin.x, dy: winOrigin.y)
        return AXInspector.appKitToCG(rect: globalAppKit)
    }

    private func cgToLocalPoint(_ cgPoint: CGPoint) -> NSPoint {
        let winOrigin = window?.frame.origin ?? .zero
        let globalAppKit = AXInspector.cgToAppKit(point: cgPoint)
        return NSPoint(x: globalAppKit.x - winOrigin.x, y: globalAppKit.y - winOrigin.y)
    }

    private func cgToLocalRect(_ cgRect: RectF) -> NSRect {
        let winOrigin = window?.frame.origin ?? .zero
        let globalAppKit = AXInspector.cgToAppKit(rect: cgRect)
        let raw = globalAppKit.offsetBy(dx: -winOrigin.x, dy: -winOrigin.y)
        let scale = max(1.0, window?.backingScaleFactor ?? 2.0)
        return NSRect(
            x: (raw.origin.x * scale).rounded() / scale,
            y: (raw.origin.y * scale).rounded() / scale,
            width: (raw.size.width * scale).rounded() / scale,
            height: (raw.size.height * scale).rounded() / scale
        )
    }
}
