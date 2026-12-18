import AppKit
import ReticleCore
import ReticleInspect
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class OverlayInputAccessTests: XCTestCase {
    func testPointerPermissionDoesNotRequireControlInspectionOrKeyboardMonitoring() {
        for post in [false, true] {
            let access = OverlayInputAccess(
                accessibility: false, canPost: { post },
                canListen: { XCTFail("Keyboard permission checked without AX"); return true }
            )
            XCTAssertEqual(access.canFilterEvents, post)
            XCTAssertFalse(access.canMonitorKeys)
            XCTAssertEqual(access.eventMask, post ? 0x40007e : 0)
            XCTAssertFalse(access.updating(.init(screenRecording: true, accessibility: true)).accessibility)
        }
    }

    func testTrustedAppRequiresEachEventPrivilegeSeparately() {
        for post in [false, true] {
            for listen in [false, true] {
                let access = OverlayInputAccess(accessibility: true, canPost: { post }, canListen: { listen })
                XCTAssertEqual(access.canFilterEvents, post)
                XCTAssertEqual(access.canMonitorKeys, listen)
                XCTAssertEqual(access.eventMask & (1 << CGEventType.keyDown.rawValue) != 0, listen && post)
                XCTAssertEqual(access.eventMask & (1 << CGEventType.scrollWheel.rawValue) != 0, post)
            }
        }
    }

    func testRejectedKeyboardTapFallsBackToPointerAndScrollOnlyWhenPermitted() throws {
        let trusted = OverlayInputAccess(accessibility: true, canPost: { true }, canListen: { true })
        let pointer = OverlayInputAccess(accessibility: true, canPost: { true }, canListen: { false })
        let denied = OverlayInputAccess(accessibility: true, canPost: { false }, canListen: { true })
        var calls: [CGEventMask] = []
        func create(_ mask: CGEventMask) -> Int? {
            calls.append(mask)
            return mask == pointer.eventMask ? 42 : nil
        }
        XCTAssertNil(denied.openTap(create))
        XCTAssertTrue(calls.isEmpty)
        let fallback = try XCTUnwrap(trusted.openTap(create))
        XCTAssertEqual(calls, [trusted.eventMask, pointer.eventMask])
        XCTAssertEqual(fallback.port, 42)
        XCTAssertFalse(fallback.includesKeys)
        XCTAssertNotEqual(pointer.eventMask & (1 << CGEventType.scrollWheel.rawValue), 0)
        calls.removeAll()
        let first = try XCTUnwrap(trusted.openTap { mask in calls.append(mask); return 5 })
        XCTAssertEqual(calls, [trusted.eventMask])
        XCTAssertTrue(first.includesKeys)
        calls.removeAll()
        XCTAssertNil(pointer.openTap { mask -> Int? in calls.append(mask); return nil })
        XCTAssertEqual(calls, [pointer.eventMask])
    }

    func testNewAccessibilityGrantCanRestoreAMissingPointerTapWithoutKeyAccess() {
        let before = OverlayInputAccess(accessibility: false, canPost: { true }, canListen: { false })
        let after = OverlayInputAccess(accessibility: true, canPost: { true }, canListen: { false })
        let denied = OverlayInputAccess(accessibility: true, canPost: { false }, canListen: { false })
        XCTAssertEqual(before.eventMask, after.eventMask)
        XCTAssertTrue(after.needsNewTap(after: before, missing: true))
        XCTAssertFalse(after.needsNewTap(after: before, missing: false))
        XCTAssertFalse(after.needsNewTap(after: after, missing: true))
        XCTAssertFalse(denied.needsNewTap(after: denied, missing: true))
        XCTAssertTrue(denied.needsNewTap(after: after, missing: false))
    }

    @MainActor
    func testLiveGrantChangesPreserveToolAndScreenCaptureRefusal() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let page = try XCTUnwrap(overlay.session)
        let bounds = try XCTUnwrap(page.surface.windowBounds)
        let capture = CaptureSessionBootstrap(
            surface: page.surface, frozenImage: nil, displayID: 1, displayBounds: bounds,
            imageOriginPoints: .zero, displayScale: 1, warmUp: nil,
            permissions: .init(screenRecording: true, accessibility: false),
            captureError: .userDeclined, activationDurationMs: 0
        )
        for mode in OverlayMode.allCases {
            overlay.configureOffscreenSession(page, canvas: host.panel, mode: mode, capture: capture)
            for trusted in [true, false] {
                let access = OverlayInputAccess(accessibility: trusted, canPost: { true }, canListen: { false })
                XCTAssertTrue(overlay.updateControlAccess(access))
                XCTAssertFalse(overlay.updateControlAccess(access))
                XCTAssertEqual(overlay.bootstrap?.permissions.accessibility, trusted)
                XCTAssertEqual(overlay.bootstrap?.permissions.screenRecording, false)
                XCTAssertEqual(overlay.bootstrap?.captureSuspension, .userDeclined)
                XCTAssertEqual(overlay.mode, mode)
            }
        }
    }

    @MainActor
    func testEscapeBeforeFirstClickWithNoTap() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        XCTAssertFalse(host.coordinator.hasActiveMouseTap)
        host.coordinator.focusCanvasIfNeeded()
        XCTAssertTrue(host.panel.firstResponder === host.canvas)
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: host.panel.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        host.canvas.keyDown(with: escape)
        XCTAssertFalse(host.coordinator.isActive)
    }

    @MainActor
    func testRegionCanvasReceivesDragsAndReleasesInputInCursorMode() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        overlay.setMode(.region)
        XCTAssertFalse(host.panel.ignoresMouseEvents)
        var selection: RectF?
        host.canvas.onSelection = { selection = $0 }
        host.canvas.beginExternalPointer(atCGPoint: CGPoint(x: 150, y: 200))
        host.canvas.endExternalPointer(atCGPoint: CGPoint(x: 220, y: 260), commandHeld: false)
        XCTAssertEqual(selection, RectF(x: 150, y: 200, width: 70, height: 60))

        overlay.setMode(.cursor)
        XCTAssertTrue(host.panel.ignoresMouseEvents)
        XCTAssertTrue(host.panel.makeFirstResponder(nil))
        overlay.focusCanvasIfNeeded(requested: true)
        XCTAssertFalse(host.panel.firstResponder === host.canvas)
    }
}
