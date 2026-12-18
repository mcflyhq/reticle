import AppKit
import ReticleCore
import ReticleInspect
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

@MainActor
private final class RedrawProbe: OverlayCanvasView {
    private(set) var fullRedraws = 0
    override var needsDisplay: Bool {
        didSet { if needsDisplay { fullRedraws += 1 } }
    }
}

final class CanvasTests: XCTestCase {
    @MainActor
    func testToolsAndInteractTrackPinHighlightAndDraftWithoutAccessibility() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let view = RectF(x: 100, y: 40, width: 520, height: 480)
        let web = RectF(x: 100, y: 110, width: 520, height: 410)
        let surface = TargetSurfaceContext(surfaceKind: .webBrowser, appName: "Mock", windowBounds: view)
        let capture = CaptureSessionBootstrap(
            surface: surface, frozenImage: nil, displayID: 1, displayBounds: view,
            imageOriginPoints: .zero, displayScale: 1,
            warmUp: AXWarmUpSnapshot(pid: 42, webArea: WebAreaAXContext(hasWebArea: true, frame: web)),
            permissions: .init(screenRecording: false, accessibility: false),
            captureError: .permissionDenied, activationDurationMs: 0
        )
        let region = RectF(x: 180, y: 280, width: 92, height: 52)
        let line = RectF(x: 186, y: 294, width: 72, height: 14)
        let proposed = RectF(x: 350, y: 300, width: 92, height: 52)
        let targets = [TargetElementMeta(role: "AXButton", screenRect: region)]
        let pin = Annotation(pinNumber: 1, sessionId: "page", kind: .region, comment: "Adjust",
                             bounds: region, targets: targets, textLineBounds: [line], proposedBounds: proposed)
        let draft = AnnotationDraft(kind: .textSelection, bounds: region, targets: targets,
                                    textLineBounds: [line], proposedBounds: proposed, surface: surface)
        var session = AnnotationSession(id: "page", title: "Test", surface: surface, annotations: [pin], frozen: false)
        let point = CGPoint(x: 220, y: 288)
        for mode in OverlayMode.allCases {
            overlay.configureOffscreenSession(session, canvas: host.panel, mode: mode, draft: draft, capture: capture)
            XCTAssertFalse(overlay.hasActiveMouseTap)
            let original = try XCTUnwrap(overlay.projectedAnnotationsForActiveCanvas().first)
            let hit = host.canvas.pinHitRectCG(for: original)
            overlay.injectLiveWheelTickForTesting(at: CGPoint(x: 720, y: 220), dx: 0, dy: -75)
            overlay.injectLiveWheelTickForTesting(at: CGPoint(x: 220, y: 70), dx: 0, dy: -75)
            overlay.injectLiveWheelTickForTesting(at: point, dx: 0, dy: 0)
            XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift, .zero)
            var dy = 0.0
            for delta in [-40.0, -220.0, 220.0, 40.0] {
                dy += delta
                overlay.injectLiveWheelTickForTesting(at: point, dx: 0.3, dy: delta)
                XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift, CGPoint(x: 0, y: dy))
                let item = try XCTUnwrap(overlay.projectedAnnotationsForActiveCanvas().first)
                let pending = try XCTUnwrap(overlay.projectedPendingDraftForActiveCanvas())
                XCTAssertEqual(item.bounds, TargetPipeline.offsetRect(region, dx: 0, dy: dy))
                XCTAssertEqual(item.targetRects.first, item.bounds)
                XCTAssertEqual(item.textLineBounds?.first, TargetPipeline.offsetRect(line, dx: 0, dy: dy))
                XCTAssertEqual(item.proposedBounds, TargetPipeline.offsetRect(proposed, dx: 0, dy: dy))
                XCTAssertEqual(pending.bounds, item.bounds)
                XCTAssertEqual(pending.textLineBounds, item.textLineBounds)
                XCTAssertEqual(pending.proposedBounds, item.proposedBounds)
                XCTAssertEqual(pending.targetRects, item.targetRects)
                XCTAssertEqual(item.visibility, dy == -260 ? .scrolledAbove(distance: 38) : .visible)
                XCTAssertEqual(pending.visibility, item.visibility)
                XCTAssertEqual(overlay.shouldDisplayAnnotationOnActiveCanvas(pin), item.visibility == .visible)
                if dy == -40 {
                    XCTAssertEqual(host.canvas.pinHitRectCG(for: item), hit.offsetBy(dx: 0, dy: dy))
                }
            }
            XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift, .zero)
            XCTAssertEqual(host.canvas.pinHitRectCG(for: try XCTUnwrap(overlay.projectedAnnotationsForActiveCanvas().first)), hit)
            XCTAssertEqual(overlay.mode, mode)
            XCTAssertEqual(overlay.session?.annotations.first?.bounds, region)
        }
        session.frozen = true
        overlay.configureOffscreenSession(session, canvas: host.panel, mode: .region, draft: draft)
        overlay.injectLiveWheelTickForTesting(at: point, dx: 0, dy: -100)
        XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift, .zero)
        XCTAssertEqual(overlay.projectedAnnotationsForActiveCanvas().first?.bounds, region)
        XCTAssertEqual(overlay.projectedPendingDraftForActiveCanvas()?.bounds, region)
    }

    @MainActor
    func testViewportRecoveryWithoutWheelPreservesRealDeltasAndRecognizesSameAndOlderFrames() async throws {
        // A static header and sidebar surround a vertically translated document.
        // Render synthetic pixels in top-left order through the real signature path.
        let view = RectF(x: 0, y: 0, width: 96, height: 60)
        let surface = TargetSurfaceContext(surfaceKind: .webBrowser, appName: "Mock", windowBounds: view)
        func frame(_ offset: Int, accessibility: Bool) throws -> CaptureSessionBootstrap {
            var pixels = [UInt8]()
            for row in 0..<60 {
                for x in 0..<96 {
                    let y = row < 6 || x < 17 ? row : row - offset
                    pixels.append(UInt8(truncatingIfNeeded: (x * 53 + y * y * 17 + x * y * 29) ^ (y * 71)))
                }
            }
            let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
            let image = try XCTUnwrap(CGImage(
                width: 96, height: 60, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 96,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
            return CaptureSessionBootstrap(
                surface: surface, frozenImage: SendableCGImage(image), displayID: 1, displayBounds: view,
                imageOriginPoints: .zero, displayScale: 1, warmUp: nil,
                permissions: .init(screenRecording: true, accessibility: accessibility), captureError: nil,
                activationDurationMs: 0
            )
        }
        func signature(_ frame: CaptureSessionBootstrap) throws -> [UInt8] {
            let image = try XCTUnwrap(frame.frozenImage)
            return try XCTUnwrap(ImageRenderer.lumaSignature(of: image.cgImage, cropBounds: view,
                                                              imageOriginPoints: .zero, displayScale: 1))
        }
        let pin = Annotation(pinNumber: 1, sessionId: "page", kind: .region, comment: "Adjust",
                             bounds: RectF(x: 25, y: 20, width: 14, height: 10))
        let page = AnnotationSession(id: "page", title: "Test", surface: surface, annotations: [pin], frozen: false)
        let point = CGPoint(x: 40, y: 28)
        for accessibility in [false, true] {
            let host = try OffscreenSession()
            addTeardownBlock { try await host.close() }
            let overlay = host.coordinator
            let initial = try frame(0, accessibility: accessibility)
            let initialSig = try signature(initial)
            overlay.configureOffscreenSession(page, canvas: host.panel, mode: .cursor, capture: initial)
            let originalFrame = try XCTUnwrap(overlay.currentFrameID)
            var animated = initialSig
            for i in 0..<130 { animated[i] ^= 0xff }
            await overlay.reconcileViewportSignature(animated, height: view.height)
            XCTAssertEqual(overlay.projectedAnnotationsForActiveCanvas().first?.bounds, pin.bounds)
            XCTAssertFalse(overlay.liveCanvasScrolledSinceCapture)
            for offset in [-1, -24, -24, 21, 1, 0] {
                let sig = try signature(frame(offset, accessibility: accessibility))
                await overlay.reconcileViewportSignature(sig, height: view.height)
                XCTAssertEqual(overlay.projectedAnnotationsForActiveCanvas().first?.bounds.y, pin.bounds.y + Double(offset))
            }
            let second = try frame(-5, accessibility: accessibility)
            let secondSig = try signature(second)
            overlay.injectLiveWheelTickForTesting(at: point, dx: 0, dy: -5.25)
            await overlay.reconcileViewportSignature(secondSig, height: view.height)
            XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift.y, -5.25)
            // The browser can scroll farther than the wheel event we saw.
            // A large, unambiguous displacement overrides that partial reading.
            let far = try signature(frame(-24, accessibility: accessibility))
            await overlay.reconcileViewportSignature(far, height: view.height)
            XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift.y, -24)
            await overlay.reconcileViewportSignature(far, height: view.height)
            XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift.y, -24)
            await overlay.reconcileViewportSignature(initialSig, height: view.height)
            overlay.injectLiveWheelTickForTesting(at: point, dx: 0, dy: -5.25)
            let current = try XCTUnwrap(overlay.session)
            overlay.configureOffscreenSession(current, canvas: host.panel, mode: .region, capture: second)
            XCTAssertNotEqual(overlay.currentFrameID, originalFrame)
            overlay.injectLiveWheelTickForTesting(at: point, dx: 0, dy: -35)
            await overlay.reconcileViewportSignature(secondSig, height: view.height)
            XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift.y, -5.25)
            await overlay.reconcileViewportSignature(initialSig, height: view.height)
            XCTAssertEqual(overlay.currentFrameID, originalFrame)
            XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift, .zero)
            XCTAssertFalse(overlay.liveCanvasScrolledSinceCapture)

            // A new session can reuse a saved frame by its content hash
            // before a wheel event has established a shift baseline.
            let resumed = try OffscreenSession()
            addTeardownBlock { try await resumed.close() }
            var stored = try XCTUnwrap(overlay.session)
            let file = resumed.directory.appendingPathComponent("saved.png")
            try FileManager.default.createDirectory(at: resumed.directory, withIntermediateDirectories: true)
            try Data().write(to: file)
            let index = try XCTUnwrap(stored.frames?.firstIndex { $0.id == originalFrame })
            stored.frames?[index].rawImagePath = file.path
            resumed.coordinator.configureOffscreenSession(stored, canvas: resumed.panel, mode: .region, capture: initial)
            XCTAssertEqual(resumed.coordinator.currentFrameID, originalFrame)
            await resumed.coordinator.reconcileViewportSignature(far, height: view.height)
            XCTAssertEqual(resumed.coordinator.scrollVerificationDiagnostics().contentShift.y, -24)
        }
    }

    func testAmbiguousRepeatingRowsAreNotScrollEvidence() {
        let stripes = (0..<(96 * 60)).map { UInt8(($0 / 96) % 2 == 0 ? 240 : 12) }
        let shifted = Array(stripes.dropFirst(96)) + Array(stripes.prefix(96))
        XCTAssertNil(OverlayCoordinator.verticalScrollRows(from: stripes, to: shifted))
    }

    @MainActor
    func testNestedScrollAreaWithoutOffsetsUsesItsParentAndLeavesOtherPaneAndHeaderStill() async throws {
        let positions = [CGPoint(x: 160, y: 220), CGPoint(x: 380, y: 230), CGPoint(x: 160, y: 52)]
        let pins = positions.enumerated().map { index, point in
            Annotation(pinNumber: index + 1, sessionId: "offline", kind: .region, comment: "Item",
                       bounds: RectF(x: point.x, y: point.y, width: 35, height: 14))
        }
        let host = try OffscreenSession(annotations: pins)
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let left = RectF(x: 60, y: 40, width: 240, height: 420)
        let right = RectF(x: 300, y: 40, width: 280, height: 420)
        let inner = RectF(x: 110, y: 150, width: 140, height: 170)
        overlay.bindMissingAnnotationScrollStates(using: [
            "left": .init(id: "left", rawFrame: left, effectiveViewport: .init(x: 60, y: 84, width: 240, height: 376),
                          contentSize: .init(width: 240, height: 1000), scrollOffset: .zero),
            "right": .init(id: "right", rawFrame: right, effectiveViewport: right,
                           contentSize: .init(width: 280, height: 1200), scrollOffset: .zero),
            "inner": .init(id: "inner", rawFrame: inner, effectiveViewport: inner, contentSize: nil, scrollOffset: nil)
        ])
        overlay.injectLiveWheelTickForTesting(at: positions[2], dx: 0, dy: -45)
        XCTAssertEqual(overlay.projectedAnnotationsForActiveCanvas().map { $0.bounds.y }, [220, 230, 52])
        overlay.injectLiveWheelTickForTesting(at: positions[0], dx: 0, dy: -80)
        XCTAssertEqual(overlay.projectedAnnotationsForActiveCanvas().map { $0.bounds.y }, [140, 230, 52])
        overlay.injectLiveWheelTickForTesting(at: positions[1], dx: 0, dy: -52)
        XCTAssertEqual(overlay.projectedAnnotationsForActiveCanvas().map { $0.bounds.y }, [140, 178, 52])
        overlay.injectLiveWheelTickForTesting(at: positions[0], dx: 0, dy: 110)
        XCTAssertEqual(overlay.projectedAnnotationsForActiveCanvas().map { $0.bounds.y }, [220, 178, 52])
    }

    @MainActor
    func testReadoutStaysBehindThePointerWhenSelectingFromAnyCorner() {
        let screen = CGRect(x: 0, y: 0, width: 864, height: 540)
        let intended = CGRect(x: 670, y: 359, width: 92, height: 34)
        for directionX in [-1.0, 1.0] {
            for directionY in [-1.0, 1.0] {
                let start = CGPoint(x: directionX > 0 ? intended.minX : intended.maxX,
                                    y: directionY > 0 ? intended.minY : intended.maxY)
                for step in 1...16 {
                    let progress = Double(step) / 16
                    let point = CGPoint(x: start.x + directionX * progress * intended.width,
                                        y: start.y + directionY * progress * intended.height)
                    let selection = CGRect(x: min(start.x, point.x), y: min(start.y, point.y),
                                           width: abs(start.x - point.x), height: abs(start.y - point.y))
                    let label = OverlayCanvasView.dimensionTagFrame(
                        selection: selection, start: start, current: point,
                        size: CGSize(width: 118, height: 24), within: screen
                    )
                    XCTAssertTrue(screen.contains(label))
                    XCTAssertFalse(label.intersects(intended))
                }
            }
        }
    }

    @MainActor
    func testSelectionThresholdsAndEdgePlacement() {
        for mode in OverlayMode.allCases {
            XCTAssertTrue(OverlayCanvasView.crossedDragThreshold(from: .zero, to: CGPoint(x: 6, y: 0), mode: mode))
            XCTAssertFalse(OverlayCanvasView.crossedDragThreshold(from: .zero, to: CGPoint(x: 3, y: 1), mode: mode))
            XCTAssertEqual(OverlayCanvasView.crossedDragThreshold(from: .zero, to: CGPoint(x: -4, y: 1), mode: mode), mode == .text)
        }
        let viewport = CGRect(x: 100, y: 100, width: 400, height: 270)
        for x in stride(from: 100, through: 499, by: 25) {
            for y in stride(from: 100, through: 369, by: 18) {
                let target = CGRect(x: x, y: y, width: 80, height: 40)
                let badge = OverlayCanvasView.badgeRect(target: target, group: [], viewport: viewport)
                XCTAssertTrue(viewport.contains(badge))
                XCTAssertEqual(badge.size, CGSize(width: 24, height: 24))
                let tag = OverlayCanvasView.hoverTagFrame(target: target, preferredWidth: 800, within: viewport)
                XCTAssertTrue(viewport.contains(tag))
            }
        }
    }

    @MainActor
    func testBadgeDrawingHitTestingAndAccessibilityAgree() async throws {
        let group = Annotation(
            id: "group", pinNumber: 17, sessionId: "offline", kind: .multiElement, comment: "Correct the heights",
            bounds: RectF(x: 100, y: 41, width: 300, height: 290), targets: [
                TargetElementMeta(role: "AXButton", screenRect: RectF(x: 350, y: 41, width: 50, height: 44)),
                TargetElementMeta(role: "AXButton", screenRect: RectF(x: 100, y: 300, width: 50, height: 31)),
            ]
        )
        let dismissed = Annotation(
            id: "old", pinNumber: 18, sessionId: "offline", kind: .element, status: .dismissed,
            comment: "Previous revision", bounds: RectF(x: 180, y: 230, width: 50, height: 31)
        )
        let host = try OffscreenSession(annotations: [group, dismissed])
        addTeardownBlock { try await host.close() }
        let canvas = host.canvas
        let coordinator = host.coordinator
        XCTAssertEqual(coordinator.copyablePinCount, 1)
        // Exercise the AX bridge in isolation so activation can't order a live panel.
        var invoked = false
        let action = CanvasAction {
            invoked = true
            return true
        }
        XCTAssertTrue(action.accessibilityPerformPress())
        XCTAssertTrue(invoked)
        canvas.updateExternalHover(atCGPoint: CGPoint(x: 435, y: 310))
        let guides = try XCTUnwrap(canvas.layer?.sublayers).filter { !$0.isHidden }
        XCTAssertTrue(guides.contains { $0.frame.width == 38 && $0.frame.height <= 3 })
        XCTAssertTrue(guides.contains { $0.frame.height == 38 && $0.frame.width <= 3 })
        let items = coordinator.projectedAnnotationsForActiveCanvas()
        XCTAssertEqual(items.count, 2)
        let children = try XCTUnwrap(canvas.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertEqual(children.count, items.count)
        for (child, item) in zip(children, items) {
            let hit = canvas.pinHitRectCG(for: item)
            if item.annotation.id == group.id { XCTAssertGreaterThan(hit.minX, 340) }
            XCTAssertTrue(try XCTUnwrap(item.viewport).cgRect.contains(hit))
            canvas.updateExternalHover(atCGPoint: CGPoint(x: hit.midX, y: hit.midY))
            XCTAssertEqual(coordinator.hoveredPinAnnotationID, item.annotation.id)
            XCTAssertEqual(child.accessibilityRole(), .button)
            XCTAssertTrue(child.accessibilityLabel()?.contains("\(item.annotation.pinNumber)") == true)
            let frame = child.accessibilityFrameInParentSpace()
            XCTAssertEqual(frame.size, hit.size)
            XCTAssertEqual(frame.minX, hit.minX, accuracy: 0.5)
            XCTAssertEqual(frame.maxY, canvas.bounds.height - hit.minY, accuracy: 0.5)
            XCTAssertTrue(canvas.accessibilityChildren()?.contains { $0 as? NSAccessibilityElement === child } == true)
        }
        // A stale AX reference must never open a different pin after removal.
        var empty = try XCTUnwrap(coordinator.session)
        empty.annotations = []
        coordinator.configureOffscreenSession(empty, canvas: host.panel, mode: .region)
        XCTAssertFalse(try XCTUnwrap(children.first).accessibilityPerformPress())
    }

    @MainActor
    func testRegionPointerLeavesBackgroundIntactUntilDrag() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let canvas = RedrawProbe(frame: host.canvas.bounds, coordinator: host.coordinator)
        host.panel.contentView = canvas
        host.panel.layoutIfNeeded()
        let baseline = canvas.fullRedraws
        for i in 0..<1_000 {
            canvas.updateExternalHover(atCGPoint: CGPoint(x: 91 + i % 387, y: 415))
        }
        XCTAssertEqual(canvas.fullRedraws, baseline)
        let guides = try XCTUnwrap(canvas.layer?.sublayers).filter { !$0.isHidden }
        XCTAssertTrue(guides.contains { $0.frame.width == canvas.bounds.width && $0.frame.height <= 3 })
        XCTAssertTrue(guides.contains { $0.frame.height == canvas.bounds.height && $0.frame.width <= 3 })

        var selections: [RectF] = []
        canvas.onSelection = { selections.append($0) }
        canvas.beginExternalPointer(atCGPoint: CGPoint(x: 150, y: 230))
        canvas.updateExternalPointer(atCGPoint: CGPoint(x: 154, y: 230))
        XCTAssertEqual(canvas.fullRedraws, baseline)
        canvas.updateExternalPointer(atCGPoint: CGPoint(x: 160, y: 240))
        XCTAssertGreaterThan(canvas.fullRedraws, baseline)
        XCTAssertTrue(guides.allSatisfy(\.isHidden))
        canvas.endExternalPointer(atCGPoint: CGPoint(x: 180, y: 260), commandHeld: false)
        // Replay in reverse with no intermediate mouseDragged samples.
        canvas.beginExternalPointer(atCGPoint: CGPoint(x: 180, y: 260))
        canvas.endExternalPointer(atCGPoint: CGPoint(x: 150, y: 230), commandHeld: false)
        XCTAssertEqual(selections, Array(repeating: RectF(x: 150, y: 230, width: 30, height: 30), count: 2))
    }
}
