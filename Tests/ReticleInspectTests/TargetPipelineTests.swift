import AppKit
import CoreGraphics
import Foundation
import os
import ReticleCore
@testable import ReticleInspect
import ScreenCaptureKit
import SwiftUI
import XCTest

private struct MockSimulatorCommandProvider: SimulatorCommandProviding {
    let result: Result<Data, Error>

    func listBootedDevicesJSON() async throws -> Data {
        try result.get()
    }
}

private struct MockSimulatorAXProvider: SimulatorAXProviding {
    let viewportScreenRect: RectF?

    func detectViewportScreenRect(pid: Int32, windowBounds: RectF?) -> RectF? {
        viewportScreenRect
    }
}

final class TargetPipelineTests: XCTestCase {
    // MARK: - Coordinate Conversion Roundtrips

    func testCoordinateConversionRoundtripsPrimaryAndSecondaryDisplays() {
        let primaryHeight = 1080.0

        // Primary display point & rect
        let appKitPt = CGPoint(x: 320, y: 240)
        let cgPt = AXInspector.appKitToCG(point: appKitPt, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(cgPt.x, 320, accuracy: 0.001)
        XCTAssertEqual(cgPt.y, 840, accuracy: 0.001)
        let backPt = AXInspector.cgToAppKit(point: cgPt, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(backPt.x, appKitPt.x, accuracy: 0.001)
        XCTAssertEqual(backPt.y, appKitPt.y, accuracy: 0.001)

        // Primary display rect (AppKit bottom-left: y=100, height=80 -> top at 180 -> CG y=900)
        let primaryRectAppKit = CGRect(x: 50, y: 100, width: 200, height: 80)
        let primaryRectCG = AXInspector.appKitToCG(rect: primaryRectAppKit, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(primaryRectCG.x, 50, accuracy: 0.001)
        XCTAssertEqual(primaryRectCG.y, 900, accuracy: 0.001)
        XCTAssertEqual(primaryRectCG.width, 200, accuracy: 0.001)
        XCTAssertEqual(primaryRectCG.height, 80, accuracy: 0.001)
        let primaryRoundtrip = AXInspector.cgToAppKit(rect: primaryRectCG, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(primaryRoundtrip.origin.x, primaryRectAppKit.origin.x, accuracy: 0.001)
        XCTAssertEqual(primaryRoundtrip.origin.y, primaryRectAppKit.origin.y, accuracy: 0.001)
        XCTAssertEqual(primaryRoundtrip.width, primaryRectAppKit.width, accuracy: 0.001)
        XCTAssertEqual(primaryRoundtrip.height, primaryRectAppKit.height, accuracy: 0.001)

        // Secondary display to the right and shifted lower in AppKit coordinates
        let rightDisplayRectAppKit = CGRect(x: 1920, y: -200, width: 1440, height: 900)
        let rightDisplayCG = AXInspector.appKitToCG(rect: rightDisplayRectAppKit, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(rightDisplayCG.x, 1920, accuracy: 0.001)
        XCTAssertEqual(rightDisplayCG.y, 380, accuracy: 0.001)
        let rightRoundtrip = AXInspector.cgToAppKit(rect: rightDisplayCG, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(rightRoundtrip.origin.x, rightDisplayRectAppKit.origin.x, accuracy: 0.001)
        XCTAssertEqual(rightRoundtrip.origin.y, rightDisplayRectAppKit.origin.y, accuracy: 0.001)

        // Secondary display stacked above primary (negative CG y) and to the left (negative x)
        let upperLeftAppKit = CGRect(x: -1440, y: 1080, width: 1440, height: 900)
        let upperLeftCG = AXInspector.appKitToCG(rect: upperLeftAppKit, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(upperLeftCG.x, -1440, accuracy: 0.001)
        XCTAssertEqual(upperLeftCG.y, -900, accuracy: 0.001)
        let upperLeftRoundtrip = AXInspector.cgToAppKit(rect: upperLeftCG, primaryDisplayHeight: primaryHeight)
        XCTAssertEqual(upperLeftRoundtrip.origin.x, upperLeftAppKit.origin.x, accuracy: 0.001)
        XCTAssertEqual(upperLeftRoundtrip.origin.y, upperLeftAppKit.origin.y, accuracy: 0.001)
    }

    // MARK: - AXSecureTextField Redaction

    func testSecureFieldRedactionOnElementSubroleAndAncestor() async {
        // 1. Direct AXSecureTextField role
        let directSecure = AXNodeSnapshot(
            role: "AXSecureTextField",
            identifier: "password-input",
            title: "Password",
            valuePreview: "super-secret-password",
            frame: RectF(x: 100, y: 200, width: 240, height: 32)
        )
        let directMeta = AXInspector.buildElementMeta(from: directSecure, ancestors: [])
        XCTAssertEqual(directMeta.valuePreview, ReticleConstants.redactedSecureFieldValue)

        // 2. Subrole == AXSecureTextField
        let subroleSecure = AXNodeSnapshot(
            role: "AXTextField",
            subrole: "AXSecureTextField",
            valuePreview: "hunter2",
            frame: RectF(x: 100, y: 240, width: 240, height: 32)
        )
        let subroleMeta = AXInspector.buildElementMeta(from: subroleSecure, ancestors: [])
        XCTAssertEqual(subroleMeta.valuePreview, ReticleConstants.redactedSecureFieldValue)

        // 3. Child static text inside AXSecureTextField ancestor
        let innerChild = AXNodeSnapshot(
            role: "AXStaticText",
            valuePreview: "my-api-token",
            frame: RectF(x: 105, y: 204, width: 120, height: 20)
        )
        let ancestorMeta = AXInspector.buildElementMeta(
            from: innerChild,
            ancestors: [directSecure]
        )
        XCTAssertEqual(ancestorMeta.valuePreview, ReticleConstants.redactedSecureFieldValue)

        // 4. TextExtractor also redacts secure targets without leaking selected text or OCR
        let extracted = await TextExtractor.extract(
            in: directMeta.screenRect,
            frozenImage: nil,
            hitMeta: directMeta,
            axSelectedText: "should-never-appear"
        )
        XCTAssertEqual(extracted.source, .redactedSecureField)
        XCTAssertEqual(extracted.quotedText, ReticleConstants.redactedSecureFieldValue)
    }

    // MARK: - SimulatorInspector Mock simctl & Bezel Math

    func testSimulatorInspectorMockSimctlAndBezelOnOffNormalization() async throws {
        let simctlJSON = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-2": [
              {
                "udid": "11111111-2222-3333-4444-555555555555",
                "name": "iPhone 16 Pro",
                "state": "Booted",
                "isAvailable": true
              },
              {
                "udid": "99999999-8888-7777-6666-555555555555",
                "name": "iPad Air 11-inch",
                "state": "Shutdown",
                "isAvailable": true
              }
            ]
          }
        }
        """.data(using: .utf8)!

        let inspector = SimulatorInspector(
            commandProvider: MockSimulatorCommandProvider(result: .success(simctlJSON)),
            axProvider: MockSimulatorAXProvider(viewportScreenRect: nil)
        )

        let windowBounds = RectF(x: 200, y: 100, width: 400, height: 828)

        // Bezel-off layout (28pt macOS title bar, remaining 400x800 is device screen)
        let bezelOffBounds = SimulatorInspector.computeScreenBoundsInWindow(
            windowBounds: windowBounds,
            detectedViewportScreenRect: nil,
            layoutMode: .bezelOff(titleBarHeight: 28.0)
        )
        XCTAssertEqual(bezelOffBounds, RectF(x: 0, y: 28, width: 400, height: 800))

        let meta = await inspector.inspectContext(
            windowTitle: "iPhone 16 Pro — iOS 18.2",
            windowBounds: windowBounds,
            pid: nil,
            layoutMode: .bezelOff(titleBarHeight: 28.0)
        )
        XCTAssertEqual(meta?.udid, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(meta?.deviceName, "iPhone 16 Pro")
        XCTAssertEqual(meta?.runtime, "iOS 18.2")
        XCTAssertEqual(meta?.screenBoundsInWindow, RectF(x: 0, y: 28, width: 400, height: 800))

        // Element centered horizontally (x=300..500 -> winRel x=100..300 -> 0.25..0.75)
        // and starting at y=328 (winRel y=228 -> viewport y=200/800=0.25, height=80/800=0.10)
        let rawEl = TargetElementMeta(
            role: "AXButton",
            title: "Continue",
            screenRect: RectF(x: 300, y: 328, width: 200, height: 80)
        )
        let normalizedOff = inspector.normalizeElement(rawEl, windowBounds: windowBounds, simulatorMeta: meta)
        XCTAssertEqual(normalizedOff.windowRelativeRect, RectF(x: 100, y: 228, width: 200, height: 80))
        XCTAssertNotNil(normalizedOff.deviceNormalizedRect)
        XCTAssertEqual(normalizedOff.deviceNormalizedRect!.x, 0.25, accuracy: 0.0001)
        XCTAssertEqual(normalizedOff.deviceNormalizedRect!.y, 0.25, accuracy: 0.0001)
        XCTAssertEqual(normalizedOff.deviceNormalizedRect!.width, 0.50, accuracy: 0.0001)
        XCTAssertEqual(normalizedOff.deviceNormalizedRect!.height, 0.10, accuracy: 0.0001)

        // Bezel-on layout (insets top=50, left=20, bottom=30, right=20 -> viewport 360x748 at (20,50))
        let bezelOnMode = SimulatorLayoutMode.bezelOn(
            insets: SimulatorEdgeInsets(top: 50, left: 20, bottom: 30, right: 20)
        )
        let metaOn = await inspector.inspectContext(
            windowTitle: "iPhone 16 Pro — iOS 18.2",
            windowBounds: windowBounds,
            pid: nil,
            layoutMode: bezelOnMode
        )
        XCTAssertEqual(metaOn?.screenBoundsInWindow, RectF(x: 20, y: 50, width: 360, height: 748))

        let elInsideBezel = TargetElementMeta(
            role: "AXButton",
            screenRect: RectF(x: 200 + 20 + 90, y: 100 + 50 + 187, width: 180, height: 187)
        )
        let normalizedOn = inspector.normalizeElement(elInsideBezel, windowBounds: windowBounds, simulatorMeta: metaOn)
        XCTAssertEqual(normalizedOn.deviceNormalizedRect!.x, 0.25, accuracy: 0.0001)
        XCTAssertEqual(normalizedOn.deviceNormalizedRect!.y, 0.25, accuracy: 0.0001)
        XCTAssertEqual(normalizedOn.deviceNormalizedRect!.width, 0.50, accuracy: 0.0001)
        XCTAssertEqual(normalizedOn.deviceNormalizedRect!.height, 0.25, accuracy: 0.0001)
    }

    func testSimulatorInspectorGracefulFallbackWhenCoreSimulatorUnavailable() async {
        let failingProvider = MockSimulatorCommandProvider(
            result: .failure(SimulatorInspectorError.simctlUnavailable("CoreSimulatorService unavailable"))
        )
        let inspector = SimulatorInspector(
            commandProvider: failingProvider,
            axProvider: MockSimulatorAXProvider(viewportScreenRect: nil)
        )

        let meta = await inspector.inspectContext(
            windowTitle: "iPhone 16 Pro — iOS 18.2",
            windowBounds: RectF(x: 0, y: 0, width: 400, height: 828),
            pid: nil
        )
        XCTAssertNotNil(meta)
        XCTAssertEqual(meta?.deviceName, "iPhone 16 Pro")
        XCTAssertEqual(meta?.runtime, "iOS 18.2")
        XCTAssertEqual(meta?.udid, "unknown")
    }

    // MARK: - Bounded Traversal Limits

    func testBoundedTraversalEnforces2500NodeLimitAndDeadline() {
        final class FakeNode {
            let id: Int
            var children: [FakeNode] = []
            init(id: Int) { self.id = id }
        }

        // Build a 3200-node tree within depth <= 4
        let root = FakeNode(id: 0)
        var counter = 1
        for _ in 0..<8 {
            let group = FakeNode(id: counter)
            counter += 1
            for _ in 0..<400 {
                group.children.append(FakeNode(id: counter))
                counter += 1
            }
            root.children.append(group)
        }

        var visited: [Int] = []
        let stats = AXInspector.traverseBoundedNodes(
            roots: [root],
            maxNodes: AXInspector.maxMarqueeNodes,
            deadline: Date().addingTimeInterval(5.0),
            children: { $0.children },
            visit: { node, _ in visited.append(node.id) }
        )

        XCTAssertEqual(stats.visitedCount, 2500)
        XCTAssertEqual(visited.count, 2500)
        XCTAssertTrue(stats.hitNodeLimit)
        XCTAssertFalse(stats.timedOut)

        // Deadline expiry test
        let expiredStats = AXInspector.traverseBoundedNodes(
            roots: [root],
            maxNodes: AXInspector.maxMarqueeNodes,
            deadline: Date().addingTimeInterval(-0.001),
            children: { $0.children },
            visit: { _, _ in }
        )
        XCTAssertTrue(expiredStats.timedOut)
        XCTAssertEqual(expiredStats.visitedCount, 0)
    }

    // MARK: - Permissions & Headless Pipeline Graceful Fallback + Latency

    func testProbeDeadlineReturnsBeforeUncooperativeAXWorkerFinishes() async {
        let probe = BoundedProbe<AXWarmUpSnapshot>()
        let gate = WorkerGate()
        let finished = expectation(description: "Delayed AX worker completed")
        let start = ContinuousClock.now
        let result = await probe.run(timeoutSeconds: 0.04) { finish in
            gate.wait(timeout: 2)
            finish(AXWarmUpSnapshot(pid: 101, windowTitle: "Late AX result"))
            finished.fulfill()
        }
        XCTAssertNil(result)
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(400))

        // Retrying while that system call is still running must never queue another worker.
        for _ in 0..<10 {
            let retry = await probe.run(timeoutSeconds: 0.04) { finish in
                XCTFail("Started a second AX query while the first was blocked")
                finish(AXWarmUpSnapshot(pid: 102))
            }
            XCTAssertNil(retry)
        }
        gate.open()
        await fulfillment(of: [finished], timeout: 1)
        let next = await probe.run(timeoutSeconds: 0.5) { finish in
            finish(AXWarmUpSnapshot(pid: 102))
        }
        XCTAssertEqual(next?.pid, 102)
    }

    func testCancellingProbeDiscardsLateGrantAndReleasesSlotOnCompletion() async throws {
        typealias Reply = @Sendable (Bool) -> Void
        let probe = BoundedProbe<Bool>()
        let pending = OSAllocatedUnfairLock(initialState: Reply?.none)
        let started = expectation(description: "Screen recording probe submitted")
        let waiting = Task {
            await probe.run(timeoutSeconds: 2) { finish in
                pending.withLock { $0 = finish }
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 1)
        let start = ContinuousClock.now
        waiting.cancel()
        let result = await waiting.value
        XCTAssertNil(result)
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(400))
        let lateReply = try XCTUnwrap(pending.withLock { $0 })
        lateReply(true)
        let fresh = await probe.run(timeoutSeconds: 0.5) { finish in finish(false) }
        XCTAssertEqual(fresh, false)
    }

    func testScreenCaptureKitRefusalWinsOverAStalePreflight() {
        let denied = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        let stopped = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userStopped.rawValue)
        let other = NSError(domain: "unrelated", code: denied.code)
        XCTAssertEqual(ScreenCaptureError.classify(denied, preflightGranted: true), .userDeclined)
        XCTAssertEqual(ScreenCaptureError.classify(denied, preflightGranted: false), .permissionDenied)
        XCTAssertEqual(ScreenCaptureError.classify(stopped, preflightGranted: true), .userStopped)
        XCTAssertEqual(ScreenCaptureError.classify(other, preflightGranted: true), .captureFailed(other.localizedDescription))
        XCTAssertEqual(ScreenCaptureError.classify(other, preflightGranted: false), .permissionDenied)
    }

    func testCaptureSuspensionPreservesAccessibilityAndDistinguishesUserStop() {
        for error in [ScreenCaptureError.permissionDenied, .userDeclined, .userStopped, .displayNotFound] {
            let capture = CaptureSessionBootstrap(
                surface: .init(surfaceKind: .nativeMacOS, appName: "Mock"), frozenImage: nil,
                displayID: 1, displayBounds: .zero, imageOriginPoints: .zero, displayScale: 1, warmUp: nil,
                permissions: .init(screenRecording: true, accessibility: true),
                captureError: error, activationDurationMs: 0
            )
            XCTAssertTrue(capture.permissions.accessibility)
            XCTAssertEqual(capture.permissions.screenRecording, error == .userStopped || error == .displayNotFound)
            XCTAssertEqual(capture.captureSuspension, error == .displayNotFound ? nil : error)
        }
    }

    func testPermissionURLsAndMissingPermissionGracefulFallback() async {
        XCTAssertEqual(
            PermissionManager.settingsURL(for: .screenRecording).absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        )
        XCTAssertEqual(
            PermissionManager.settingsURL(for: .accessibility).absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )

        let status = PermissionManager.currentStatus()
        XCTAssertEqual(status.canCaptureScreen, status.screenRecording)
        XCTAssertEqual(status.canInspectAX, status.accessibility)

        // A developer's existing grants must not skip the denied path or
        // make an ordinary unit test capture their frontmost app.
        let window = FrontmostWindowInfo(
            appName: "Fixture", bundleIdentifier: "dev.reticle.fixture", pid: 42, windowTitle: "Test page",
            windowID: 8, windowBounds: RectF(x: 0, y: 0, width: 900, height: 640)
        )
        let denied = PermissionStatus(screenRecording: false, accessibility: false)
        let pipeline = TargetPipeline(activationSnapshot: { _ in ([window], denied) })
        let point = CGPoint(x: 210, y: 90)
        let bootstrap = await pipeline.activateCaptureSession(cursorLocationCG: point, captureScreen: false)
        XCTAssertLessThan(bootstrap.activationDurationMs, 1000.0)
        XCTAssertNil(bootstrap.frozenImage)
        XCTAssertNil(bootstrap.captureError)
        XCTAssertEqual(bootstrap.permissions, denied)
        XCTAssertEqual(bootstrap.surface.windowID, 8)
        XCTAssertNil(bootstrap.warmUp)

        let headless = await pipeline.captureHeadless(at: point, enableCDP: false)
        XCTAssertLessThan(headless.bootstrap.activationDurationMs, 1000.0)
        XCTAssertEqual(headless.bootstrap.captureError, .permissionDenied)
        XCTAssertNil(headless.bootstrap.frozenImage)
        XCTAssertNil(headless.selection.element)
        XCTAssertEqual(headless.selection.surface.windowID, 8)
    }

    func testLiveCaptureWithSystemPermissions() async throws {
        guard ProcessInfo.processInfo.environment["RETICLE_TEST_LIVE_CAPTURE"] == "1" else {
            throw XCTSkip("Set RETICLE_TEST_LIVE_CAPTURE=1 with a disposable window in front.")
        }
        let status = PermissionManager.currentStatus()
        let pipeline = TargetPipeline()
        let bootstrap = await pipeline.activateCaptureSession(captureScreen: false)
        XCTAssertLessThan(bootstrap.activationDurationMs, 1000.0)
        XCTAssertNil(bootstrap.frozenImage)
        let headless = await pipeline.captureHeadless(enableCDP: false)
        XCTAssertLessThan(headless.bootstrap.activationDurationMs, 1000.0)
        if !status.screenRecording {
            XCTAssertEqual(headless.bootstrap.captureError, .permissionDenied)
        }
    }

    // MARK: - Multi-Window Lookup & Cursor Display Priority

    func testBootstrapWindowLookupResolvesTopmostWindowAcrossPIDs() {
        let journal = FrontmostWindowInfo(
            appName: "Journal",
            bundleIdentifier: "com.example.journal",
            pid: 200,
            windowTitle: "Ledger",
            windowID: 20,
            windowBounds: RectF(x: 100, y: 100, width: 600, height: 500)
        )
        let xcode = FrontmostWindowInfo(
            appName: "Xcode",
            bundleIdentifier: "com.apple.dt.Xcode",
            pid: 100,
            windowTitle: "Reticle.xcodeproj",
            windowID: 10,
            windowBounds: RectF(x: 0, y: 0, width: 1200, height: 900)
        )
        let sidePanel = FrontmostWindowInfo(
            appName: "Terminal",
            bundleIdentifier: "com.apple.Terminal",
            pid: 300,
            windowTitle: "Shell",
            windowID: 30,
            windowBounds: RectF(x: 1300, y: 100, width: 400, height: 500)
        )

        let surface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Xcode",
            bundleIdentifier: "com.apple.dt.Xcode",
            pid: 100,
            windowTitle: "Reticle.xcodeproj",
            windowID: 10,
            windowBounds: xcode.windowBounds,
            displayScale: 2.0
        )

        let bootstrap = CaptureSessionBootstrap(
            surface: surface,
            frozenImage: nil,
            displayID: CGMainDisplayID(),
            displayBounds: RectF(x: 0, y: 0, width: 1800, height: 1000),
            imageOriginPoints: .zero,
            displayScale: 2.0,
            warmUp: nil,
            permissions: PermissionStatus(screenRecording: false, accessibility: false),
            captureError: nil,
            activationDurationMs: 1.0,
            onScreenWindows: [journal, xcode, sidePanel]
        )

        // Point inside overlapping Journal + Xcode resolves topmost (Journal)
        XCTAssertEqual(bootstrap.windowInfo(atCGPoint: CGPoint(x: 250, y: 250))?.pid, 200)
        let cursor = CGPoint(x: 250, y: 250)
        let initialTarget = ScreenCapture.frontmostWindowInfo(
            in: bootstrap.onScreenWindows,
            excludingPID: 999,
            targetAppName: nil,
            preferredPointCG: cursor
        )
        XCTAssertEqual(initialTarget, bootstrap.windowInfo(atCGPoint: cursor))
        let namedTarget = ScreenCapture.frontmostWindowInfo(
            in: bootstrap.onScreenWindows,
            excludingPID: 999,
            targetAppName: " com.apple.dt.Xcode ",
            preferredPointCG: cursor
        )
        XCTAssertEqual(namedTarget, xcode)
        // Point outside Journal inside Xcode resolves Xcode
        XCTAssertEqual(bootstrap.windowInfo(atCGPoint: CGPoint(x: 50, y: 50))?.pid, 100)
        // Point outside all windows returns nil
        XCTAssertNil(bootstrap.windowInfo(atCGPoint: CGPoint(x: 1250, y: 50)))

        // Marquee centered on Journal resolves Journal
        XCTAssertEqual(
            bootstrap.windowInfo(overlapping: RectF(x: 200, y: 200, width: 120, height: 80))?.pid,
            200
        )
        // Marquee whose center sits in gap (1250, 300) picks larger overlap (sidePanel: 100x200 vs xcode: 50x200)
        XCTAssertEqual(
            bootstrap.windowInfo(overlapping: RectF(x: 1150, y: 200, width: 250, height: 200))?.pid,
            300
        )
    }

    func testSelectDisplayIndexRespectsCursorPriorityFlag() {
        let frames = [
            RectF(x: 0, y: 0, width: 1440, height: 900),
            RectF(x: 1440, y: 0, width: 1920, height: 1080),
        ]
        let displayIDs: [CGDirectDisplayID] = [1, 2]
        let targetWindowBounds = RectF(x: 100, y: 100, width: 800, height: 600)
        let cursorOnSecondDisplay = CGPoint(x: 1800, y: 300)

        let preferCursor = ScreenCapture.selectDisplayIndex(
            frames: frames,
            displayIDs: displayIDs,
            mainDisplayID: 1,
            cgPoint: cursorOnSecondDisplay,
            targetWindowBounds: targetWindowBounds,
            preferCursorDisplay: true
        )
        XCTAssertEqual(preferCursor, 1)

        let preferWindow = ScreenCapture.selectDisplayIndex(
            frames: frames,
            displayIDs: displayIDs,
            mainDisplayID: 1,
            cgPoint: cursorOnSecondDisplay,
            targetWindowBounds: targetWindowBounds,
            preferCursorDisplay: false
        )
        XCTAssertEqual(preferWindow, 0)
    }

    // MARK: - Code Signing Diagnostics & TCC Helpers

    func testCodeSigningInfoAndTCCResetHelpers() {
        let info = PermissionManager.currentCodeSigningInfo()
        XCTAssertFalse(info.bundlePath.isEmpty)
        XCTAssertFalse(info.bundleIdentifier.isEmpty)
        XCTAssertFalse(info.summaryLabel.isEmpty)

        XCTAssertEqual(
            PermissionManager.sanitizeBundleIdentifier("dev.reticle.Reticle"),
            "dev.reticle.Reticle"
        )
        XCTAssertEqual(
            PermissionManager.sanitizeBundleIdentifier("  "),
            PermissionManager.defaultBundleIdentifier
        )
        XCTAssertEqual(
            PermissionManager.sanitizeBundleIdentifier(nil),
            PermissionManager.defaultBundleIdentifier
        )
        XCTAssertEqual(
            PermissionManager.sanitizeBundleIdentifier("dev.reticle; rm -rf /"),
            PermissionManager.defaultBundleIdentifier
        )

        XCTAssertEqual(
            PermissionManager.tccResetCommand(bundleIdentifier: "dev.reticle.Reticle"),
            "tccutil reset ScreenCapture dev.reticle.Reticle && tccutil reset Accessibility dev.reticle.Reticle"
        )
    }

    func testExplicitWindowWinsOverForegroundSiblingAndRejectsRecycledIDs() {
        let front = FrontmostWindowInfo(appName: "Browser", pid: 42, windowID: 71)
        let back = FrontmostWindowInfo(appName: "Browser", pid: 42, windowID: 72)
        let other = FrontmostWindowInfo(appName: "Other", pid: 43, windowID: 81)
        let windows = [other, front, back]
        XCTAssertEqual(TargetPipeline.requestedWindow(in: windows, pid: 42, windowID: 72), back)
        XCTAssertEqual(TargetPipeline.requestedWindow(in: windows, pid: 42, windowID: 81), front)
        XCTAssertEqual(TargetPipeline.requestedWindow(in: windows, pid: 42, windowID: nil), front)
        XCTAssertNil(TargetPipeline.requestedWindow(in: windows, pid: nil, windowID: 72))
    }

    func testSelectionDoesNotReuseAnotherWindowFromTheSameBrowserProcess() async {
        let bounds = RectF(x: 0, y: 0, width: 900, height: 650)
        let foreground = FrontmostWindowInfo(
            appName: "Safari", bundleIdentifier: "com.apple.Safari", pid: 100,
            windowTitle: "Foreground", windowID: 2, windowBounds: bounds
        )
        let background = TargetSurfaceContext(
            surfaceKind: .webBrowser, appName: foreground.appName, bundleIdentifier: foreground.bundleIdentifier,
            pid: foreground.pid, windowTitle: "Background", windowID: 1, windowBounds: bounds
        )
        let cached = TargetElementMeta(role: "AXButton", title: "Old page", screenRect: RectF(x: 20, y: 120, width: 90, height: 30))
        let warmUp = AXWarmUpSnapshot(
            pid: foreground.pid,
            windowBounds: bounds,
            webArea: WebAreaAXContext(url: "https://background.invalid", pageTitle: "Background", hasWebArea: true, frame: bounds),
            cachedElements: [cached]
        )
        let session = CaptureSessionBootstrap(
            surface: background, frozenImage: nil, displayID: 1, displayBounds: bounds,
            imageOriginPoints: .zero, displayScale: 1, warmUp: warmUp,
            permissions: PermissionStatus(screenRecording: false, accessibility: false),
            captureError: nil, activationDurationMs: 0, onScreenWindows: [foreground]
        )
        let pipeline = TargetPipeline()
        let point = CGPoint(x: 40, y: 130)
        let selection = await pipeline.inspectSelection(at: point, in: session, enableCDP: false)
        XCTAssertEqual(selection.surface.windowID, 2)
        XCTAssertNil(selection.element)
        XCTAssertNil(selection.webAreaFrame)
        XCTAssertNil(selection.surface.web?.url)
        XCTAssertEqual(selection.surface.web?.pageTitle, "Foreground")
        XCTAssertNil(pipeline.hitTestHover(at: point, in: session))
    }

    func testResolvedSurfaceSwitchesWindowAndRespectsFallback() {
        let initialWeb = WebPageMeta(
            url: "http://localhost:3000/dashboard",
            pageTitle: "Dashboard",
            browserBundleID: "company.thebrowser.Browser",
            cdpConnected: true
        )
        let arcSurface = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Arc",
            bundleIdentifier: "company.thebrowser.Browser",
            pid: 100,
            windowTitle: "Dashboard",
            windowID: 1,
            windowBounds: RectF(x: 0, y: 0, width: 1200, height: 800),
            displayScale: 2.0,
            simulator: nil,
            web: initialWeb
        )
        let xcodeWindow = FrontmostWindowInfo(
            appName: "Xcode",
            bundleIdentifier: "com.apple.dt.Xcode",
            pid: 200,
            windowTitle: "Reticle.xcodeproj",
            windowID: 2,
            windowBounds: RectF(x: 131, y: 144, width: 1400, height: 900)
        )
        let arcWindow = FrontmostWindowInfo(
            appName: "Arc",
            bundleIdentifier: "company.thebrowser.Browser",
            pid: 100,
            windowTitle: "Dashboard",
            windowID: 1,
            windowBounds: arcSurface.windowBounds
        )
        let bootstrap = CaptureSessionBootstrap(
            surface: arcSurface,
            frozenImage: nil,
            displayID: CGMainDisplayID(),
            displayBounds: RectF(x: 0, y: 0, width: 1512, height: 949),
            imageOriginPoints: .zero,
            displayScale: 2.0,
            warmUp: nil,
            permissions: PermissionStatus(screenRecording: false, accessibility: false),
            captureError: nil,
            activationDurationMs: 1.0,
            onScreenWindows: [xcodeWindow, arcWindow]
        )

        let pipeline = TargetPipeline()

        // Switching to Xcode returns nativeMacOS surface with Xcode metadata.
        let switched = pipeline.resolvedSurface(for: xcodeWindow, in: bootstrap, fallback: arcSurface)
        XCTAssertEqual(switched.surfaceKind, .nativeMacOS)
        XCTAssertEqual(switched.appName, "Xcode")
        XCTAssertEqual(switched.bundleIdentifier, "com.apple.dt.Xcode")
        XCTAssertEqual(switched.pid, 200)
        XCTAssertEqual(switched.windowID, 2)
        XCTAssertEqual(switched.windowBounds, xcodeWindow.windowBounds)
        XCTAssertNil(switched.web)

        // Matching window returns the exact bootstrap surface, preserving rich web metadata.
        let matching = pipeline.resolvedSurface(for: arcWindow, in: bootstrap, fallback: switched)
        XCTAssertEqual(matching, arcSurface)
        XCTAssertEqual(matching.web, initialWeb)

        // Nil hitWin respects fallback when provided.
        let fallbackSurface = pipeline.resolvedSurface(for: nil, in: bootstrap, fallback: switched)
        XCTAssertEqual(fallbackSurface, switched)
    }

    func testSanitizeHierarchyIdentifierCollapsesSwiftUIGenericWindowID() {
        let noisySwiftUI = "SwiftUI.WindowGroup<SwiftUI._ConditionalContent<SwiftUI.ModifiedContent<SwiftUI.Color, _SwiftData_SwiftUI.(unknown context at $278b42aa8).PassthroughModelContainerViewModifier>, SwiftUI.ModifiedContent<Journal.PersistentStoreRootView, SwiftUI._PreferenceTransformModifier<SwiftUI.SceneBridge.ActivationConditionsPreferenceKey>>>>-1-AppWindow-1"
        XCTAssertEqual(AXInspector.sanitizeHierarchyIdentifier(noisySwiftUI), "AppWindow-1")

        XCTAssertEqual(
            AXInspector.sanitizeHierarchyIdentifier("SwiftUI.WindowGroup<Journal.RootView>-1"),
            "WindowGroup"
        )
        XCTAssertEqual(
            AXInspector.sanitizeHierarchyIdentifier("triage.unitCostField"),
            "triage.unitCostField"
        )
    }

    func testCollectNearbyTextFindsClosestNonSecureSnippetsAndExcludesDuplicates() async {
        let journalSurface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Journal",
            bundleIdentifier: "com.example.journal",
            pid: 555,
            windowTitle: "Journal",
            windowID: 42,
            windowBounds: RectF(x: 0, y: 0, width: 1400, height: 900),
            displayScale: 2.0
        )
        let targetRect = RectF(x: 370, y: 344, width: 190, height: 15)

        let cachedElements: [TargetElementMeta] = [
            TargetElementMeta(
                role: "AXTextField",
                label: "Unit cost per CUSDCV3",
                screenRect: targetRect
            ),
            TargetElementMeta(
                role: "AXStaticText",
                label: "CUSDCV3 · Withdraw",
                screenRect: RectF(x: 360, y: 318, width: 180, height: 16)
            ),
            TargetElementMeta(
                role: "AXSecureTextField",
                label: "Secret Recovery Seed",
                valuePreview: ReticleConstants.redactedSecureFieldValue,
                screenRect: RectF(x: 365, y: 355, width: 160, height: 22)
            ),
            TargetElementMeta(
                role: "AXStaticText",
                label: "10.2 CUSDCV3",
                screenRect: RectF(x: 420, y: 365, width: 120, height: 16)
            ),
            TargetElementMeta(
                role: "AXButton",
                title: "Apply to 1",
                screenRect: RectF(x: 575, y: 340, width: 88, height: 24)
            ),
            TargetElementMeta(
                role: "AXStaticText",
                label: "Far away sidebar item",
                screenRect: RectF(x: 40, y: 800, width: 140, height: 16)
            ),
        ]
        let warmUp = AXWarmUpSnapshot(
            pid: 555,
            windowTitle: "Journal",
            windowBounds: journalSurface.windowBounds,
            cachedElements: cachedElements
        )
        let bootstrap = CaptureSessionBootstrap(
            surface: journalSurface,
            frozenImage: nil,
            displayID: CGMainDisplayID(),
            displayBounds: RectF(x: 0, y: 0, width: 1400, height: 900),
            imageOriginPoints: .zero,
            displayScale: 2.0,
            warmUp: warmUp,
            permissions: PermissionStatus(screenRecording: false, accessibility: true),
            captureError: nil,
            activationDurationMs: 1.0
        )

        let pipeline = TargetPipeline()
        let collected = await pipeline.collectNearbyText(
            around: targetRect,
            excluding: ["Unit cost per CUSDCV3"],
            isSecure: false,
            in: bootstrap,
            maxItems: 4
        )
        XCTAssertEqual(collected, ["10.2 CUSDCV3", "CUSDCV3 · Withdraw", "Apply to 1"])

        let redacted = await pipeline.collectNearbyText(
            around: targetRect,
            excluding: ["Unit cost per CUSDCV3"],
            isSecure: true,
            in: bootstrap,
            maxItems: 4
        )
        XCTAssertTrue(redacted.isEmpty)
    }

    func testFilterAndRankOCRLinesRejectsEdgeClippedTextAndPreservesWindowFlushText() {
        let clampBounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let target = RectF(x: 310, y: 140, width: 60, height: 24)

        let midCrop = CGRect(x: 200, y: 100, width: 220, height: 120)
        let midItems: [(text: String, rect: RectF)] = [
            ("etwork", RectF(x: 201, y: 140, width: 38, height: 14)),
            ("Network", RectF(x: 215, y: 140, width: 46, height: 14)),
        ]
        XCTAssertEqual(
            TargetPipeline.filterAndRankOCRLines(
                midItems,
                relativeTo: target,
                cropRect: midCrop,
                clampBounds: clampBounds,
                excludedNormalized: []
            ),
            ["Network"]
        )

        let leftEdgeCrop = CGRect(x: 0, y: 100, width: 220, height: 120)
        let leftEdgeItems: [(text: String, rect: RectF)] = [
            ("Sidebar", RectF(x: 1, y: 140, width: 60, height: 16)),
        ]
        XCTAssertEqual(
            TargetPipeline.filterAndRankOCRLines(
                leftEdgeItems,
                relativeTo: target,
                cropRect: leftEdgeCrop,
                clampBounds: clampBounds,
                excludedNormalized: []
            ),
            ["Sidebar"]
        )
    }

    func testCollectNearbyTextFallsBackToEnclosingHeadingWhenSparse() async {
        let surface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Journal",
            bundleIdentifier: "com.example.journal",
            pid: 555,
            windowTitle: "Journal",
            windowID: 42,
            windowBounds: RectF(x: 0, y: 0, width: 1400, height: 900),
            displayScale: 2.0
        )
        let chartRegion = RectF(x: 800, y: 500, width: 50, height: 80)
        let cachedElements: [TargetElementMeta] = [
            TargetElementMeta(
                role: "AXHeading",
                title: "Total value",
                screenRect: RectF(x: 420, y: 260, width: 140, height: 22)
            ),
        ]
        let bootstrap = CaptureSessionBootstrap(
            surface: surface,
            frozenImage: nil,
            displayID: CGMainDisplayID(),
            displayBounds: RectF(x: 0, y: 0, width: 1400, height: 900),
            imageOriginPoints: .zero,
            displayScale: 2.0,
            warmUp: AXWarmUpSnapshot(pid: 555, windowBounds: surface.windowBounds, cachedElements: cachedElements),
            permissions: PermissionStatus(screenRecording: false, accessibility: true),
            captureError: nil,
            activationDurationMs: 1.0
        )

        let pipeline = TargetPipeline()
        let result = await pipeline.collectNearbyText(
            around: chartRegion,
            excluding: [],
            isSecure: false,
            in: bootstrap,
            maxItems: 4
        )
        XCTAssertEqual(result, ["Total value"])
    }

    func testComposeViewContextDeduplicatesAndSkipsAppAndWindowTitle() {
        XCTAssertEqual(
            AXInspector.composeViewContext(
                sidebarSelection: "Balances",
                tabSelection: "Overview",
                heading: "Balances",
                windowTitle: "Journal",
                appName: "Journal"
            ),
            "Balances / Overview"
        )
        XCTAssertEqual(
            AXInspector.composeViewContext(
                sidebarSelection: "Balances",
                tabSelection: "Overview",
                heading: nil,
                windowTitle: "Balances",
                appName: "Journal"
            ),
            "Overview"
        )
        XCTAssertNil(
            AXInspector.composeViewContext(
                sidebarSelection: ReticleConstants.redactedSecureFieldValue,
                tabSelection: "Journal",
                heading: nil,
                windowTitle: "Journal",
                appName: "Journal"
            )
        )
    }

    func testSanitizeHierarchyIdentifierStripsTrailingWindowUUID() {
        XCTAssertEqual(
            AXInspector.sanitizeHierarchyIdentifier("bigBrowserWindow-0AB54F02-37E6-4DAC-9638-A2550DEC854A"),
            "bigBrowserWindow"
        )
        XCTAssertEqual(
            AXInspector.sanitizeHierarchyIdentifier("a-0AB54F02-37E6-4DAC-9638-A2550DEC854A"),
            "a-0AB54F02-37E6-4DAC-9638-A2550DEC854A"
        )
        XCTAssertEqual(
            AXInspector.sanitizeHierarchyIdentifier("SwiftUI.WindowGroup<App.Main>-1-DocWin-12345678-1234-1234-1234-1234567890ab"),
            "DocWin"
        )
    }

    func testIsFrameVisibleInViewportRejectsNegativeYAnd1pxClampedGhosts() {
        let viewport = RectF(x: 10, y: 83, width: 1492, height: 889)
        XCTAssertFalse(AXInspector.isFrameVisibleInViewport(RectF(x: 200, y: -140, width: 400, height: 48), viewport: viewport))
        XCTAssertFalse(AXInspector.isFrameVisibleInViewport(RectF(x: 200, y: 83, width: 687, height: 1), viewport: viewport))
        XCTAssertFalse(AXInspector.isFrameVisibleInViewport(RectF(x: 200, y: 990, width: 300, height: 32), viewport: viewport))
        XCTAssertTrue(AXInspector.isFrameVisibleInViewport(RectF(x: 200, y: 80, width: 300, height: 32), viewport: viewport))
        XCTAssertTrue(AXInspector.isFrameVisibleInViewport(RectF(x: 200, y: 240, width: 480, height: 44), viewport: viewport))
    }

    func testTargetLockedHoverRejectsBackgroundAndOverlappingOtherAppWindows() {
        let frontModal = FrontmostWindowInfo(
            appName: "Finder",
            bundleIdentifier: "com.apple.finder",
            pid: 300,
            windowTitle: "Info",
            windowID: 30,
            windowBounds: RectF(x: 500, y: 220, width: 220, height: 180)
        )
        let rexMain = FrontmostWindowInfo(
            appName: "Viewer",
            bundleIdentifier: "com.example.viewer",
            pid: 200,
            windowTitle: "Viewer",
            windowID: 20,
            windowBounds: RectF(x: 120, y: 120, width: 700, height: 500)
        )
        let rexSecondary = FrontmostWindowInfo(
            appName: "Viewer",
            bundleIdentifier: "com.example.viewer",
            pid: 200,
            windowTitle: "Rex Logs",
            windowID: 21,
            windowBounds: RectF(x: 900, y: 120, width: 400, height: 500)
        )
        let arcBehind = FrontmostWindowInfo(
            appName: "Arc",
            bundleIdentifier: "company.thebrowser.Browser",
            pid: 100,
            windowTitle: "Folio",
            windowID: 10,
            windowBounds: RectF(x: 0, y: 33, width: 1512, height: 949)
        )
        let rexSurface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Viewer",
            bundleIdentifier: "com.example.viewer",
            pid: 200,
            windowTitle: "Viewer",
            windowID: 20,
            windowBounds: rexMain.windowBounds,
            displayScale: 2.0
        )
        let cachedBtn = TargetElementMeta(
            role: "AXButton",
            title: "Run",
            screenRect: RectF(x: 200, y: 260, width: 80, height: 28)
        )
        let ghostBehindBtn = TargetElementMeta(
            role: "AXButton",
            title: "Outcomes",
            screenRect: RectF(x: 40, y: 50, width: 90, height: 24)
        )
        let bootstrap = CaptureSessionBootstrap(
            surface: rexSurface,
            frozenImage: nil,
            displayID: CGMainDisplayID(),
            displayBounds: RectF(x: 0, y: 0, width: 1512, height: 982),
            imageOriginPoints: .zero,
            displayScale: 2.0,
            warmUp: AXWarmUpSnapshot(pid: 200, windowBounds: rexMain.windowBounds, cachedElements: [cachedBtn, ghostBehindBtn]),
            permissions: PermissionStatus(screenRecording: false, accessibility: false),
            captureError: nil,
            activationDurationMs: 1.0,
            onScreenWindows: [frontModal, rexMain, rexSecondary, arcBehind]
        )

        let pipeline = TargetPipeline()
        // Visible area of Arc behind Rex is rejected.
        XCTAssertFalse(TargetPipeline.isPointInActiveTargetWindow(CGPoint(x: 60, y: 60), context: bootstrap))
        XCTAssertNil(pipeline.hitTestHover(at: CGPoint(x: 60, y: 60), in: bootstrap))
        // Region occluded by frontmost Finder window is rejected.
        XCTAssertFalse(TargetPipeline.isPointInActiveTargetWindow(CGPoint(x: 560, y: 280), context: bootstrap))
        // Separate window belonging to same PID outside active bounds is rejected.
        XCTAssertFalse(TargetPipeline.isPointInActiveTargetWindow(CGPoint(x: 1000, y: 260), context: bootstrap))
        // Exposed interior of active Rex window resolves its cached element.
        XCTAssertTrue(TargetPipeline.isPointInActiveTargetWindow(CGPoint(x: 240, y: 274), context: bootstrap))
        XCTAssertEqual(pipeline.hitTestHover(at: CGPoint(x: 240, y: 274), in: bootstrap)?.title, "Run")
    }

    func testCollectNearbyTextExcludesPageTitleURLBrowserChromeAndGiantContainers() async {
        let winBounds = RectF(x: 0, y: 33, width: 1512, height: 949)
        let webAreaFrame = RectF(x: 10, y: 120, width: 1492, height: 852)
        let surface = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Arc",
            bundleIdentifier: "company.thebrowser.Browser",
            pid: 777,
            windowTitle: "Folio: make every software shipped secure",
            windowID: 9,
            windowBounds: winBounds,
            displayScale: 2.0,
            web: WebPageMeta(
                url: "http://127.0.0.1:8000/",
                pageTitle: "Folio Landing",
                browserBundleID: "company.thebrowser.Browser"
            )
        )
        let target = RectF(x: 320, y: 170, width: 220, height: 40)
        let cached: [TargetElementMeta] = [
            // Browser toolbar URL outside webAreaFrame
            TargetElementMeta(role: "AXTextField", valuePreview: "Address bar label", screenRect: RectF(x: 200, y: 50, width: 400, height: 24)),
            // URL stripped of trailing slash inside webAreaFrame
            TargetElementMeta(role: "AXStaticText", title: "http://127.0.0.1:8000", screenRect: RectF(x: 310, y: 150, width: 180, height: 16)),
            // Window title and page title duplicates
            TargetElementMeta(role: "AXStaticText", title: "Folio: make every software shipped secure", screenRect: RectF(x: 310, y: 152, width: 320, height: 16)),
            TargetElementMeta(role: "AXStaticText", title: "Folio Landing", screenRect: RectF(x: 310, y: 154, width: 140, height: 16)),
            // Container & landmark roles
            TargetElementMeta(role: "AXWebArea", title: "Web Area Label", screenRect: webAreaFrame),
            TargetElementMeta(role: "AXGroup", subrole: "AXLandmarkNavigation", label: "Primary", screenRect: RectF(x: 300, y: 130, width: 300, height: 32)),
            // Clamped <4pt ghost
            TargetElementMeta(role: "AXStaticText", title: "Scrolled Past Ghost", screenRect: RectF(x: 320, y: 121, width: 200, height: 1)),
            // Giant non-text container (>45% of webAreaFrame)
            TargetElementMeta(role: "AXGroup", label: "Oversized Section Container", screenRect: RectF(x: 20, y: 130, width: 1400, height: 700)),
            // Valid nearby content
            TargetElementMeta(role: "AXHeading", title: "Every other tool searches in the dark.", screenRect: RectF(x: 300, y: 136, width: 420, height: 28)),
            TargetElementMeta(role: "AXStaticText", title: "Schedule a walkthrough", screenRect: RectF(x: 320, y: 222, width: 200, height: 20)),
        ]
        let warmUp = AXWarmUpSnapshot(
            pid: 777,
            windowTitle: surface.windowTitle,
            windowBounds: winBounds,
            webArea: WebAreaAXContext(url: "http://127.0.0.1:8000/", pageTitle: "Folio Landing", hasWebArea: true, frame: webAreaFrame),
            cachedElements: cached
        )
        let bootstrap = CaptureSessionBootstrap(
            surface: surface,
            frozenImage: nil,
            displayID: CGMainDisplayID(),
            displayBounds: RectF(x: 0, y: 0, width: 1512, height: 982),
            imageOriginPoints: .zero,
            displayScale: 2.0,
            warmUp: warmUp,
            permissions: PermissionStatus(screenRecording: false, accessibility: true),
            captureError: nil,
            activationDurationMs: 1.0
        )

        let pipeline = TargetPipeline()
        let collected = await pipeline.collectNearbyText(
            around: target,
            excluding: [],
            isSecure: false,
            in: bootstrap,
            maxItems: 4
        )
        XCTAssertEqual(collected, ["Every other tool searches in the dark.", "Schedule a walkthrough"])
    }

    func testSwiftUIViewContextFallbackInfersSidebarAndTitleFromStaticTextAndSkipsHeroCurrency() {
        let winBounds = RectF(x: 0, y: 33, width: 1512, height: 949)
        let elements: [TargetElementMeta] = [
            TargetElementMeta(
                role: "AXStaticText",
                title: "Accounting",
                screenRect: RectF(x: 96, y: 92, width: 110, height: 22)
            ),
            TargetElementMeta(
                role: "AXStaticText",
                title: "$124,500.00",
                screenRect: RectF(x: 380, y: 110, width: 240, height: 36)
            ),
            TargetElementMeta(
                role: "AXStaticText",
                title: "Triage",
                screenRect: RectF(x: 380, y: 88, width: 120, height: 24)
            ),
            TargetElementMeta(
                role: "AXStaticText",
                title: "12 items",
                screenRect: RectF(x: 380, y: 70, width: 80, height: 14)
            ),
        ]
        let fallback = AXInspector.inferSwiftUIViewContextFallback(from: elements, windowBounds: winBounds)
        XCTAssertEqual(fallback.sidebarHeader, "Accounting")
        XCTAssertEqual(fallback.contentHeading, "Triage")
        XCTAssertEqual(
            AXInspector.composeViewContext(
                sidebarSelection: fallback.sidebarHeader,
                tabSelection: nil,
                heading: fallback.contentHeading,
                windowTitle: "Journal",
                appName: "Journal"
            ),
            "Accounting / Triage"
        )
    }

    func testBuildHierarchyPathCollapsesConsecutiveBareSwiftUIGroupsPreservingOuterWindow() {
        let ancestors: [AXNodeSnapshot] = [
            AXNodeSnapshot(role: "AXGroup"),
            AXNodeSnapshot(role: "AXGroup"),
            AXNodeSnapshot(role: "AXGroup"),
            AXNodeSnapshot(role: "AXGroup"),
            AXNodeSnapshot(role: "AXGroup"),
            AXNodeSnapshot(role: "AXGroup"),
            AXNodeSnapshot(role: "AXGroup"),
            AXNodeSnapshot(role: "AXScrollArea"),
            AXNodeSnapshot(role: "AXWindow", identifier: "AppWindow-1"),
            AXNodeSnapshot(role: "AXApplication", title: "Journal"),
        ]
        let path = AXInspector.buildHierarchyPath(from: ancestors)
        XCTAssertEqual(path, ["AXApplication(\"Journal\")", "AXWindow#AppWindow-1", "AXScrollArea", "AXGroup"])
    }

    func testTallHeroChartNearbyTextAnd5ptSlicedCapitalRejection() async {
        let surface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Journal",
            bundleIdentifier: "com.example.journal",
            pid: 555,
            windowTitle: "Journal",
            windowID: 42,
            windowBounds: RectF(x: 0, y: 33, width: 1512, height: 949),
            displayScale: 2.0
        )
        let chartRegion = RectF(x: 820, y: 596, width: 50, height: 82)
        let cached: [TargetElementMeta] = [
            TargetElementMeta(
                role: "AXStaticText",
                title: "Total value",
                screenRect: RectF(x: 360, y: 210, width: 140, height: 22)
            ),
        ]
        let bootstrap = CaptureSessionBootstrap(
            surface: surface,
            frozenImage: nil,
            displayID: CGMainDisplayID(),
            displayBounds: RectF(x: 0, y: 0, width: 1512, height: 982),
            imageOriginPoints: .zero,
            displayScale: 2.0,
            warmUp: AXWarmUpSnapshot(pid: 555, windowBounds: surface.windowBounds, cachedElements: cached),
            permissions: PermissionStatus(screenRecording: false, accessibility: true),
            captureError: nil,
            activationDurationMs: 1.0
        )

        let pipeline = TargetPipeline()
        let nearby = await pipeline.collectNearbyText(
            around: chartRegion,
            excluding: [],
            isSecure: false,
            in: bootstrap,
            maxItems: 4
        )
        XCTAssertEqual(nearby, ["Total value"])

        let clampBounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let target = RectF(x: 310, y: 140, width: 60, height: 24)
        let midCrop = CGRect(x: 200, y: 100, width: 220, height: 120)
        let filtered = TargetPipeline.filterAndRankOCRLines(
            [
                ("etwork", RectF(x: 205, y: 140, width: 38, height: 14)),
                ("Network", RectF(x: 215, y: 140, width: 46, height: 14)),
            ],
            relativeTo: target,
            cropRect: midCrop,
            clampBounds: clampBounds,
            excludedNormalized: []
        )
        XCTAssertEqual(filtered, ["Network"])

        let flushCrop = CGRect(x: 0, y: 100, width: 220, height: 120)
        let flushFiltered = TargetPipeline.filterAndRankOCRLines(
            [("Sidebar", RectF(x: 2, y: 140, width: 60, height: 16))],
            relativeTo: target,
            cropRect: flushCrop,
            clampBounds: clampBounds,
            excludedNormalized: []
        )
        XCTAssertEqual(flushFiltered, ["Sidebar"])
    }

    func testResolveTextSelectionRectExpandsZeroDeltaYHorizontalDragAndMultiLineParagraph() {
        // Pure horizontal drag without an anchor element yields a 26pt vertical selection band centered on midY.
        let unanchored = TargetPipeline.resolveTextSelectionRect(
            start: CGPoint(x: 120, y: 200),
            current: CGPoint(x: 260, y: 200),
            anchorElementRect: nil
        )
        XCTAssertEqual(unanchored.x, 120, accuracy: 0.01)
        XCTAssertEqual(unanchored.width, 140, accuracy: 0.01)
        XCTAssertEqual(unanchored.y, 187, accuracy: 0.01)
        XCTAssertEqual(unanchored.height, 26, accuracy: 0.01)

        // Single-line anchor (height in 10...52pt) snaps vertical extent while preserving exact horizontal span.
        let lineAnchor = RectF(x: 80, y: 184, width: 320, height: 34)
        let anchored = TargetPipeline.resolveTextSelectionRect(
            start: CGPoint(x: 120, y: 200),
            current: CGPoint(x: 260, y: 202),
            anchorElementRect: lineAnchor
        )
        XCTAssertEqual(anchored.x, 120, accuracy: 0.01)
        XCTAssertEqual(anchored.width, 140, accuracy: 0.01)
        XCTAssertEqual(anchored.y, 184, accuracy: 0.01)
        XCTAssertEqual(anchored.height, 34, accuracy: 0.01)

        // Tiny horizontal drag clamps to minimum selectable width of 4pt.
        let tiny = TargetPipeline.resolveTextSelectionRect(
            start: CGPoint(x: 120, y: 200),
            current: CGPoint(x: 121, y: 200),
            anchorElementRect: nil
        )
        XCTAssertGreaterThanOrEqual(tiny.width, 4.0)

        // Tall paragraph anchor does not stretch a single-line drag vertically.
        let paragraphAnchor = RectF(x: 100, y: 180, width: 360, height: 120)
        let singleInParagraph = TargetPipeline.resolveTextSelectionRect(
            start: CGPoint(x: 140, y: 200),
            current: CGPoint(x: 280, y: 204),
            anchorElementRect: paragraphAnchor
        )
        XCTAssertEqual(singleInParagraph.height, 26, accuracy: 0.01)

        // Multi-line drag (vertical travel >= 18pt) expands vertically by ±11pt and spans the paragraph width.
        let multiLine = TargetPipeline.resolveTextSelectionRect(
            start: CGPoint(x: 220, y: 200),
            current: CGPoint(x: 160, y: 248),
            anchorElementRect: paragraphAnchor
        )
        XCTAssertLessThanOrEqual(multiLine.x, 100.01)
        XCTAssertGreaterThanOrEqual(multiLine.x + multiLine.width, 459.99)
        XCTAssertLessThanOrEqual(multiLine.y, 189.01)
        XCTAssertGreaterThanOrEqual(multiLine.y + multiLine.height, 258.99)
    }

    func testFilterTextHoverCandidateAcceptsTextNodesAndRejectsGiantHeroContainers() {
        let viewport = RectF(x: 0, y: 0, width: 1440, height: 900)

        let staticText = TargetElementMeta(
            role: "AXStaticText",
            title: "Concrete guarantees",
            screenRect: RectF(x: 100, y: 140, width: 220, height: 22)
        )
        XCTAssertEqual(TargetPipeline.filterTextHoverCandidate(staticText, viewportBounds: viewport), staticText)

        let heading = TargetElementMeta(
            role: "AXHeading",
            title: "Make every software secure",
            screenRect: RectF(x: 100, y: 200, width: 640, height: 64)
        )
        XCTAssertEqual(TargetPipeline.filterTextHoverCandidate(heading, viewportBounds: viewport), heading)

        let compactLabelGroup = TargetElementMeta(
            role: "AXGroup",
            title: "Walkthrough",
            screenRect: RectF(x: 100, y: 300, width: 180, height: 28)
        )
        XCTAssertEqual(TargetPipeline.filterTextHoverCandidate(compactLabelGroup, viewportBounds: viewport), compactLabelGroup)

        let giantHero = TargetElementMeta(
            role: "AXGroup",
            screenRect: RectF(x: 0, y: 0, width: 1200, height: 640)
        )
        XCTAssertNil(TargetPipeline.filterTextHoverCandidate(giantHero, viewportBounds: viewport))

        let tallPanel = TargetElementMeta(
            role: "AXGroup",
            title: "Panel",
            screenRect: RectF(x: 40, y: 80, width: 240, height: 260)
        )
        XCTAssertNil(TargetPipeline.filterTextHoverCandidate(tallPanel, viewportBounds: viewport))

        XCTAssertNil(TargetPipeline.filterTextHoverCandidate(nil, viewportBounds: viewport))
    }

    func testLiveScrollProjectionClassifiesVisibleScrolledAboveAndScrolledBelow() {
        let viewport = RectF(x: 0, y: 80, width: 1200, height: 600)
        let originBounds = RectF(x: 160, y: 300, width: 240, height: 48)

        XCTAssertEqual(
            TargetPipeline.classifyProjectedVisibility(projectedBounds: originBounds, viewport: viewport),
            .visible
        )

        let slightScroll = TargetPipeline.offsetRect(originBounds, dx: 0, dy: -120)
        XCTAssertEqual(slightScroll.y, 180, accuracy: 0.01)
        XCTAssertEqual(
            TargetPipeline.classifyProjectedVisibility(projectedBounds: slightScroll, viewport: viewport),
            .visible
        )

        let scrolledDownPastTop = TargetPipeline.offsetRect(originBounds, dx: 0, dy: -500)
        if case .scrolledAbove(let dist) = TargetPipeline.classifyProjectedVisibility(projectedBounds: scrolledDownPastTop, viewport: viewport) {
            XCTAssertGreaterThan(dist, 200)
        } else {
            XCTFail("Expected .scrolledAbove for y=\(scrolledDownPastTop.y)")
        }

        let scrolledUpPastBottom = TargetPipeline.offsetRect(originBounds, dx: 0, dy: 700)
        if case .scrolledBelow(let dist) = TargetPipeline.classifyProjectedVisibility(projectedBounds: scrolledUpPastBottom, viewport: viewport) {
            XCTAssertGreaterThan(dist, 300)
        } else {
            XCTFail("Expected .scrolledBelow for y=\(scrolledUpPastBottom.y)")
        }

        let returned = TargetPipeline.offsetRect(originBounds, dx: 0, dy: 0)
        XCTAssertEqual(
            TargetPipeline.classifyProjectedVisibility(projectedBounds: returned, viewport: viewport),
            .visible
        )
    }

    func testInspectSelectionLockToContextSurfaceIgnoresOccludingWindowAtPoint() async {
        let rexWindow = FrontmostWindowInfo(
            appName: "Viewer",
            bundleIdentifier: "dev.rex.Rex",
            pid: 1111,
            windowTitle: "Viewer",
            windowID: 10,
            windowBounds: RectF(x: 0, y: 0, width: 1200, height: 800)
        )
        let mockWindow = FrontmostWindowInfo(
            appName: "MockTargetApp",
            bundleIdentifier: "dev.reticle.MockTargetApp",
            pid: 2222,
            windowTitle: "MockTargetApp",
            windowID: 20,
            windowBounds: RectF(x: 100, y: 100, width: 640, height: 480)
        )
        let surface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: mockWindow.appName,
            bundleIdentifier: mockWindow.bundleIdentifier,
            pid: mockWindow.pid,
            windowTitle: mockWindow.windowTitle,
            windowID: mockWindow.windowID,
            windowBounds: mockWindow.windowBounds,
            displayScale: 2.0
        )
        let bootstrap = CaptureSessionBootstrap(
            surface: surface,
            frozenImage: nil,
            displayID: CGMainDisplayID(),
            displayBounds: RectF(x: 0, y: 0, width: 1512, height: 982),
            imageOriginPoints: .zero,
            displayScale: 2.0,
            warmUp: AXWarmUpSnapshot(pid: mockWindow.pid, windowBounds: mockWindow.windowBounds),
            permissions: PermissionStatus(screenRecording: false, accessibility: false),
            captureError: nil,
            activationDurationMs: 1.0,
            onScreenWindows: [rexWindow, mockWindow]
        )

        let pipeline = TargetPipeline()
        let unlocked = await pipeline.inspectSelection(
            at: CGPoint(x: 300, y: 300),
            in: bootstrap,
            enableCDP: false,
            lockToContextSurface: false
        )
        XCTAssertEqual(unlocked.surface.appName, "Viewer")

        let locked = await pipeline.inspectSelection(
            at: CGPoint(x: 300, y: 300),
            in: bootstrap,
            enableCDP: false,
            lockToContextSurface: true
        )
        XCTAssertEqual(locked.surface.appName, "MockTargetApp")
    }

    func testIsUnclampedRigidLeafRejectsChromiumViewportClampedContainersAndEdgeShrunkNodes() {
        let viewport = RectF(x: 10, y: 83, width: 1492, height: 889)

        // Full-viewport <main> clamped container rejected
        XCTAssertFalse(AXInspector.isUnclampedRigidLeaf(
            frame: viewport,
            role: "AXGroup",
            subrole: "AXLandmarkMain",
            viewport: viewport
        ))
        // Tall multi-section wrapper (>55% viewport height) rejected
        XCTAssertFalse(AXInspector.isUnclampedRigidLeaf(
            frame: RectF(x: 10, y: 120, width: 1492, height: 620),
            role: "AXGroup",
            viewport: viewport
        ))
        // Root container role rejected
        XCTAssertFalse(AXInspector.isUnclampedRigidLeaf(
            frame: RectF(x: 100, y: 200, width: 200, height: 40),
            role: "AXWebArea",
            viewport: viewport
        ))
        // 1px Chromium scrolled-past ghost rejected
        XCTAssertFalse(AXInspector.isUnclampedRigidLeaf(
            frame: RectF(x: 200, y: 83, width: 320, height: 1),
            role: "AXStaticText",
            viewport: viewport
        ))
        // Edge-touching top-clamped rect (vp.y + 1 < vp.y + 4) rejected
        XCTAssertFalse(AXInspector.isUnclampedRigidLeaf(
            frame: RectF(x: 200, y: 84, width: 320, height: 32),
            role: "AXHeading",
            viewport: viewport
        ))
        // Sticky navigation landmark rejected for relay pool, allowed as direct anchor
        XCTAssertFalse(AXInspector.isUnclampedRigidLeaf(
            frame: RectF(x: 120, y: 110, width: 120, height: 24),
            role: "AXGroup",
            subrole: "AXLandmarkNavigation",
            viewport: viewport,
            forRelayPool: true
        ))
        XCTAssertTrue(AXInspector.isUnclampedRigidLeaf(
            frame: RectF(x: 120, y: 110, width: 120, height: 24),
            role: "AXGroup",
            subrole: "AXLandmarkNavigation",
            viewport: viewport,
            forRelayPool: false
        ))
        // Rigid interior heading passes at capture and translated live frame
        let captured = RectF(x: 180, y: 420, width: 460, height: 36)
        XCTAssertTrue(AXInspector.isUnclampedRigidLeaf(
            frame: captured,
            role: "AXHeading",
            viewport: viewport,
            forRelayPool: true
        ))
        XCTAssertTrue(AXInspector.isUnclampedRigidLeaf(
            frame: RectF(x: 180, y: 220, width: 460, height: 36),
            captureFrame: captured,
            role: "AXHeading",
            viewport: viewport
        ))
        // Height-shrunk node rejected on live re-query
        XCTAssertFalse(AXInspector.isUnclampedRigidLeaf(
            frame: RectF(x: 180, y: 120, width: 460, height: 18),
            captureFrame: captured,
            role: "AXHeading",
            viewport: viewport
        ))
    }

    func testSolveConsensusContentShiftRejectsStickyHeaderOutlierAndStopsAtTopRubberBand() {
        let scrolledSamples = [
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 100, y: 400, width: 200, height: 24),
                liveFrame: RectF(x: 100, y: 120, width: 200, height: 24)
            ),
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 100, y: 560, width: 260, height: 28),
                liveFrame: RectF(x: 100, y: 280, width: 260, height: 28)
            ),
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 100, y: 720, width: 220, height: 24),
                liveFrame: RectF(x: 100, y: 440, width: 220, height: 24)
            ),
            // Sticky header outlier fixed on screen
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 40, y: 104, width: 140, height: 20),
                liveFrame: RectF(x: 40, y: 104, width: 140, height: 20)
            ),
        ]
        let solved = TargetPipeline.solveConsensusContentShift(samples: scrolledSamples, previousShift: CGPoint(x: 0, y: -250))
        XCTAssertEqual(solved?.x ?? 999, 0, accuracy: 0.01)
        XCTAssertEqual(solved?.y ?? 999, -280, accuracy: 0.01)

        // All 4 leaves stationary at scrollTop == 0 cancels rubber-band overshoot (+45)
        let stoppedSamples = [
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 100, y: 200, width: 200, height: 24),
                liveFrame: RectF(x: 100, y: 200, width: 200, height: 24)
            ),
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 100, y: 360, width: 240, height: 28),
                liveFrame: RectF(x: 100, y: 360, width: 240, height: 28)
            ),
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 100, y: 520, width: 220, height: 24),
                liveFrame: RectF(x: 100, y: 520, width: 220, height: 24)
            ),
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 100, y: 680, width: 210, height: 24),
                liveFrame: RectF(x: 100, y: 680, width: 210, height: 24)
            ),
        ]
        let stopped = TargetPipeline.solveConsensusContentShift(samples: stoppedSamples, previousShift: CGPoint(x: 0, y: 45))
        XCTAssertEqual(stopped?.x ?? 999, 0, accuracy: 0.01)
        XCTAssertEqual(stopped?.y ?? 999, 0, accuracy: 0.01)
    }

    func testFindSimilarElementsMatchesIdenticalSiblingCardsAndExcludesContainers() {
        let viewport = RectF(x: 0, y: 80, width: 1440, height: 820)
        let sharedHierarchy = ["AXWebArea", "AXGroup#guarantees", "AXGroup"]
        let card1 = TargetElementMeta(
            role: "AXHeading",
            title: "Access and privilege boundaries",
            cssSelector: "#guarantees > div.grid > div.card-title.is-active",
            hierarchyPath: sharedHierarchy,
            screenRect: RectF(x: 180, y: 620, width: 280, height: 24)
        )
        let card2 = TargetElementMeta(
            role: "AXHeading",
            title: "Financial and quota limits",
            cssSelector: "#guarantees > div.grid > div.card-title",
            hierarchyPath: sharedHierarchy,
            screenRect: RectF(x: 560, y: 620, width: 260, height: 24)
        )
        let card3 = TargetElementMeta(
            role: "AXHeading",
            title: "Parser and memory isolation",
            cssSelector: nil,
            hierarchyPath: sharedHierarchy,
            screenRect: RectF(x: 940, y: 622, width: 270, height: 24)
        )
        let wrappingContainer = TargetElementMeta(
            role: "AXGroup",
            title: "Guarantees Grid",
            hierarchyPath: ["AXWebArea", "AXGroup#guarantees"],
            screenRect: RectF(x: 140, y: 580, width: 1120, height: 200)
        )
        let unrelatedHero = TargetElementMeta(
            role: "AXHeading",
            title: "Concrete guarantees",
            cssSelector: "#guarantees > h2.section-heading",
            hierarchyPath: ["AXWebArea", "AXGroup#guarantees"],
            screenRect: RectF(x: 180, y: 440, width: 460, height: 72)
        )
        let offscreenCard = TargetElementMeta(
            role: "AXHeading",
            title: "Offscreen ghost",
            cssSelector: "#guarantees > div.grid > div.card-title",
            hierarchyPath: sharedHierarchy,
            screenRect: RectF(x: 180, y: 12, width: 260, height: 24)
        )

        let matches = TargetPipeline.findSimilarElements(
            matching: [card1],
            candidates: [wrappingContainer, card3, unrelatedHero, card1, offscreenCard, card2],
            viewport: viewport
        )
        XCTAssertEqual(matches.map(\.title), ["Financial and quota limits", "Parser and memory isolation"])
    }

    func testDefaultRearrangeCommentSingleMultiAndNoOp() {
        let src = RectF(x: 100, y: 200, width: 140, height: 44)
        XCTAssertEqual(
            TargetPipeline.defaultRearrangeComment(
                bounds: src,
                proposedBounds: RectF(x: 124, y: 184, width: 140, height: 44),
                targetCount: 1,
                layoutIntent: .rearrange
            ),
            "Move element by +24, -16pt."
        )
        XCTAssertEqual(
            TargetPipeline.defaultRearrangeComment(
                bounds: src,
                proposedBounds: RectF(x: 100, y: 180, width: 140, height: 44),
                targetCount: 3,
                layoutIntent: .rearrange
            ),
            "Move 3 elements by +0, -20pt."
        )
        XCTAssertEqual(
            TargetPipeline.defaultRearrangeComment(
                bounds: src,
                proposedBounds: src,
                targetCount: 1,
                layoutIntent: .rearrange
            ),
            ""
        )
        XCTAssertEqual(
            TargetPipeline.defaultRearrangeComment(
                bounds: src,
                proposedBounds: RectF(x: 120, y: 220, width: 140, height: 44),
                targetCount: 1,
                layoutIntent: .feedback
            ),
            ""
        )
    }

    func testScrollStationarityClassificationAndTwentyPinProjectionLatency() {
        XCTAssertNil(TargetPipeline.classifyAnchorStationarity(directDelta: .zero, expectedShift: CGPoint(x: 0, y: -8)))
        XCTAssertEqual(
            TargetPipeline.classifyAnchorStationarity(directDelta: CGPoint(x: 0, y: -118), expectedShift: CGPoint(x: 0, y: -120)),
            false
        )
        XCTAssertEqual(
            TargetPipeline.classifyAnchorStationarity(directDelta: CGPoint(x: 0, y: -1), expectedShift: CGPoint(x: 0, y: -120)),
            true
        )

        let viewport = RectF(x: 0, y: 80, width: 1440, height: 820)
        let rects = (0..<20).map { i in
            RectF(x: 120, y: Double(i * 120), width: 320, height: 44)
        }
        let start = CFAbsoluteTimeGetCurrent()
        var visibleCount = 0
        for rect in rects {
            let shifted = TargetPipeline.offsetRect(rect, dx: 0, dy: -360)
            if TargetPipeline.classifyProjectedVisibility(projectedBounds: shifted, viewport: viewport) == .visible {
                visibleCount += 1
            }
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        XCTAssertGreaterThan(visibleCount, 0)
        XCTAssertLessThan(elapsedMs, 5.0)
    }

    func testLookAwayAndNonRegularShieldAppsAreIgnoredForTargetSwitching() {
        let journalWindow = FrontmostWindowInfo(
            appName: "Journal",
            bundleIdentifier: "dev.example.journal",
            pid: 700,
            windowTitle: "Overview",
            windowID: 11,
            windowBounds: RectF(x: 0, y: 0, width: 800, height: 600)
        )
        let lookAwayWindow = FrontmostWindowInfo(
            appName: "LookAway",
            bundleIdentifier: "com.mysticalbits.lookaway",
            pid: 701,
            windowTitle: "Break",
            windowID: 12,
            windowBounds: RectF(x: 0, y: 0, width: 1440, height: 900)
        )
        let tinyWindow = FrontmostWindowInfo(
            appName: "HelperApp",
            bundleIdentifier: "dev.example.helper",
            pid: 702,
            windowTitle: nil,
            windowID: 13,
            windowBounds: RectF(x: 0, y: 0, width: 40, height: 40)
        )
        let windows = [journalWindow, lookAwayWindow, tinyWindow]

        // LookAway bundle identifier is always ignored even if regular with a layer-0 window.
        XCTAssertTrue(
            ScreenCapture.isTransientOverlayOrNonRegularApp(
                pid: 701,
                activationPolicy: .regular,
                bundleIdentifier: "com.mysticalbits.lookaway",
                appName: "BreakApp",
                onScreenLayerZeroWindows: windows
            )
        )
        // LookAway app name is ignored even when bundle identifier is absent.
        XCTAssertTrue(
            ScreenCapture.isTransientOverlayOrNonRegularApp(
                pid: 701,
                activationPolicy: .regular,
                bundleIdentifier: nil,
                appName: "LookAway",
                onScreenLayerZeroWindows: windows
            )
        )
        // Non-regular (.accessory) activation policy is ignored.
        XCTAssertTrue(
            ScreenCapture.isTransientOverlayOrNonRegularApp(
                pid: 700,
                activationPolicy: .accessory,
                bundleIdentifier: "dev.example.journal",
                appName: "Journal",
                onScreenLayerZeroWindows: windows
            )
        )
        // Regular app with zero layer-0 windows is ignored.
        XCTAssertTrue(
            ScreenCapture.isTransientOverlayOrNonRegularApp(
                pid: 999,
                activationPolicy: .regular,
                bundleIdentifier: "dev.example.windowless",
                appName: "Windowless",
                onScreenLayerZeroWindows: windows
            )
        )
        // Regular app with only a tiny (< 80x60) layer-0 window is ignored.
        XCTAssertTrue(
            ScreenCapture.isTransientOverlayOrNonRegularApp(
                pid: 702,
                activationPolicy: .regular,
                bundleIdentifier: "dev.example.helper",
                appName: "HelperApp",
                onScreenLayerZeroWindows: windows
            )
        )
        // Regular target app owning an 800x600 layer-0 window is eligible.
        XCTAssertFalse(
            ScreenCapture.isTransientOverlayOrNonRegularApp(
                pid: 700,
                activationPolicy: .regular,
                bundleIdentifier: "dev.example.journal",
                appName: "Journal",
                onScreenLayerZeroWindows: windows
            )
        )
    }

    func testHostingViewRootRejectionAndTreeHitTestCandidateSelection() throws {
        let windowBounds = RectF(x: 0, y: 33, width: 1512, height: 949)
        let hostingSnap = AXNodeSnapshot(
            role: "AXGroup",
            subrole: "AXHostingView",
            frame: windowBounds
        )
        let fullSplitSnap = AXNodeSnapshot(
            role: "AXSplitGroup",
            frame: RectF(x: 0, y: 33, width: 1500, height: 940)
        )
        let heroCardSnap = AXNodeSnapshot(
            role: "AXGroup",
            label: "Total value card",
            frame: RectF(x: 332, y: 120, width: 712, height: 340)
        )
        let chartSnap = AXNodeSnapshot(
            role: "AXGroup",
            label: "Total value chart",
            frame: RectF(x: 332, y: 210, width: 712, height: 196)
        )
        let periodButtonSnap = AXNodeSnapshot(
            role: "AXButton",
            title: "1M",
            frame: RectF(x: 420, y: 418, width: 40, height: 28)
        )
        let centralScrollSnap = AXNodeSnapshot(
            role: "AXScrollArea",
            frame: RectF(x: 304, y: 33, width: 768, height: 949)
        )
        let offscreenRowSnap = AXNodeSnapshot(
            role: "AXButton",
            title: "Scrolled away",
            frame: RectF(x: 332, y: -120, width: 700, height: 48)
        )

        XCTAssertTrue(
            AXInspector.isRootOrFullWindowContainer(
                role: hostingSnap.role,
                subrole: hostingSnap.subrole,
                frame: hostingSnap.frame,
                windowBounds: windowBounds
            )
        )
        XCTAssertTrue(
            AXInspector.isRootOrFullWindowContainer(
                role: fullSplitSnap.role,
                subrole: fullSplitSnap.subrole,
                frame: fullSplitSnap.frame,
                windowBounds: windowBounds
            )
        )
        XCTAssertFalse(
            AXInspector.isRootOrFullWindowContainer(
                role: heroCardSnap.role,
                subrole: heroCardSnap.subrole,
                frame: heroCardSnap.frame,
                windowBounds: windowBounds
            )
        )
        XCTAssertNil(
            AXInspector.selectGeometricallyValidHitChain(
                [hostingSnap, AXNodeSnapshot(role: "AXWindow", frame: windowBounds)],
                at: CGPoint(x: 500, y: 300),
                windowBounds: windowBounds
            )
        )

        let candidates: [(target: AXNodeSnapshot, ancestors: [AXNodeSnapshot], depth: Int)] = [
            (hostingSnap, [], 1),
            (heroCardSnap, [centralScrollSnap, hostingSnap], 3),
            (chartSnap, [heroCardSnap, centralScrollSnap, hostingSnap], 4),
            (periodButtonSnap, [heroCardSnap, centralScrollSnap, hostingSnap], 4),
            (offscreenRowSnap, [centralScrollSnap, hostingSnap], 3),
        ]

        // Over nested button -> returns button rather than enclosing card.
        let buttonPick = try XCTUnwrap(
            AXInspector.selectBestTreeHitCandidate(candidates, at: CGPoint(x: 440, y: 432), windowBounds: windowBounds)
        )
        XCTAssertEqual(buttonPick.target.title, "1M")

        // Over chart plot interior -> returns bounded chart AXGroup.
        let chartPick = try XCTUnwrap(
            AXInspector.selectBestTreeHitCandidate(candidates, at: CGPoint(x: 680, y: 310), windowBounds: windowBounds)
        )
        XCTAssertEqual(chartPick.target.label, "Total value chart")

        // Over card padding outside chart and button -> returns hero card AXGroup.
        let cardPick = try XCTUnwrap(
            AXInspector.selectBestTreeHitCandidate(candidates, at: CGPoint(x: 360, y: 150), windowBounds: windowBounds)
        )
        XCTAssertEqual(cardPick.target.label, "Total value card")

        // Above the enclosing AXScrollArea clip rect -> never matches scrolled-offscreen rows.
        XCTAssertNil(
            AXInspector.selectBestTreeHitCandidate(candidates, at: CGPoint(x: 500, y: -100), windowBounds: windowBounds)
        )
    }

    func testEffectiveScrollViewportInsetsStickyHeaderAndConsensusNeverTeleportsOnStickyOutliers() {
        let centralScroll = RectF(x: 304, y: 33, width: 768, height: 949)
        let leftSidebarBtn = RectF(x: 16, y: 39, width: 44, height: 34)
        let topCapsule = RectF(x: 328, y: 39, width: 320, height: 40) // bottom = 79
        let rightCloseBtn = RectF(x: 1468, y: 39, width: 32, height: 32)

        let effective = AXInspector.computeEffectiveScrollViewport(
            scrollFrame: centralScroll,
            siblingChromeRects: [leftSidebarBtn, topCapsule, rightCloseBtn]
        )
        XCTAssertEqual(effective.x, 304, accuracy: 0.01)
        XCTAssertEqual(effective.y, 79, accuracy: 0.01)
        XCTAssertEqual(effective.width, 768, accuracy: 0.01)
        XCTAssertEqual(effective.height, 903, accuracy: 0.01)

        // When scrolled deep (-520) and only 2 stationary sticky leaves from baseShift = 0 remain,
        // consensus must return nil rather than teleporting hidden pins back onto screen.
        let stickyOnly = [
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 340, y: 46, width: 120, height: 24),
                liveFrame: RectF(x: 340, y: 46, width: 120, height: 24)
            ),
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 980, y: 46, width: 52, height: 24),
                liveFrame: RectF(x: 980, y: 46, width: 52, height: 24)
            ),
        ]
        XCTAssertNil(
            TargetPipeline.solveConsensusContentShift(samples: stickyOnly, previousShift: CGPoint(x: 0, y: -520))
        )

        // When 1 leaf tracks the active scroll (-280) alongside 2 stationary sticky outliers (0),
        // consensus follows the moved leaf instead of snapping back to 0.
        let oneMovedTwoSticky = stickyOnly + [
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 360, y: 600, width: 220, height: 28),
                liveFrame: RectF(x: 360, y: 320, width: 220, height: 28)
            ),
        ]
        let solved = TargetPipeline.solveConsensusContentShift(
            samples: oneMovedTwoSticky,
            previousShift: CGPoint(x: 0, y: -260)
        )
        XCTAssertEqual(solved?.x ?? 999, 0, accuracy: 0.01)
        XCTAssertEqual(solved?.y ?? 999, -280, accuracy: 0.01)
    }

    @MainActor
    func testSwiftUIScrollAreaDirectOffsetMath() throws {
        struct TwoColumnScrollFixture: View {
            var body: some View {
                HStack(spacing: 0) {
                    ScrollView {
                        VStack(spacing: 12) {
                            ForEach(0..<36, id: \.self) { i in
                                Text("Center \(i)").frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                            }
                        }
                        .padding(16)
                    }
                    .frame(width: 420, height: 280)

                    ScrollView {
                        VStack(spacing: 12) {
                            ForEach(0..<36, id: \.self) { i in
                                Text("Right \(i)").frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                            }
                        }
                        .padding(16)
                    }
                    .frame(width: 280, height: 280)
                }
                .frame(width: 700, height: 280)
            }
        }

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 280),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(rootView: TwoColumnScrollFixture())
        hosting.frame = NSRect(x: 0, y: 0, width: 700, height: 280)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        func collectScrollViews(in view: NSView) -> [NSScrollView] {
            var found: [NSScrollView] = []
            if let sv = view as? NSScrollView {
                found.append(sv)
            }
            for sub in view.subviews {
                found.append(contentsOf: collectScrollViews(in: sub))
            }
            return found
        }

        let scrollViews = collectScrollViews(in: hosting).sorted {
            $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX
        }
        XCTAssertEqual(scrollViews.count, 2)
        let centerSV = scrollViews[0]
        let rightSV = scrollViews[1]

        centerSV.contentView.scroll(to: NSPoint(x: 0, y: 240))
        centerSV.reflectScrolledClipView(centerSV.contentView)

        func reconstructedOffset(for sv: NSScrollView) throws -> CGPoint {
            let docSize = try XCTUnwrap(sv.documentView?.frame.size)
            let frame = RectF(cgRect: sv.bounds)
            let vVal = sv.verticalScroller.map { Double($0.floatValue) } ?? 0.0
            let hVal = sv.horizontalScroller.map { Double($0.floatValue) } ?? 0.0
            return try XCTUnwrap(
                AXInspector.computeScrollAreaOffset(
                    frame: frame,
                    contentSize: docSize,
                    horizontalValue: hVal,
                    verticalValue: vVal
                )
            )
        }

        let centerOffset = try reconstructedOffset(for: centerSV)
        let rightOffset = try reconstructedOffset(for: rightSV)
        XCTAssertEqual(centerOffset.y, 240.0, accuracy: 0.5)
        XCTAssertEqual(rightOffset.y, 0.0, accuracy: 0.5)
        XCTAssertNotEqual(
            AXInspector.ScrollAreaMetrics.makeColumnID(for: RectF(cgRect: centerSV.convert(centerSV.bounds, to: nil))),
            AXInspector.ScrollAreaMetrics.makeColumnID(for: RectF(cgRect: rightSV.convert(rightSV.bounds, to: nil)))
        )
    }

    func testStickyRunwayUnsticksAndFastFlickExitsAboveViewport() {
        let viewport = RectF(x: 10, y: 83, width: 1492, height: 889)
        let cap = RectF(x: 610, y: 455, width: 290, height: 180)
        var state = TargetPipeline.DirectAnchorTrackingState()

        // Step 1: Inside a position:sticky runway at -40pt scroll, element stays at capture frame.
        let obs1 = TargetPipeline.classifyDirectAnchorFrame(
            rawFrame: cap,
            captureFrame: cap,
            role: "AXImage",
            viewport: viewport
        )
        XCTAssertEqual(obs1, .unclampedInViewport(cap))
        state = TargetPipeline.stepDirectAnchorTracking(
            state: state,
            observation: obs1,
            captureFrame: cap,
            currentShift: CGPoint(x: 0, y: -40),
            expectedShift: CGPoint(x: 0, y: -40),
            inFlightDelta: .zero,
            usesContainerOffset: false
        )
        XCTAssertTrue(state.isCurrentlyStationary)
        XCTAssertFalse(state.isConfirmedDocumentScrolling)
        XCTAssertEqual(state.lastDirectDelta, .zero)

        // Step 2: Sticky runway ends at -650pt; element unsticks and moves 50pt upward.
        let unstuck = RectF(x: 610, y: 405, width: 290, height: 180)
        let obs2 = TargetPipeline.classifyDirectAnchorFrame(
            rawFrame: unstuck,
            captureFrame: cap,
            role: "AXImage",
            viewport: viewport
        )
        XCTAssertEqual(obs2, .unclampedInViewport(unstuck))
        state = TargetPipeline.stepDirectAnchorTracking(
            state: state,
            observation: obs2,
            captureFrame: cap,
            currentShift: CGPoint(x: 0, y: -650),
            expectedShift: CGPoint(x: 0, y: -650),
            inFlightDelta: .zero,
            usesContainerOffset: false
        )
        XCTAssertFalse(state.isCurrentlyStationary)
        XCTAssertFalse(state.isConfirmedDocumentScrolling)
        XCTAssertEqual(state.lastDirectDelta?.y ?? 999, -50.0, accuracy: 0.01)

        // Step 3: Element partially clips at top of Chromium viewport; bottom edge preserves exact delta (-450pt).
        let topClipped = RectF(x: 610, y: 83, width: 290, height: 102)
        let obs3 = TargetPipeline.classifyDirectAnchorFrame(
            rawFrame: topClipped,
            captureFrame: cap,
            role: "AXImage",
            viewport: viewport
        )
        XCTAssertEqual(obs3, .topClipped(rawFrame: topClipped))
        state = TargetPipeline.stepDirectAnchorTracking(
            state: state,
            observation: obs3,
            captureFrame: cap,
            currentShift: CGPoint(x: 0, y: -1050),
            expectedShift: CGPoint(x: 0, y: -1050),
            inFlightDelta: .zero,
            usesContainerOffset: false
        )
        XCTAssertFalse(state.isCurrentlyStationary)
        XCTAssertEqual(state.lastDirectDelta?.y ?? 999, -450.0, accuracy: 0.01)

        // Step 4: Fast flick directly from sticky runway (-30pt, even with wheel ticks advancing observation shift)
        // to Chromium's 1px scrolled-past top ghost at -2400pt must immediately exit above viewport.
        var flickState = TargetPipeline.DirectAnchorTrackingState()
        flickState = TargetPipeline.stepDirectAnchorTracking(
            state: flickState,
            observation: .unclampedInViewport(cap),
            captureFrame: cap,
            currentShift: CGPoint(x: 0, y: -30),
            expectedShift: CGPoint(x: 0, y: -30),
            inFlightDelta: .zero,
            usesContainerOffset: false
        )
        XCTAssertTrue(flickState.isCurrentlyStationary)
        flickState.advanceForWheel(dx: 0, dy: -2370)

        let topGhost = RectF(x: 610, y: 83, width: 290, height: 1)
        let obsGhost = TargetPipeline.classifyDirectAnchorFrame(
            rawFrame: topGhost,
            captureFrame: cap,
            role: "AXImage",
            viewport: viewport
        )
        XCTAssertEqual(obsGhost, .exitedAboveViewport(viewportTop: viewport.y))
        flickState = TargetPipeline.stepDirectAnchorTracking(
            state: flickState,
            observation: obsGhost,
            captureFrame: cap,
            currentShift: CGPoint(x: 0, y: -2400),
            expectedShift: CGPoint(x: 0, y: -2400),
            inFlightDelta: .zero,
            usesContainerOffset: false,
            captureContentShift: .zero
        )
        XCTAssertFalse(flickState.isCurrentlyStationary)
        // The last sticky observation takes precedence over the full 2,400pt document shift.
        XCTAssertEqual(flickState.lastDirectDelta, CGPoint(x: 0, y: -560))
        let projected = TargetPipeline.offsetRect(
            cap,
            dx: Double(flickState.lastDirectDelta?.x ?? 0),
            dy: Double(flickState.lastDirectDelta?.y ?? 0)
        )
        if case .scrolledAbove = TargetPipeline.classifyProjectedVisibility(projectedBounds: projected, viewport: viewport) {
            // Expected offscreen classification.
        } else {
            XCTFail("Expected .scrolledAbove after fast flick past sticky runway, got bounds \(projected)")
        }
    }

    func testStickyAnchorLosingItsElementStopsFollowingTheViewport() {
        let frame = RectF(x: 100, y: 120, width: 140, height: 45)
        var state = TargetPipeline.DirectAnchorTrackingState(
            isCurrentlyStationary: true, lastDirectDelta: .zero,
            lastDirectObservationShift: CGPoint(x: 0, y: -40)
        )
        var previousY: CGFloat = -40
        for travel in [0, 6, 18, 30, 100] {
            let current = CGPoint(x: 0, y: -40 - travel)
            state.advanceForWheel(dx: 0, dy: current.y - previousY)
            previousY = current.y
            state = TargetPipeline.stepDirectAnchorTracking(
                state: state, observation: .detachedOrIndeterminate, captureFrame: frame,
                currentShift: current, expectedShift: current, inFlightDelta: .zero, usesContainerOffset: false
            )
            XCTAssertTrue(state.isDirectAnchorDetached)
            XCTAssertEqual(state.isCurrentlyStationary, travel < 24)
            if travel >= 24 {
                let projected = state.lastDirectDelta!.y + current.y - state.lastDirectObservationShift!.y
                XCTAssertEqual(projected, -CGFloat(travel))
            }
        }
    }

    func testTrueFixedHeaderRemainsStationaryAcrossDeepScroll() {
        let viewport = RectF(x: 10, y: 83, width: 1492, height: 889)
        let nav = RectF(x: 120, y: 100, width: 180, height: 32)
        var state = TargetPipeline.DirectAnchorTrackingState()

        for shiftY in [-40.0, -3000.0] {
            let obs = TargetPipeline.classifyDirectAnchorFrame(
                rawFrame: nav,
                captureFrame: nav,
                role: "AXLink",
                viewport: viewport
            )
            XCTAssertEqual(obs, .unclampedInViewport(nav))
            state = TargetPipeline.stepDirectAnchorTracking(
                state: state,
                observation: obs,
                captureFrame: nav,
                currentShift: CGPoint(x: 0, y: shiftY),
                expectedShift: CGPoint(x: 0, y: shiftY),
                inFlightDelta: .zero,
                usesContainerOffset: false
            )
            XCTAssertTrue(state.isCurrentlyStationary)
            XCTAssertFalse(state.isConfirmedDocumentScrolling)
            XCTAssertEqual(state.lastDirectDelta, .zero)
        }

        // Contrast: normal document-scrolling element confirms document scroll while preserving
        // its measured live direct delta so ground truth always overrides content-shift drift.
        let bodyCap = RectF(x: 180, y: 400, width: 320, height: 36)
        let bodyMoved = RectF(x: 180, y: 360, width: 320, height: 36)
        let docState = TargetPipeline.stepDirectAnchorTracking(
            state: TargetPipeline.DirectAnchorTrackingState(),
            observation: TargetPipeline.classifyDirectAnchorFrame(
                rawFrame: bodyMoved,
                captureFrame: bodyCap,
                role: "AXHeading",
                viewport: viewport
            ),
            captureFrame: bodyCap,
            currentShift: CGPoint(x: 0, y: -40),
            expectedShift: CGPoint(x: 0, y: -40),
            inFlightDelta: .zero,
            usesContainerOffset: false
        )
        XCTAssertTrue(docState.isConfirmedDocumentScrolling)
        XCTAssertFalse(docState.isCurrentlyStationary)
        XCTAssertEqual(docState.lastDirectDelta?.y ?? 999, -40.0, accuracy: 0.01)
    }

    func testComputeScrollAreaOffsetRejectsNilScrollbarWhenScrollable() {
        let frame = RectF(x: 0, y: 0, width: 800, height: 600)

        // Vertically scrollable container with missing vertical scrollbar must return nil (never fabricate 0,0).
        XCTAssertNil(
            AXInspector.computeScrollAreaOffset(
                frame: frame,
                contentSize: CGSize(width: 800, height: 2400),
                horizontalValue: nil,
                verticalValue: nil
            )
        )

        // Vertically scrollable container with valid vertical scrollbar succeeds even when horizontal bar is nil.
        let verticalOffset = AXInspector.computeScrollAreaOffset(
            frame: frame,
            contentSize: CGSize(width: 800, height: 2400),
            horizontalValue: nil,
            verticalValue: 0.25
        )
        XCTAssertEqual(verticalOffset?.x ?? -1, 0.0, accuracy: 0.01)
        XCTAssertEqual(verticalOffset?.y ?? -1, 450.0, accuracy: 0.01)

        // Horizontally scrollable container with missing horizontal scrollbar must return nil.
        XCTAssertNil(
            AXInspector.computeScrollAreaOffset(
                frame: frame,
                contentSize: CGSize(width: 1600, height: 600),
                horizontalValue: nil,
                verticalValue: 0.0
            )
        )

        // Horizontally scrollable container with valid horizontal scrollbar succeeds.
        let horizontalOffset = AXInspector.computeScrollAreaOffset(
            frame: frame,
            contentSize: CGSize(width: 1600, height: 600),
            horizontalValue: 0.5,
            verticalValue: nil
        )
        XCTAssertEqual(horizontalOffset?.x ?? -1, 400.0, accuracy: 0.01)
        XCTAssertEqual(horizontalOffset?.y ?? -1, 0.0, accuracy: 0.01)

        // Non-scrollable container returns nil.
        XCTAssertNil(
            AXInspector.computeScrollAreaOffset(
                frame: frame,
                contentSize: CGSize(width: 800, height: 600),
                horizontalValue: 0.0,
                verticalValue: 0.0
            )
        )
    }

    func testTallXComTweetQualifiesAsDirectAnchorAndTracksTopClippingAndVirtualization() {
        let viewport = RectF(x: 10, y: 43, width: 1492, height: 929)
        let tweet1 = RectF(x: 352, y: 172, width: 623, height: 687)

        // Exact Pin #1 geometry from x.com (height 687pt, both edges unclamped inside 43..972) qualifies.
        XCTAssertTrue(
            AXInspector.isEligibleDirectAnchorFrame(
                frame: tweet1,
                role: "AXGroup",
                viewport: viewport
            )
        )
        // Main landmark & full-viewport both-edges-clamped wrappers are rejected.
        XCTAssertFalse(
            AXInspector.isEligibleDirectAnchorFrame(
                frame: viewport,
                role: "AXGroup",
                subrole: "AXLandmarkMain",
                viewport: viewport
            )
        )
        XCTAssertFalse(
            AXInspector.isEligibleDirectAnchorFrame(
                frame: viewport,
                role: "AXGroup",
                viewport: viewport
            )
        )

        // Full-bleed bottom-clipped element (#footerImg) qualifies via its unclamped top edge
        // and tracks -200pt cleanly even as its height expands upon scrolling into full view.
        let footerVP = RectF(x: 10, y: 83, width: 1492, height: 889)
        let footerCap = RectF(x: 10, y: 338, width: 1492, height: 634)
        XCTAssertTrue(
            AXInspector.isEligibleDirectAnchorFrame(
                frame: footerCap,
                role: "AXImage",
                viewport: footerVP
            )
        )
        let footerLive = RectF(x: 10, y: 138, width: 1492, height: 750)
        let footerObs = TargetPipeline.classifyDirectAnchorFrame(
            rawFrame: footerLive,
            captureFrame: footerCap,
            role: "AXImage",
            viewport: footerVP
        )
        XCTAssertEqual(footerObs, .bottomClipped(rawFrame: footerLive))
        let footerState = TargetPipeline.stepDirectAnchorTracking(
            state: TargetPipeline.DirectAnchorTrackingState(),
            observation: footerObs,
            captureFrame: footerCap,
            currentShift: CGPoint(x: 0, y: -200),
            expectedShift: CGPoint(x: 0, y: -200),
            inFlightDelta: .zero,
            usesContainerOffset: false
        )
        XCTAssertEqual(footerState.lastDirectDelta?.y ?? 999, -200.0, accuracy: 0.01)

        // Step tweet1 through -80pt unclamped, -300pt top-clipped, and virtualized DOM unmount.
        var state = TargetPipeline.DirectAnchorTrackingState()
        let moved80 = RectF(x: 352, y: 92, width: 623, height: 687)
        let obs80 = TargetPipeline.classifyDirectAnchorFrame(
            rawFrame: moved80,
            captureFrame: tweet1,
            role: "AXGroup",
            viewport: viewport
        )
        XCTAssertEqual(obs80, .unclampedInViewport(moved80))
        state = TargetPipeline.stepDirectAnchorTracking(
            state: state,
            observation: obs80,
            captureFrame: tweet1,
            currentShift: CGPoint(x: 0, y: -80),
            expectedShift: CGPoint(x: 0, y: -80),
            inFlightDelta: .zero,
            usesContainerOffset: false
        )
        XCTAssertFalse(state.isDirectAnchorDetached)
        XCTAssertEqual(state.lastDirectDelta?.y ?? 999, -80.0, accuracy: 0.01)

        let topClipped300 = RectF(x: 352, y: 43, width: 623, height: 516)
        let obs300 = TargetPipeline.classifyDirectAnchorFrame(
            rawFrame: topClipped300,
            captureFrame: tweet1,
            role: "AXGroup",
            viewport: viewport
        )
        XCTAssertEqual(obs300, .topClipped(rawFrame: topClipped300))
        state = TargetPipeline.stepDirectAnchorTracking(
            state: state,
            observation: obs300,
            captureFrame: tweet1,
            currentShift: CGPoint(x: 0, y: -300),
            expectedShift: CGPoint(x: 0, y: -300),
            inFlightDelta: .zero,
            usesContainerOffset: false
        )
        XCTAssertFalse(state.isDirectAnchorDetached)
        XCTAssertEqual(state.lastDirectDelta?.y ?? 999, -300.0, accuracy: 0.01)

        let obsUnmounted = TargetPipeline.classifyDirectAnchorFrame(
            rawFrame: RectF(x: 0, y: 0, width: 0, height: 0),
            captureFrame: tweet1,
            role: "AXGroup",
            viewport: viewport
        )
        XCTAssertEqual(obsUnmounted, .detachedOrIndeterminate)
        state = TargetPipeline.stepDirectAnchorTracking(
            state: state,
            observation: obsUnmounted,
            captureFrame: tweet1,
            currentShift: CGPoint(x: 0, y: -1200),
            expectedShift: CGPoint(x: 0, y: -1200),
            inFlightDelta: .zero,
            usesContainerOffset: false
        )
        XCTAssertTrue(state.isDirectAnchorDetached)
        XCTAssertEqual(state.lastDirectDelta?.y ?? 999, -300.0, accuracy: 0.01)
    }

    func testSolveConsensusContentShiftNeverSnapsBackOnSixStationarySidebarLeaves() {
        let sidebarSamples = [
            RectF(x: 64, y: 120, width: 160, height: 32),
            RectF(x: 64, y: 184, width: 160, height: 32),
            RectF(x: 64, y: 312, width: 160, height: 32),
            RectF(x: 64, y: 440, width: 160, height: 32),
            RectF(x: 64, y: 568, width: 160, height: 32),
            RectF(x: 64, y: 740, width: 160, height: 48),
        ].map { rect in
            TargetPipeline.RelayShiftSample(baseShift: .zero, captureFrame: rect, liveFrame: rect)
        }

        // Downward scroll must never snap back to (0, 0) even with 6 stationary sidebar leaves.
        XCTAssertNil(
            TargetPipeline.solveConsensusContentShift(samples: sidebarSamples, previousShift: CGPoint(x: 0, y: -60))
        )
        XCTAssertNil(
            TargetPipeline.solveConsensusContentShift(samples: sidebarSamples, previousShift: CGPoint(x: 0, y: -480))
        )
        XCTAssertNil(
            TargetPipeline.solveConsensusContentShift(samples: sidebarSamples, previousShift: CGPoint(x: 0, y: -2400))
        )

        // Top-of-page rubber-band overshoot (+45) still settles cleanly back to (0, 0).
        let rubberBand = TargetPipeline.solveConsensusContentShift(
            samples: sidebarSamples,
            previousShift: CGPoint(x: 0, y: 45)
        )
        XCTAssertEqual(rubberBand?.x ?? 999, 0.0, accuracy: 0.01)
        XCTAssertEqual(rubberBand?.y ?? 999, 0.0, accuracy: 0.01)

        // Tiny subpixel settle (-6pt) still settles to (0, 0).
        let microSettle = TargetPipeline.solveConsensusContentShift(
            samples: sidebarSamples,
            previousShift: CGPoint(x: 0, y: -6)
        )
        XCTAssertEqual(microSettle?.x ?? 999, 0.0, accuracy: 0.01)
        XCTAssertEqual(microSettle?.y ?? 999, 0.0, accuracy: 0.01)
    }

    func testDelayedStickyRightSidebarAtMinus140NeverHijacksDeepScrollConsensus() {
        // Reproduces x.com's right sidebar (sidebarColumn): scrolled -140pt initially, then
        // froze at -140pt (liveFrame == previousLiveFrame) while center feed scrolled to -620pt.
        let frozenRightSidebar = [
            (capY: 220.0, stuckY: 80.0),
            (capY: 360.0, stuckY: 220.0),
            (capY: 500.0, stuckY: 360.0),
            (capY: 640.0, stuckY: 500.0),
        ].map { item in
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 1060, y: item.capY, width: 280, height: 32),
                liveFrame: RectF(x: 1060, y: item.stuckY, width: 280, height: 32),
                previousLiveFrame: RectF(x: 1060, y: item.stuckY, width: 280, height: 32)
            )
        }

        // 4 frozen right-sidebar leaves alone must return nil instead of snapping -620 back to -140.
        XCTAssertNil(
            TargetPipeline.solveConsensusContentShift(
                samples: frozenRightSidebar,
                previousShift: CGPoint(x: 0, y: -620)
            )
        )

        // 4 frozen right-sidebar leaves (-140) + 2 actively scrolling center-feed leaves (-620)
        // must lock onto -620 (both with previousLiveFrame and even without it via cluster filtering).
        let centerFeed = [
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 360, y: 840, width: 580, height: 40),
                liveFrame: RectF(x: 360, y: 220, width: 580, height: 40),
                previousLiveFrame: RectF(x: 360, y: 460, width: 580, height: 40)
            ),
            TargetPipeline.RelayShiftSample(
                baseShift: .zero,
                captureFrame: RectF(x: 360, y: 960, width: 580, height: 40),
                liveFrame: RectF(x: 360, y: 340, width: 580, height: 40),
                previousLiveFrame: RectF(x: 360, y: 580, width: 580, height: 40)
            ),
        ]
        let solvedDeep = TargetPipeline.solveConsensusContentShift(
            samples: frozenRightSidebar + centerFeed,
            previousShift: CGPoint(x: 0, y: -620)
        )
        XCTAssertEqual(solvedDeep?.x ?? 999, 0.0, accuracy: 0.01)
        XCTAssertEqual(solvedDeep?.y ?? 999, -620.0, accuracy: 0.01)

        // Keyboard scroll (previousShift == .zero) with 3 stationary sidebar leaves + 1 moved leaf (-420).
        let keyboardSamples = [
            TargetPipeline.RelayShiftSample(baseShift: .zero, captureFrame: RectF(x: 64, y: 120, width: 160, height: 32), liveFrame: RectF(x: 64, y: 120, width: 160, height: 32)),
            TargetPipeline.RelayShiftSample(baseShift: .zero, captureFrame: RectF(x: 64, y: 240, width: 160, height: 32), liveFrame: RectF(x: 64, y: 240, width: 160, height: 32)),
            TargetPipeline.RelayShiftSample(baseShift: .zero, captureFrame: RectF(x: 64, y: 360, width: 160, height: 32), liveFrame: RectF(x: 64, y: 360, width: 160, height: 32)),
            TargetPipeline.RelayShiftSample(baseShift: .zero, captureFrame: RectF(x: 360, y: 660, width: 580, height: 36), liveFrame: RectF(x: 360, y: 240, width: 580, height: 36)),
        ]
        let solvedKeyboard = TargetPipeline.solveConsensusContentShift(
            samples: keyboardSamples,
            previousShift: .zero
        )
        XCTAssertEqual(solvedKeyboard?.x ?? 999, 0.0, accuracy: 0.01)
        XCTAssertEqual(solvedKeyboard?.y ?? 999, -420.0, accuracy: 0.01)
    }

    func testRegionDirectAnchorCandidateRejectsAXListColumnWrapperAndStickyTopBar() {
        let viewport = RectF(x: 10, y: 43, width: 1492, height: 929)
        let regionHint = RectF(x: 360, y: 200, width: 580, height: 300)

        // Rejects x.com's AXList timeline container (starts below 53px sticky bar, clamped at bottom).
        XCTAssertFalse(
            AXInspector.isEligibleDirectAnchorCandidate(
                frame: RectF(x: 332, y: 96, width: 660, height: 876),
                role: "AXList",
                viewport: viewport,
                targetBoundsHint: regionHint,
                isRegionTarget: true
            )
        )
        // Rejects plain-div sticky top header ("← Post", height 53px at vp.y).
        XCTAssertFalse(
            AXInspector.isEligibleDirectAnchorCandidate(
                frame: RectF(x: 332, y: 43, width: 660, height: 53),
                role: "AXGroup",
                viewport: viewport,
                targetBoundsHint: regionHint,
                isRegionTarget: true
            )
        )
        // Rejects any node whose ancestor chain includes <header role="banner">.
        XCTAssertFalse(
            AXInspector.isEligibleDirectAnchorCandidate(
                frame: RectF(x: 380, y: 220, width: 160, height: 36),
                role: "AXLink",
                ancestorRolesAndSubroles: ["AXLink", "AXGroup", "AXLandmarkBanner"],
                viewport: viewport,
                targetBoundsHint: regionHint,
                isRegionTarget: true
            )
        )
        // Rejects off-column right-sidebar card ("Relevant people") outside the region.
        XCTAssertFalse(
            AXInspector.isEligibleDirectAnchorCandidate(
                frame: RectF(x: 1020, y: 220, width: 320, height: 180),
                role: "AXGroup",
                viewport: viewport,
                targetBoundsHint: regionHint,
                isRegionTarget: true
            )
        )
        // Accepts center-column tweet text inside the drawn region.
        XCTAssertTrue(
            AXInspector.isEligibleDirectAnchorCandidate(
                frame: RectF(x: 352, y: 172, width: 623, height: 687),
                role: "AXGroup",
                viewport: viewport,
                targetBoundsHint: regionHint,
                isRegionTarget: true
            )
        )
    }

    func testRelayPoolAcceptsTallCenterColumnLeafAndRejectsStickyChromeAndListWrappers() {
        let viewport = RectF(x: 10, y: 43, width: 1492, height: 929)

        // Tall narrow center-column tweet card (620x640) inside interior vertical margins qualifies for relay pool.
        XCTAssertTrue(
            AXInspector.isUnclampedRigidLeaf(
                frame: RectF(x: 352, y: 120, width: 620, height: 640),
                role: "AXGroup",
                viewport: viewport,
                forRelayPool: true
            )
        )
        // Top sticky bar inside the 64pt top margin is rejected for relay pool.
        XCTAssertFalse(
            AXInspector.isUnclampedRigidLeaf(
                frame: RectF(x: 332, y: 43, width: 660, height: 53),
                role: "AXGroup",
                viewport: viewport,
                forRelayPool: true
            )
        )
        // AXList wrapper and AXLandmarkBanner / AXLandmarkComplementary are rejected for relay pool.
        XCTAssertFalse(
            AXInspector.isUnclampedRigidLeaf(
                frame: RectF(x: 332, y: 120, width: 660, height: 400),
                role: "AXList",
                viewport: viewport,
                forRelayPool: true
            )
        )
        XCTAssertFalse(
            AXInspector.isUnclampedRigidLeaf(
                frame: RectF(x: 1030, y: 140, width: 320, height: 220),
                role: "AXGroup",
                subrole: "AXLandmarkComplementary",
                viewport: viewport,
                forRelayPool: true
            )
        )
    }

    func testFirstDirectAnchorExitRoundTripsAfterAFastFlickInEitherDirection() throws {
        let capture = RectF(x: 200, y: 350, width: 240, height: 40)
        let captureShift = CGPoint(x: 17, y: -235)
        let exits: [(TargetPipeline.DirectAnchorObservation, CGPoint)] = [
            (.exitedAboveViewport(viewportTop: 100), CGPoint(x: -3.5, y: -600)),
            (.exitedBelowViewport(viewportBottom: 640), CGPoint(x: 3.5, y: 600)),
        ]
        for (observation, travel) in exits {
            let shift = CGPoint(x: captureShift.x + travel.x, y: captureShift.y + travel.y)
            let state = TargetPipeline.stepDirectAnchorTracking(
                state: .init(),
                observation: observation,
                captureFrame: capture,
                currentShift: shift,
                expectedShift: travel,
                inFlightDelta: .zero,
                usesContainerOffset: false
            )
            let delta = try XCTUnwrap(state.lastDirectDelta)
            let observed = try XCTUnwrap(state.lastDirectObservationShift)
            XCTAssertEqual(delta, travel)
            XCTAssertEqual(observed, shift)

            // Until the pin returns within 280pt of the viewport, the coordinator
            // projects from this sample without polling AX again.
            let returned = TargetPipeline.offsetRect(
                capture,
                dx: Double(delta.x + (captureShift.x - observed.x)),
                dy: Double(delta.y + (captureShift.y - observed.y))
            )
            XCTAssertEqual(returned, capture)
        }
    }

    func testFirstDirectAnchorExitCountsInFlightWheelMotionOnceWithOrWithoutConsensus() {
        let captureShift = CGPoint(x: 60, y: -140)
        let observed = CGPoint(x: 44, y: -780)
        let inFlight = CGPoint(x: -3, y: -40)
        let travel = CGPoint(x: -16, y: -640)
        // With relay consensus the expected shift excludes in-flight ticks and
        // may lag the wheel. Without consensus it already includes those ticks.
        for hasConsensus in [true, false] {
            let state = TargetPipeline.stepDirectAnchorTracking(
                state: .init(),
                observation: .exitedAboveViewport(viewportTop: 100),
                captureFrame: RectF(x: 200, y: 350, width: 240, height: 40),
                currentShift: hasConsensus ? CGPoint(x: 44, y: -820) : observed,
                expectedShift: hasConsensus ? CGPoint(x: -13, y: -600) : travel,
                inFlightDelta: inFlight,
                usesContainerOffset: false,
                observationShift: observed,
                captureContentShift: captureShift
            )
            XCTAssertEqual(state.lastDirectDelta, travel)
            XCTAssertEqual(state.lastDirectObservationShift, observed)
        }
    }

    func testDirectAnchorExitClampsToEdgeThenAdvancesOnlyByNewTravel() {
        let capture = RectF(x: 200, y: 350, width: 240, height: 40)
        let exits: [(TargetPipeline.DirectAnchorObservation, CGFloat)] = [
            (.exitedAboveViewport(viewportTop: 100), -1),
            (.exitedBelowViewport(viewportBottom: 640), 1),
        ]
        for (observation, direction) in exits {
            let firstShift = CGPoint(x: 2, y: direction * 180)
            let first = TargetPipeline.stepDirectAnchorTracking(
                state: .init(),
                observation: observation,
                captureFrame: capture,
                currentShift: firstShift,
                expectedShift: firstShift,
                inFlightDelta: .zero,
                usesContainerOffset: true,
                captureContentShift: CGPoint(x: 100, y: -450)
            )
            // An exited AX frame places the nearest edge at least 8pt outside the viewport.
            XCTAssertEqual(first.lastDirectDelta, CGPoint(x: 2, y: direction * 298))

            let nextShift = CGPoint(x: 5, y: direction * 250)
            let next = TargetPipeline.stepDirectAnchorTracking(
                state: first,
                observation: observation,
                captureFrame: capture,
                currentShift: nextShift,
                expectedShift: nextShift,
                inFlightDelta: .zero,
                usesContainerOffset: true
            )
            XCTAssertEqual(next.lastDirectDelta, CGPoint(x: 5, y: direction * 368))
            XCTAssertEqual(next.lastDirectObservationShift, nextShift)
        }
    }

    func testDirectAnchorObservationShiftPreventsStaleBrowserCacheOffset() {
        let captureFrame = RectF(x: 340, y: 150, width: 600, height: 46)
        let vpTop = 0.0

        // Browser AX cache is still at scrollY=140 (-140pt) while speculative wheel shift is -380pt.
        let step1 = TargetPipeline.stepDirectAnchorTracking(
            state: TargetPipeline.DirectAnchorTrackingState(),
            observation: .unclampedInViewport(RectF(x: 340, y: 10, width: 600, height: 46)),
            captureFrame: captureFrame,
            currentShift: CGPoint(x: 0, y: -380),
            expectedShift: CGPoint(x: 0, y: -140),
            inFlightDelta: .zero,
            usesContainerOffset: false,
            observationShift: CGPoint(x: 0, y: -140)
        )
        XCTAssertEqual(step1.lastDirectDelta?.y ?? 999, -140, accuracy: 0.01)
        XCTAssertEqual(step1.lastDirectObservationShift?.y ?? 999, -140, accuracy: 0.01)

        // Browser AX catches up to scrollY=380 (-380pt) and the short AXStaticText exits above viewport.
        let step2 = TargetPipeline.stepDirectAnchorTracking(
            state: step1,
            observation: .exitedAboveViewport(viewportTop: vpTop),
            captureFrame: captureFrame,
            currentShift: CGPoint(x: 0, y: -380),
            expectedShift: CGPoint(x: 0, y: -380),
            inFlightDelta: .zero,
            usesContainerOffset: false,
            observationShift: CGPoint(x: 0, y: -380)
        )
        XCTAssertEqual(step2.lastDirectDelta?.y ?? 999, -380, accuracy: 0.01)
        XCTAssertEqual(step2.lastDirectObservationShift?.y ?? 999, -380, accuracy: 0.01)
    }
}
