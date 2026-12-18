import AppKit
import ReticleCore
import ReticleInspect
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class LiveWheelTests: XCTestCase {
    // Construct an event in memory only. Neither the system event stream nor
    // an event tap participates in these tests.
    @MainActor
    private func wheel(
        at location: CGPoint = CGPoint(x: 240, y: 200),
        dx: Int32 = 0, dy: Int32 = 0,
        phase: CGScrollPhase? = nil,
        momentum: CGMomentumScrollPhase = .none
    ) throws -> NSEvent {
        let cg = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
            wheel1: dy, wheel2: dx, wheel3: 0
        ))
        cg.location = location
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
        return try XCTUnwrap(NSEvent(cgEvent: cg))
    }

    @MainActor
    func testTrackpadYieldsInEveryToolAndCancelsWithoutMovingPins() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        for mode in OverlayMode.allCases where mode != .cursor {
            overlay.setMode(mode)
            host.canvas.scrollWheel(with: try wheel(phase: .mayBegin))
            XCTAssertTrue(host.panel.ignoresMouseEvents, mode.rawValue)
            XCTAssertTrue(overlay.isCapturingInput)
            overlay.observeExternalWheel(try wheel(phase: .cancelled))
            XCTAssertFalse(host.panel.ignoresMouseEvents)
            XCTAssertEqual(overlay.mode, mode)
            XCTAssertFalse(overlay.liveCanvasScrolledSinceCapture)
        }
    }

    @MainActor
    func testTwoFingerContactYieldsBeforeAnyWheelAndReleaseRestoresArea() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let pointer = CGPoint(x: 240, y: host.panel.frame.maxY - 200)
        overlay.setMode(.region)
        XCTAssertTrue(host.canvas.allowedTouchTypes.contains(.indirect))
        overlay.canvasTouchCountChanged(1, pointer: pointer)
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        overlay.canvasTouchCountChanged(2, pointer: pointer)
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        XCTAssertFalse(overlay.liveCanvasScrolledSinceCapture)
        overlay.canvasTouchCountChanged(0, pointer: pointer)
        XCTAssertFalse(host.panel.ignoresMouseEvents)

        overlay.canvasTouchCountChanged(2, pointer: pointer)
        overlay.canvasTouchSequenceCancelled()
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        overlay.observeExternalWheel(try wheel(dy: -24, phase: .began))
        overlay.canvasTouchCountChanged(0, pointer: pointer)
        overlay.observeExternalWheel(try wheel(dy: -10, phase: .changed))
        overlay.observeExternalWheel(try wheel(phase: .ended))
        overlay.observeExternalWheel(try wheel(dy: -2, momentum: .begin))
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift.y, -36)
        XCTAssertEqual(overlay.mode, .region)

        overlay.canvasTouchCountChanged(2, pointer: pointer)
        overlay.canvasTouchSequenceCancelled()
        overlay.checkWheelHandoff(pointerAppKit: pointer, now: ProcessInfo.processInfo.systemUptime + 0.1)
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        overlay.setMode(.cursor)
        XCTAssertFalse(host.canvas.allowedTouchTypes.contains(.indirect))
    }

    @MainActor
    func testOptionYieldsBeforeAFirstTickAndSurvivesMomentumUntilRelease() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        func flags(_ value: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: value,
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: 58))
        }
        overlay.setMode(.layout)
        host.canvas.flagsChanged(with: try flags(.option))
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        overlay.observeExternalWheel(try wheel(dy: 10))
        overlay.observeExternalWheel(try wheel(dy: 7, momentum: .begin))
        overlay.observeExternalWheel(try wheel(momentum: .end))
        overlay.checkWheelHandoff(pointerAppKit: CGPoint(x: 745, y: 170), optionHeld: true, now: .infinity)
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift.y, 17)
        host.canvas.flagsChanged(with: try flags([]))
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        XCTAssertEqual(overlay.mode, .layout)
        overlay.setOptionPassThrough(true)
        overlay.checkWheelHandoff(pointerAppKit: nil, optionHeld: false)
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        overlay.setOptionPassThrough(true)
        overlay.setMode(.region)
        XCTAssertFalse(host.panel.ignoresMouseEvents)
    }

    @MainActor
    func testNoEarlyHandoffDuringDragOrInFrozenCanvas() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let pointer = CGPoint(x: 240, y: host.panel.frame.maxY - 200)
        var drag: RectF?
        host.canvas.onSelection = { drag = $0 }
        host.canvas.beginExternalPointer(atCGPoint: CGPoint(x: 180, y: 150))
        overlay.canvasTouchCountChanged(2, pointer: pointer)
        overlay.setOptionPassThrough(true)
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        host.canvas.endExternalPointer(atCGPoint: CGPoint(x: 260, y: 225), commandHeld: false)
        XCTAssertEqual(drag, RectF(x: 180, y: 150, width: 80, height: 75))
        var session = try XCTUnwrap(overlay.session)
        session.frozen = true
        overlay.configureOffscreenSession(session, canvas: host.panel, mode: .region)
        overlay.setMode(.region)
        overlay.canvasTouchCountChanged(2, pointer: pointer)
        overlay.setOptionPassThrough(true)
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        XCTAssertFalse(host.canvas.allowedTouchTypes.contains(.indirect))
    }

    @MainActor
    func testRestingTwoFingersKeepsHandoffUntilBeganOrCancellation() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let pointer = CGPoint(x: 240, y: host.panel.frame.maxY - 200)
        let contact = try wheel(phase: .mayBegin)
        XCTAssertTrue(contact.phase.contains(.mayBegin))
        host.canvas.scrollWheel(with: contact)
        let start = ProcessInfo.processInfo.systemUptime
        overlay.checkWheelHandoff(pointerAppKit: pointer, now: start + 0.75)
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        overlay.observeExternalWheel(try wheel(phase: .cancelled))
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        XCTAssertFalse(overlay.liveCanvasScrolledSinceCapture)

        host.canvas.scrollWheel(with: contact)
        overlay.checkWheelHandoff(pointerAppKit: pointer, now: start + 2.0)
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        host.canvas.scrollWheel(with: contact)
        overlay.observeExternalWheel(try wheel(dy: -15, phase: .began))
        overlay.observeExternalWheel(try wheel(at: CGPoint(x: 740, y: 200), dy: -9, phase: .changed))
        XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift.y, -24)
        overlay.checkWheelHandoff(pointerAppKit: pointer, now: start + 0.20)
        XCTAssertFalse(host.panel.ignoresMouseEvents)
    }

    @MainActor
    func testMomentumFollowsInitialTargetAndReleasesCanvasForNextAnnotation() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        overlay.setMode(.region)
        host.canvas.scrollWheel(with: try wheel(phase: .mayBegin))
        overlay.observeExternalWheel(try wheel(dy: -15, phase: .began))
        overlay.observeExternalWheel(try wheel(dy: -7, phase: .changed))
        let elsewhere = CGPoint(x: 710, y: 200)
        overlay.observeExternalWheel(try wheel(at: elsewhere, phase: .ended))
        overlay.observeExternalWheel(try wheel(at: elsewhere, dy: -4, momentum: .begin))
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        overlay.observeExternalWheel(try wheel(at: elsewhere, dy: -2, momentum: .continuous))
        overlay.observeExternalWheel(try wheel(at: elsewhere, momentum: .end))
        XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift, CGPoint(x: 0, y: -28))
        XCTAssertEqual(overlay.mode, .region)
        var selection: RectF?
        host.canvas.onSelection = { selection = $0 }
        host.canvas.beginExternalPointer(atCGPoint: CGPoint(x: 180, y: 150))
        host.canvas.scrollWheel(with: try wheel(phase: .mayBegin))
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        host.canvas.endExternalPointer(atCGPoint: CGPoint(x: 260, y: 225), commandHeld: false)
        XCTAssertEqual(selection, RectF(x: 180, y: 150, width: 80, height: 75))
    }

    @MainActor
    func testMomentumSurvivesChangingTheSelectedTool() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let elsewhere = CGPoint(x: 700, y: 200)
        overlay.observeExternalWheel(try wheel(dy: -25, phase: .began))
        overlay.observeExternalWheel(try wheel(phase: .ended))
        overlay.setMode(.text)
        overlay.observeExternalWheel(try wheel(at: elsewhere, dy: -9, momentum: .begin))
        overlay.setMode(.cursor)
        overlay.observeExternalWheel(try wheel(at: elsewhere, dy: -4, momentum: .continuous))
        overlay.observeExternalWheel(try wheel(at: elsewhere, momentum: .end))
        XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift.y, -38)
        XCTAssertTrue(host.panel.ignoresMouseEvents)
    }

    @MainActor
    func testDraggingPointerIntoTargetDoesNotStealAnOutsideScroll() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let elsewhere = CGPoint(x: 700, y: 200)
        overlay.observeExternalWheel(try wheel(at: elsewhere, dy: 15, phase: .began))
        overlay.observeExternalWheel(try wheel(dy: 8, phase: .changed))
        overlay.setMode(.region)
        overlay.observeExternalWheel(try wheel(dy: 3, phase: .changed))
        overlay.observeExternalWheel(try wheel(phase: .ended))
        overlay.observeExternalWheel(try wheel(dy: 2, momentum: .begin))
        overlay.observeExternalWheel(try wheel(momentum: .end))
        XCTAssertFalse(overlay.liveCanvasScrolledSinceCapture)
        overlay.observeExternalWheel(try wheel(dy: -12, phase: .began))
        XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift.y, -12)
    }

    @MainActor
    func testScrollStaysWithTheWindowThatReceivedTheFirstTickEvenForSiblings() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        var page = try XCTUnwrap(overlay.session)
        page.surface.pid = 42
        page.surface.windowID = 81
        page.surface.surfaceKind = .webBrowser
        overlay.configureOffscreenSession(page, canvas: host.panel, mode: .cursor)
        var resolutions = [82, 81, 0]
        overlay.windowNumberBelowCanvas = { point, window in
            XCTAssertTrue(window === host.panel)
            XCTAssertEqual(point, CGPoint(x: 240, y: host.panel.frame.maxY - 200))
            guard !resolutions.isEmpty else { XCTFail("Unnecessary lookup during a gesture"); return 0 }
            return resolutions.removeFirst()
        }
        defer { overlay.windowNumberBelowCanvas = { _, _ in 0 } }
        for expected in [0.0, -30.0, -60.0] {
            overlay.observeExternalWheel(try wheel(dy: -15, phase: .began))
            overlay.observeExternalWheel(try wheel(dy: -8, phase: .changed))
            overlay.observeExternalWheel(try wheel(phase: .ended))
            overlay.observeExternalWheel(try wheel(dy: -7, momentum: .begin))
            overlay.observeExternalWheel(try wheel(momentum: .end))
            XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift.y, expected)
        }
        XCTAssertTrue(resolutions.isEmpty)
    }

    @MainActor
    func testBrowserProbeCannotRenameOrReplaceASessionFromAResourceOrSiblingWindow() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        var page = try XCTUnwrap(overlay.session)
        let bounds = try XCTUnwrap(page.surface.windowBounds)
        page.surface.pid = 42
        page.surface.windowID = 81
        page.surface.surfaceKind = .webBrowser
        page.surface.windowTitle = "Release review"
        overlay.configureOffscreenSession(page, canvas: host.panel, mode: .region)
        let asset = WebAreaAXContext(url: "http://127.0.0.1:8123/review/setup-5-dmg.png", hasWebArea: false)
        let document = WebAreaAXContext(url: "http://127.0.0.1:8123/review/#s9",
                                        pageTitle: "Release review", hasWebArea: true)
        overlay.windowNumberBelowCanvas = { _, _ in 81 }
        overlay.applyBrowserProbe(asset, windowTitle: "Disk image", windowBounds: bounds)
        XCTAssertEqual(overlay.session?.surface, page.surface)
        overlay.windowNumberBelowCanvas = { _, _ in 82 }
        overlay.applyBrowserProbe(document, windowTitle: page.surface.windowTitle, windowBounds: bounds)
        XCTAssertEqual(overlay.session?.surface, page.surface)
        overlay.windowNumberBelowCanvas = { _, _ in 81 }
        overlay.applyBrowserProbe(document, windowTitle: page.surface.windowTitle, windowBounds: bounds)
        XCTAssertEqual(overlay.session?.surface.web?.url, document.url)
        XCTAssertEqual(overlay.session?.id, page.id)
        let other = WebAreaAXContext(url: "https://example.test/other", hasWebArea: true)
        overlay.windowNumberBelowCanvas = { _, _ in 82 }
        overlay.applyBrowserProbe(other, windowTitle: "Another page", windowBounds: bounds)
        XCTAssertEqual(overlay.session?.surface.web?.url, document.url)
        XCTAssertEqual(overlay.session?.id, page.id)
        overlay.windowNumberBelowCanvas = { _, _ in 81 }
        overlay.applyBrowserProbe(other, windowTitle: "Another page", windowBounds: bounds)
        XCTAssertEqual(overlay.session?.surface.web?.url, other.url)
        XCTAssertNotEqual(overlay.session?.id, page.id)
    }

    @MainActor
    func testCanvasCapturingWholeGestureExplainsHowToYieldWithoutMovingAPin() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        host.canvas.scrollWheel(with: try wheel(dy: -10, phase: .began))
        XCTAssertNil(overlay.statusBannerMessage)
        host.canvas.scrollWheel(with: try wheel(dy: -12, phase: .changed))
        XCTAssertTrue(try XCTUnwrap(overlay.statusBannerMessage).contains("⌥"))
        XCTAssertFalse(overlay.liveCanvasScrolledSinceCapture)
        XCTAssertEqual(overlay.mode, .region)
        overlay.dismissOverlay()
    }

    @MainActor
    func testInterruptedPointerCanYieldToScrollThenMakeANewSelection() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        var selections: [RectF] = []
        host.canvas.onSelection = { selections.append($0) }
        host.canvas.beginExternalPointer(atCGPoint: CGPoint(x: 180, y: 110))
        host.canvas.updateExternalPointer(atCGPoint: CGPoint(x: 240, y: 180))
        XCTAssertTrue(host.canvas.isTrackingPointer)
        overlay.cancelInterruptedPointer()
        XCTAssertFalse(host.canvas.isTrackingPointer)
        host.canvas.endExternalPointer(atCGPoint: CGPoint(x: 265, y: 200), commandHeld: false)
        XCTAssertTrue(selections.isEmpty)
        host.canvas.scrollWheel(with: try wheel(phase: .mayBegin))
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        overlay.observeExternalWheel(try wheel(phase: .cancelled))
        host.canvas.beginExternalPointer(atCGPoint: CGPoint(x: 220, y: 120))
        host.canvas.endExternalPointer(atCGPoint: CGPoint(x: 280, y: 200), commandHeld: false)
        XCTAssertEqual(selections, [RectF(x: 220, y: 120, width: 60, height: 80)])
    }

    @MainActor
    func testInstallerAreaFollowsWebPageOffscreenAndBackThroughMomentum() async throws {
        // Measured installer arrow in a 1200 × 800 browser viewport at 2x.
        // Both Chrome and WebKit return these positions rounded to a point.
        let viewport = RectF(x: 0, y: 0, width: 1200, height: 800)
        let area = RectF(x: 578, y: 406, width: 44, height: 44)
        let surface = TargetSurfaceContext(surfaceKind: .webBrowser, appName: "Browser", windowBounds: viewport)
        let pin = Annotation(pinNumber: 1, sessionId: "review", kind: .region, comment: "Arrow", bounds: area)
        let page = AnnotationSession(id: "review", title: "Installer", surface: surface, annotations: [pin], frozen: false)
        let host = try OffscreenSession(size: NSSize(width: 1200, height: 800), viewport: viewport)
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let pointer = CGPoint(x: 600, y: 384)
        let down: [Int32] = [14, 36, 89, 101, 110, 72, 48, 20, 8, 2]
        let measuredY: [Double] = [406, 392, 356, 267, 166, 56, -16, -64, -84, -92, -94]
        for mode in OverlayMode.allCases {
            overlay.configureOffscreenSession(page, canvas: host.panel, mode: .region)
            overlay.setMode(mode)
            XCTAssertFalse(overlay.hasActiveMouseTap)
            let hit = host.canvas.pinHitRectCG(for: try XCTUnwrap(overlay.projectedAnnotationsForActiveCanvas().first))
            for returning in [false, true] {
                let deltas = returning ? Array(down.reversed()) : down.map { -$0 }
                if mode != .cursor {
                    host.canvas.scrollWheel(with: try wheel(at: pointer, phase: .mayBegin))
                    XCTAssertTrue(host.panel.ignoresMouseEvents)
                }
                for (i, delta) in deltas.enumerated() {
                    if i == 5 { overlay.observeExternalWheel(try wheel(at: pointer, phase: .ended)) }
                    overlay.observeExternalWheel(try wheel(
                        at: pointer, dy: delta,
                        phase: i < 5 ? (i == 0 ? .began : .changed) : nil,
                        momentum: i < 5 ? .none : (i == 5 ? .begin : .continuous)
                    ))
                    let item = try XCTUnwrap(overlay.projectedAnnotationsForActiveCanvas().first)
                    let y = measuredY[returning ? down.count - 1 - i : i + 1]
                    XCTAssertEqual(item.bounds.y, y)
                    XCTAssertEqual(item.bounds.x, area.x)
                    XCTAssertEqual(overlay.mode, mode)
                    if y + area.height < 0 { XCTAssertFalse(overlay.shouldDisplayAnnotationOnActiveCanvas(pin)) }
                }
                overlay.observeExternalWheel(try wheel(at: pointer, momentum: .end))
                XCTAssertEqual(host.panel.ignoresMouseEvents, mode == .cursor)
            }
            let returned = try XCTUnwrap(overlay.projectedAnnotationsForActiveCanvas().first)
            XCTAssertEqual(returned.bounds, area)
            XCTAssertEqual(host.canvas.pinHitRectCG(for: returned), hit)
            XCTAssertEqual(overlay.session?.annotations.first?.bounds, area)
        }
    }

    @MainActor
    func testFirstLocalTickDoesNotCountAndIdleReturnsClickCapture() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        host.canvas.scrollWheel(with: try wheel(dy: -10))
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        XCTAssertFalse(host.coordinator.liveCanvasScrolledSinceCapture)
        host.coordinator.observeExternalWheel(try wheel(dx: 20))
        XCTAssertEqual(host.coordinator.scrollVerificationDiagnostics().contentShift, CGPoint(x: 20, y: 0))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(host.panel.ignoresMouseEvents)
    }

    @MainActor
    func testMovingPointerOrRemovingMonitorReclaimsClicksImmediately() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let origin = CGPoint(x: 240, y: 200)
        let appKitY = host.panel.frame.maxY - origin.y
        host.canvas.scrollWheel(with: try wheel(at: origin, phase: .mayBegin))
        overlay.checkWheelHandoff(pointerAppKit: CGPoint(x: 241, y: appKitY))
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        overlay.checkWheelHandoff(pointerAppKit: CGPoint(x: 256, y: appKitY))
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        host.canvas.scrollWheel(with: try wheel(dy: -12))
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        overlay.removeLiveWheelMonitor()
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        XCTAssertEqual(overlay.mode, .region)
        XCTAssertFalse(overlay.liveCanvasScrolledSinceCapture)
    }

    @MainActor
    func testChangingToolOrDismissingCancelsHandoffAndKeepsInteractTransparent() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        host.canvas.scrollWheel(with: try wheel(dy: 10, phase: .began))
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        overlay.setMode(.text)
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        host.canvas.scrollWheel(with: try wheel(phase: .mayBegin))
        overlay.setMode(.cursor)
        overlay.observeExternalWheel(try wheel(dy: -13))
        XCTAssertEqual(overlay.scrollVerificationDiagnostics().contentShift.y, -13)
        overlay.removeLiveWheelMonitor()
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        overlay.dismissOverlay()
        overlay.observeExternalWheel(try wheel(dy: 90))
        XCTAssertFalse(overlay.liveCanvasScrolledSinceCapture)
    }

    @MainActor
    func testUnrelatedWindowAndFrozenSessionIgnoreWheel() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let outside = try wheel(at: CGPoint(x: 700, y: 240), dy: -11)
        host.canvas.scrollWheel(with: outside)
        overlay.observeExternalWheel(outside)
        overlay.observeExternalWheel(try wheel(dy: -3, momentum: .begin))
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        XCTAssertFalse(overlay.liveCanvasScrolledSinceCapture)
        var snapshot = try XCTUnwrap(overlay.session)
        snapshot.frozen = true
        overlay.configureOffscreenSession(snapshot, canvas: host.panel, mode: .region)
        host.canvas.scrollWheel(with: try wheel(phase: .mayBegin))
        overlay.observeExternalWheel(try wheel(dy: -10))
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        XCTAssertFalse(overlay.liveCanvasScrolledSinceCapture)
    }
}
