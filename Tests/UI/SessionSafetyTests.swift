import AppKit
import ReticleCore
import ReticleInspect
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

/// User actions against an isolated on-disk store. No captured desktop content
/// or system clipboard is involved, including the asynchronous export checks.
final class SessionSafetyTests: XCTestCase {
    func testLastPointerPositionSurvivesASlowLookup() throws {
        var queue = HoverInspectionQueue()
        queue.move(to: .zero)
        let first = try XCTUnwrap(queue.takeNext())
        // Simulate a busy AX server while a display refreshes 120 times.
        for x in 1...120 {
            queue.move(to: CGPoint(x: x * 2, y: 64))
            XCTAssertNil(queue.takeNext())
        }
        XCTAssertFalse(queue.complete(first))
        let final = try XCTUnwrap(queue.takeNext())
        XCTAssertEqual(final.point, CGPoint(x: 240, y: 64))
        XCTAssertTrue(queue.complete(final))
        XCTAssertNil(queue.takeNext())
        queue.move(to: final.point)
        XCTAssertNil(queue.takeNext())
    }

    func testReturningToFirstPointCancelsAnIntermediateHover() throws {
        var queue = HoverInspectionQueue()
        queue.move(to: .zero)
        let first = try XCTUnwrap(queue.takeNext())
        queue.move(to: CGPoint(x: 45, y: 31))
        queue.move(to: .zero)
        XCTAssertTrue(queue.complete(first))
        XCTAssertNil(queue.takeNext())
    }

    func testHoverInvalidationRechecksTheSamePointWithoutUsingOldResults() throws {
        var queue = HoverInspectionQueue()
        queue.move(to: .zero)
        let old = try XCTUnwrap(queue.takeNext())
        queue.move(to: CGPoint(x: 100, y: 100))
        queue.invalidate()
        queue.move(to: .zero)
        XCTAssertNil(queue.takeNext())
        XCTAssertFalse(queue.complete(old))
        let fresh = try XCTUnwrap(queue.takeNext())
        XCTAssertNotEqual(old, fresh)
        XCTAssertEqual(fresh.point, .zero)
        XCTAssertTrue(queue.complete(fresh))
        queue.invalidate()
        XCTAssertNil(queue.takeNext())
    }

    private func makeSession() -> AnnotationSession {
        let pins = (1...3).map {
            Annotation(
                id: "p\($0)", pinNumber: $0, sessionId: "local", kind: .region,
                status: $0 == 3 ? .dismissed : .pending,
                comment: "Caption \($0)", bounds: RectF(x: 32, y: 56, width: 65, height: 24)
            )
        }
        return AnnotationSession(
            id: "local", title: "Fixture", surface: .init(surfaceKind: .nativeMacOS, appName: "Mock"),
            annotations: pins, frozen: false
        )
    }

    @MainActor
    private func makeCoordinator(
        clear: Bool = false
    ) throws -> (coordinator: OverlayCoordinator, board: NSPasteboard, panel: OverlayCanvasPanel) {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AnnotationStore(homeDir: directory.path)
        let clips = ClipCache(cacheDir: directory.appendingPathComponent("clips").path)
        let board = NSPasteboard.withUniqueName()
        let coordinator = OverlayCoordinator(store: store, clipCache: clips, pasteboard: board)
        let panel = OverlayCanvasPanel(
            contentRect: NSRect(x: -3000, y: -3000, width: 480, height: 320), coordinator: coordinator
        )
        let initial = try store.createSession(makeSession())
        coordinator.configureOffscreenSession(initial, canvas: panel, mode: .region, persisted: true, clearAfterCopy: clear)
        addTeardownBlock { @MainActor in
            await coordinator.flushPendingPersistence()
            await coordinator.finishPendingCopy()
            await coordinator.exporter.finishLastSessionCopy()
            board.releaseGlobally()
            XCTAssertFalse(panel.isVisible)
            panel.close()
            try FileManager.default.removeItem(at: directory)
        }
        return (coordinator, board, panel)
    }

    private func makeCapture(secret: CGFloat = 0.85, scale: Double = 2) throws -> CaptureSessionBootstrap {
        let view = RectF(x: -160, y: 28, width: 160, height: 100)
        let field = RectF(x: -100, y: 52, width: 40, height: 19)
        let pixels = try XCTUnwrap(CGContext(
            data: nil, width: Int(160 * scale), height: Int(100 * scale), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        pixels.scaleBy(x: scale, y: scale)
        pixels.setFillColor(CGColor(gray: 0.24, alpha: 1))
        pixels.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        pixels.setFillColor(CGColor(gray: secret, alpha: 1))
        pixels.fill(CGRect(x: 60, y: 57, width: 40, height: 19))
        let surface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS, appName: "Mock", windowBounds: view, displayScale: scale
        )
        return CaptureSessionBootstrap(
            surface: surface, frozenImage: SendableCGImage(try XCTUnwrap(pixels.makeImage())),
            displayID: 1, displayBounds: view, imageOriginPoints: CGPoint(x: -160, y: 28),
            displayScale: scale, warmUp: AXWarmUpSnapshot(pid: 42, cachedElements: [
                TargetElementMeta(role: "AXTextField", subrole: "AXSecureTextField", screenRect: field)
            ]), permissions: .init(screenRecording: true, accessibility: true), captureError: nil, activationDurationMs: 0
        )
    }

    @MainActor
    func testDeclineStopsRetriesAndCannotAttachAPreviousFrameToNewPins() async throws {
        let (overlay, board, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let session = AnnotationSession(id: "declined", title: "Mixed access", surface: capture.surface, frozen: false)
        overlay.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        let draft = AnnotationDraft(kind: .region, bounds: .init(x: -130, y: 58, width: 20, height: 24),
                                    targets: [], surface: capture.surface)
        overlay.saveNewAnnotation(from: draft, comment: "Before")
        await overlay.flushPendingPersistence()
        let first = try XCTUnwrap(overlay.session?.annotations.first)
        XCTAssertNotNil(first.cropImagePath)

        var calls = 0
        overlay.captureLiveDisplay = { _ in
            calls += 1
            throw ScreenCaptureError.permissionDenied
        }
        for _ in 0..<4 {
            let result = await overlay.refreshLiveFrameOnlyForEnrichment()
            XCTAssertEqual(result?.bootstrap.captureSuspension, .permissionDenied)
            XCTAssertFalse(try XCTUnwrap(result?.bootstrap.permissions.screenRecording))
            XCTAssertEqual(result?.bootstrap.permissions.accessibility, true)
            XCTAssertNil(result?.bootstrap.frozenImage)
            XCTAssertNil(result?.frameID)
        }
        XCTAssertEqual(calls, 1)
        XCTAssertNil(overlay.currentFrameID)
        XCTAssertFalse(overlay.lastLiveCaptureDeclined, "A negative preflight is ordinary missing access")
        overlay.saveNewAnnotation(from: draft, comment: "After")
        await overlay.flushPendingPersistence()
        let stored = try XCTUnwrap(overlay.store.getSession(id: session.id))
        let second = try XCTUnwrap(stored.annotations.last)
        XCTAssertEqual(stored.annotations.first?.cropImagePath, first.cropImagePath)
        XCTAssertNotNil(second.frameId)
        XCTAssertNotEqual(first.frameId, second.frameId)
        XCTAssertNil(second.cropImagePath)
        XCTAssertNil(second.clipId)
        let result = try await overlay.exporter.exportSessionAsync(
            stored, frozenImage: capture.frozenImage, imageOriginPoints: capture.imageOriginPoints,
            verbosity: .standard, copyToPasteboard: false, activeFrameID: first.frameId, persistToStore: false
        )
        XCTAssertNotNil(result.session.annotations.first?.cropImagePath)
        XCTAssertNil(result.session.annotations.last?.cropImagePath)
        overlay.copySingleAnnotationCrop(id: second.id)
        await overlay.finishPendingCopy()
        XCTAssertNil(board.data(forType: .png))
        XCTAssertTrue(try XCTUnwrap(board.string(forType: .string)).contains("After"))
    }

    @MainActor
    func testLiveDraftSavedBeforeCaptureCompletesCannotUseThePreviousScreenshot() async throws {
        let (overlay, _, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let fresh = try makeCapture(scale: 1)
        let image = try XCTUnwrap(fresh.frozenImage)
        let draft = AnnotationDraft(kind: .region, bounds: .init(x: -130, y: 58, width: 1, height: 1),
                                    targets: [], surface: capture.surface)
        for decline in [false, true] {
            let session = AnnotationSession(id: decline ? "decline" : "success", title: "Quick pin",
                                            surface: capture.surface, frozen: false)
            overlay.captureLiveDisplay = { _ in
                if decline { throw ScreenCaptureError.userDeclined }
                return ScreenCaptureResult(image: image, displayID: 1, displayBounds: fresh.displayBounds,
                                           displayScale: fresh.displayScale, frontmostWindow: nil)
            }
            overlay.configureOffscreenSession(session, canvas: panel, mode: .region, draft: draft,
                                              capture: capture, enrichRegion: true)
            let original = try XCTUnwrap(overlay.currentFrameID)
            overlay.saveNewAnnotation(from: draft, comment: "No image yet")
            let provisional = try XCTUnwrap(overlay.session?.annotations.first?.frameId)
            XCTAssertNotEqual(provisional, original)
            await overlay.flushPendingPersistence()
            let pin = try XCTUnwrap(overlay.store.getSession(id: session.id)?.annotations.first)
            XCTAssertNotEqual(pin.frameId, original)
            XCTAssertEqual(overlay.lastLiveCaptureDeclined, decline)
            if decline {
                XCTAssertEqual(pin.frameId, provisional)
                XCTAssertNil(pin.cropImagePath)
                XCTAssertNil(pin.clipId)
            } else {
                XCTAssertEqual(pin.frameId, overlay.currentFrameID)
                XCTAssertNotEqual(pin.frameId, provisional)
                XCTAssertNotNil(pin.cropImagePath)
            }
        }
    }

    @MainActor
    func testCancelledDriftIgnoresTransientErrorsButRemembersARefusal() async throws {
        let (overlay, _, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let session = AnnotationSession(id: "drift", title: "Drift", surface: capture.surface, frozen: false)
        overlay.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        let original = try XCTUnwrap(overlay.currentFrameID)
        var calls = 0
        overlay.captureLiveDisplay = { _ in
            calls += 1
            withUnsafeCurrentTask { $0?.cancel() }
            if calls == 1 { throw ScreenCaptureError.displayNotFound }
            throw ScreenCaptureError.userDeclined
        }
        let cancelled = Task { @MainActor in await overlay.captureLiveFrame(forDrift: true) }
        _ = await cancelled.value
        XCTAssertTrue(cancelled.isCancelled)
        XCTAssertNil(overlay.bootstrap?.captureError)
        XCTAssertEqual(overlay.currentFrameID, original)
        let declined = Task { @MainActor in await overlay.captureLiveFrame(forDrift: true) }
        _ = await declined.value
        XCTAssertTrue(declined.isCancelled)
        XCTAssertEqual(overlay.bootstrap?.captureSuspension, .userDeclined)
        XCTAssertTrue(overlay.lastLiveCaptureDeclined)
        XCTAssertNil(overlay.currentFrameID)
        _ = await overlay.captureLiveFrame(forDrift: true)
        _ = await overlay.refreshLiveFrameOnlyForEnrichment()
        XCTAssertEqual(calls, 2)
    }

    @MainActor
    func testLateLiveCaptureCannotUndoAConcurrentRefusalOrReopenAfterSetup() async throws {
        let (overlay, _, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let session = AnnotationSession(id: "late", title: "Late reply", surface: capture.surface, frozen: false)
        let frame = ScreenCaptureResult(image: try XCTUnwrap(capture.frozenImage), displayID: 1,
                                        displayBounds: capture.displayBounds, displayScale: capture.displayScale,
                                        frontmostWindow: nil)
        overlay.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        var calls = 0
        overlay.captureLiveDisplay = { [weak overlay] _ in
            calls += 1
            if calls == 1 {
                _ = await overlay?.refreshLiveFrameOnlyForEnrichment()
                return frame
            }
            throw ScreenCaptureError.userDeclined
        }
        let refused = await overlay.refreshLiveFrameOnlyForEnrichment()
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(refused?.bootstrap.captureError, .userDeclined)
        XCTAssertEqual(refused?.bootstrap.captureSuspension, .userDeclined)
        XCTAssertEqual(refused?.bootstrap.permissions.screenRecording, false)
        XCTAssertNil(refused?.bootstrap.frozenImage)
        XCTAssertNil(overlay.currentFrameID)
        overlay.dismissOverlay()
        XCTAssertTrue(overlay.lastLiveCaptureDeclined)

        overlay.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        XCTAssertFalse(overlay.lastLiveCaptureDeclined)
        var setupCount = 0
        overlay.onShowOnboardingRequested = { [weak overlay] in
            XCTAssertEqual(overlay?.isActive, false)
            setupCount += 1
        }
        overlay.captureLiveDisplay = { [weak overlay] _ in
            overlay?.openPermissionsFromOverlay()
            return frame
        }
        let dismissed = await overlay.refreshLiveFrameOnlyForEnrichment()
        XCTAssertNil(dismissed)
        XCTAssertEqual(setupCount, 1)
        XCTAssertNil(overlay.session)
        XCTAssertNil(overlay.bootstrap)
    }

    @MainActor
    func testFrozenPinUsesItsOwnImageAndTransientFailureDoesNotRevokeAccess() async throws {
        let (overlay, _, panel) = try makeCoordinator()
        let capture = try makeCapture()
        var session = AnnotationSession(id: "frozen", title: "Frozen", surface: capture.surface)
        let frame = ScreenCaptureResult(image: try XCTUnwrap(capture.frozenImage), displayID: 1,
                                        displayBounds: capture.displayBounds, displayScale: capture.displayScale,
                                        frontmostWindow: nil)
        var calls = 0
        overlay.captureLiveDisplay = { _ in
            calls += 1
            if calls == 1 { throw ScreenCaptureError.displayNotFound }
            return frame
        }
        overlay.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        let frozen = await overlay.refreshLiveFrameOnlyForEnrichment()
        XCTAssertEqual(frozen?.frameID, overlay.currentFrameID)
        XCTAssertNotNil(frozen?.bootstrap.frozenImage)
        XCTAssertEqual(calls, 0)
        session.frozen = false
        overlay.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        let transient = await overlay.refreshLiveFrameOnlyForEnrichment()
        XCTAssertNil(transient?.frameID)
        XCTAssertEqual(transient?.bootstrap.captureError, .displayNotFound)
        XCTAssertEqual(transient?.bootstrap.permissions.screenRecording, true)
        _ = await overlay.captureLiveFrame(forDrift: true)
        XCTAssertEqual(calls, 1, "A transient failure must not trigger timer retries")
        let recovered = await overlay.refreshLiveFrameOnlyForEnrichment()
        XCTAssertNotNil(recovered?.frameID)
        XCTAssertNil(recovered?.bootstrap.captureError)
        XCTAssertEqual(calls, 2)
    }

    @MainActor
    func testPreviewIsMemoryOnlyAndCancellingLeavesNoScreenshot() async throws {
        let (coordinator, _, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let empty = AnnotationSession(id: "cancelled", title: "No pin", surface: capture.surface)
        coordinator.configureOffscreenSession(empty, canvas: panel, mode: .region, capture: capture)
        var active = try XCTUnwrap(coordinator.session)
        XCTAssertNil(active.rawFreezeImagePath)
        let id = try XCTUnwrap(coordinator.currentFrameID)
        XCTAssertEqual(coordinator.registerCaptureFrame(from: capture, into: &active), id)
        XCTAssertEqual(active.frames?.count, 1)
        let otherScale = try makeCapture(scale: 1)
        XCTAssertNotEqual(coordinator.registerCaptureFrame(from: otherScale, into: &active), id)
        XCTAssertEqual(active.frames?.count, 1)
        coordinator.dismissOverlay()
        await coordinator.flushPendingPersistence()
        let files = (try? FileManager.default.contentsOfDirectory(atPath: coordinator.store.exportsDir)) ?? []
        XCTAssertTrue(files.isEmpty, "\(files)")
        XCTAssertNil(try coordinator.store.getSession(id: empty.id))
    }

    @MainActor
    func testFailedSubmissionsSurviveDismissalAndRetryExactlyOnce() async throws {
        let (coordinator, _, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let session = AnnotationSession(id: "blocked", title: "Unsaved", surface: capture.surface)
        coordinator.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        let store = coordinator.store
        let fm = FileManager.default
        let backup = store.storeFilePath + ".backup"
        try fm.moveItem(atPath: store.storeFilePath, toPath: backup)
        try fm.createDirectory(atPath: store.storeFilePath, withIntermediateDirectories: false)
        var transitions = [Int]()
        coordinator.onUnsavedPinCountChanged = { transitions.append($0) }
        let draft = AnnotationDraft(
            kind: .region, bounds: .init(x: -130, y: 55, width: 25, height: 18),
            targets: [], surface: capture.surface
        )
        coordinator.saveNewAnnotation(from: draft, comment: "First change.")
        coordinator.saveNewAnnotation(from: draft, comment: "Second change.")
        coordinator.dismissOverlay()
        let mayQuit = await coordinator.prepareToQuit()
        XCTAssertFalse(mayQuit)
        XCTAssertEqual(coordinator.unsavedPinCount, 2)
        XCTAssertEqual(coordinator.unsavedNotes, "First change.\n\nSecond change.")
        XCTAssertEqual(transitions, [1, 2])

        try fm.removeItem(atPath: store.storeFilePath)
        try fm.moveItem(atPath: backup, toPath: store.storeFilePath)
        coordinator.retryUnsavedPins()
        coordinator.retryUnsavedPins()
        let mayQuitNow = await coordinator.prepareToQuit()
        XCTAssertTrue(mayQuitNow)
        XCTAssertEqual(coordinator.unsavedPinCount, 0)
        XCTAssertEqual(coordinator.unsavedNotes, "")
        let fresh = AnnotationStore(homeDir: store.homeDir)
        let saved = try XCTUnwrap(fresh.getSession(id: session.id))
        XCTAssertEqual(saved.annotations.map(\.comment), ["First change.", "Second change."])
        XCTAssertEqual(saved.annotations.map(\.pinNumber), [1, 2])
        XCTAssertEqual(saved.annotations.compactMap(\.eventSeq), [2, 3])
        XCTAssertEqual(try fresh.currentEventSeq(), 3)
        for pin in saved.annotations {
            let path = try XCTUnwrap(pin.cropImagePath)
            XCTAssertTrue(URL(fileURLWithPath: path).lastPathComponent.hasPrefix("masked-"))
            XCTAssertTrue(fm.fileExists(atPath: path))
        }
        XCTAssertEqual(try fresh.getSession(id: "local")?.annotations.count, 3)
    }

    @MainActor
    func testClearAndImmediateDismissalCannotLoseTheQueuedEdit() async throws {
        let (overlay, _, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let initial = AnnotationSession(id: "cleared", title: "Clear fast", surface: capture.surface)
        overlay.configureOffscreenSession(initial, canvas: panel, mode: .region, capture: capture)
        let draft = AnnotationDraft(
            kind: .region, bounds: .init(x: -120, y: 63, width: 24, height: 16), targets: [], surface: capture.surface
        )
        overlay.saveNewAnnotation(from: draft, comment: "Remove me")
        overlay.clearAnnotations()
        XCTAssertEqual(overlay.copyablePinCount, 0)
        XCTAssertTrue(overlay.canUndoRemoval)
        overlay.dismissOverlay()
        await overlay.flushPendingPersistence()
        XCTAssertEqual(try overlay.store.getSession(id: initial.id)?.annotations.count, 0)
        XCTAssertEqual(overlay.unsavedPinCount, 0)
    }

    @MainActor
    func testUndoQueuedBeforeTheFirstWriteCompletesSurvivesDismissal() async throws {
        let (overlay, _, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let session = AnnotationSession(id: "undo", title: "Undo fast", surface: capture.surface)
        overlay.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        let draft = AnnotationDraft(
            kind: .region, bounds: .init(x: -142, y: 64, width: 19, height: 29), targets: [], surface: capture.surface
        )
        overlay.saveNewAnnotation(from: draft, comment: "Keep this.")
        let first = try XCTUnwrap(overlay.session?.annotations.first)
        overlay.clearAnnotations()
        overlay.undoRemoval()
        XCTAssertEqual(overlay.session?.annotations.first?.id, first.id)
        overlay.dismissOverlay()
        await overlay.flushPendingPersistence()
        let stored = try XCTUnwrap(overlay.store.getSession(id: session.id))
        XCTAssertEqual(stored.annotations.map(\.id), [first.id])
        XCTAssertEqual(stored.annotations.first?.comment, first.comment)
        XCTAssertNotNil(stored.annotations.first?.cropImagePath)
        XCTAssertEqual(try overlay.store.currentEventSeq(), 4)
    }

    @MainActor
    func testClearingAnUnsavedPinRetiresItsRetryEvenWhenStoreIsStillBlocked() async throws {
        let (overlay, _, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let session = AnnotationSession(id: "never-saved", title: "Clear local", surface: capture.surface)
        overlay.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        let fm = FileManager.default, path = overlay.store.storeFilePath
        try fm.moveItem(atPath: path, toPath: path + ".backup")
        try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
        let draft = AnnotationDraft(
            kind: .region, bounds: .init(x: -148, y: 51, width: 20, height: 14), targets: [], surface: capture.surface
        )
        overlay.saveNewAnnotation(from: draft, comment: "Don’t recover me.")
        await overlay.flushPendingPersistence()
        XCTAssertEqual(overlay.unsavedPinCount, 1)
        overlay.clearAnnotations()
        await overlay.flushPendingPersistence()
        XCTAssertEqual(overlay.unsavedPinCount, 0)
        overlay.undoRemoval()
        await overlay.flushPendingPersistence()
        XCTAssertEqual(overlay.unsavedPinCount, 1)
        overlay.clearAnnotations()
        overlay.retryUnsavedPins()
        overlay.dismissOverlay()
        try fm.removeItem(atPath: path)
        try fm.moveItem(atPath: path + ".backup", toPath: path)
        let quit = await overlay.prepareToQuit()
        XCTAssertTrue(quit)
        XCTAssertEqual(overlay.unsavedPinCount, 0)
        XCTAssertNil(try overlay.store.getSession(id: session.id))
    }

    @MainActor
    func testImmediateQuitCompletesRapidPinsAndBothImageQueues() async throws {
        let (coordinator, _, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let session = AnnotationSession(id: "quit", title: "Rapid pins", surface: capture.surface)
        coordinator.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        for index in 1...4 {
            let draft = AnnotationDraft(
                kind: .region, bounds: .init(x: -152 + Double(index) * 20, y: 70, width: 18, height: 14),
                targets: [], surface: capture.surface
            )
            coordinator.saveNewAnnotation(from: draft, comment: "Pin \(index)")
        }
        coordinator.dismissOverlay()
        let mayQuit = await coordinator.prepareToQuit()
        XCTAssertTrue(mayQuit)
        XCTAssertFalse(coordinator.isPersisting)
        let fresh = AnnotationStore(homeDir: coordinator.store.homeDir)
        let saved = try XCTUnwrap(fresh.getSession(id: session.id))
        XCTAssertEqual(saved.annotations.map(\.pinNumber), [1, 2, 3, 4])
        XCTAssertEqual(saved.annotations.compactMap(\.cropImagePath).count, 4)
        XCTAssertEqual(try fresh.currentEventSeq(), 5)
        let frame = try XCTUnwrap(saved.frames?.first)
        XCTAssertEqual(frame.compositeFingerprint, CaptureFrame.makeCompositeFingerprint(
            annotations: saved.annotations, markerColor: .blue,
            windowBounds: frame.windowBounds, webAreaFrame: frame.webAreaFrame
        ))
        for path in [frame.rawImagePath, frame.compositeImagePath] + saved.annotations.map(\.cropImagePath) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(path)))
        }
    }

    @MainActor
    func testSavedImagesMaskANearbyFieldAndSurviveReopening() async throws {
        let (coordinator, board, panel) = try makeCoordinator()
        var previous: [Data]?
        for (id, secret) in [("first", CGFloat(0.02)), ("second", CGFloat(0.94))] {
            let capture = try makeCapture(secret: secret)
            let empty = AnnotationSession(id: id, title: "Masked pin", surface: capture.surface)
            coordinator.configureOffscreenSession(empty, canvas: panel, mode: .region, capture: capture)
            let draft = AnnotationDraft(
                kind: .region, bounds: RectF(x: -134, y: 54, width: 26, height: 16), targets: [], surface: capture.surface
            )
            coordinator.saveNewAnnotation(from: draft, comment: "Align this control.")
            await coordinator.flushPendingPersistence()
            let reopened = AnnotationStore(homeDir: coordinator.store.homeDir)
            let saved = try XCTUnwrap(reopened.getSession(id: id))
            let pin = try XCTUnwrap(saved.annotations.first)
            XCTAssertEqual(pin.comment, "Align this control.")
            XCTAssertEqual(saved.imageRedactions(for: pin.frameId).bounds.count, 1)
            let outputs = try [saved.rawFreezeImagePath, pin.cropImagePath, saved.compositeImagePath].map { path in
                let url = URL(fileURLWithPath: try XCTUnwrap(path))
                XCTAssertTrue(url.lastPathComponent.hasPrefix("masked-"))
                return try Data(contentsOf: url)
            }
            if let previous { XCTAssertEqual(previous, outputs, "Only the secure pixels changed") }
            previous = outputs
            let fresh = try XCTUnwrap(coordinator.session)
            let rebound = try await coordinator.exporter.exportSessionAsync(
                fresh, frozenImage: nil, imageOriginPoints: capture.imageOriginPoints, verbosity: .compact,
                copyToPasteboard: false, activeFrameID: pin.frameId, persistToStore: false
            )
            XCTAssertEqual(rebound.compositePNG, outputs[2])
            coordinator.dismissOverlay()
        }
        XCTAssertTrue(coordinator.exporter.copyLastSessionFromStore(verbosity: .compact))
        XCTAssertTrue(try XCTUnwrap(board.string(forType: .string)).contains("Align this control."))
        board.clearContents()
        XCTAssertTrue(board.setString("A newer copy", forType: .string))
        await coordinator.exporter.finishLastSessionCopy()
        XCTAssertEqual(board.string(forType: .string), "A newer copy")
        XCTAssertNil(board.data(forType: .png))
        XCTAssertTrue(coordinator.exporter.copyLastSessionFromStore(verbosity: .compact))
        await coordinator.exporter.finishLastSessionCopy()
        XCTAssertEqual(board.data(forType: .png), previous?[2])
    }

    @MainActor
    func testRemovalAndUndoKeepConcurrentThreadAndPersist() async throws {
        let (coordinator, _, _) = try makeCoordinator()
        let store = coordinator.store
        XCTAssertEqual(coordinator.copyablePinCount, 2)
        coordinator.deleteAnnotation(id: "p1")
        XCTAssertTrue(coordinator.canUndoRemoval)
        XCTAssertFalse(try XCTUnwrap(store.getSession(id: "local")).annotations.contains { $0.id == "p1" })
        try store.replyToAnnotation(id: "p2", author: "agent", body: "What size?")
        let commandZ = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "z", charactersIgnoringModifiers: "z",
            isARepeat: false, keyCode: 6
        ))
        XCTAssertTrue(coordinator.handleLocalKeyDown(commandZ))
        XCTAssertFalse(coordinator.handleLocalKeyDown(commandZ))
        let active = try XCTUnwrap(coordinator.session)
        XCTAssertEqual(active.annotations.map(\.id), ["p1", "p2", "p3"])
        XCTAssertEqual(active.annotations[1].thread.last?.body, "What size?")
        coordinator.clearAnnotations()
        XCTAssertEqual(coordinator.session?.annotations.count, 0)
        coordinator.undoRemoval()
        XCTAssertEqual(try store.getSession(id: active.id)?.annotations.count, 3)
        XCTAssertFalse(coordinator.canUndoRemoval)
    }

    @MainActor
    func testPermissionsKeepANewDraftAndItsSelection() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let overlay = host.coordinator
        let surface = try XCTUnwrap(overlay.session?.surface)
        let draft = AnnotationDraft(kind: .region, bounds: .init(x: 100, y: 150, width: 80, height: 24),
                                    targets: [], surface: surface)
        try host.stage(draft)
        host.type("Unfinished pin")
        let range = NSRange(location: 1, length: 5)
        host.text.setSelectedRange(range)
        overlay.onShowOnboardingRequested = { XCTFail("Setup discarded a draft") }
        overlay.openPermissionsFromOverlay()
        XCTAssertTrue(overlay.isActive)
        XCTAssertEqual(overlay.statusBannerTone, .neutral)
        XCTAssertEqual(overlay.pendingDraft?.bounds, draft.bounds)
        XCTAssertEqual(host.text.string, "Unfinished pin")
        XCTAssertEqual(host.text.selectedRange(), range)
    }

    @MainActor
    func testToolbarCopyKeepsANewDraftAndItsSelection() async throws {
        let host = try OffscreenSession(annotations: [
            Annotation(pinNumber: 1, sessionId: "offline", kind: .region, comment: "First pin",
                       bounds: RectF(x: 90, y: 90, width: 40, height: 20))
        ])
        addTeardownBlock { try await host.close() }
        let snapshot = try host.coordinator.store.createSession(XCTUnwrap(host.coordinator.session))
        let draft = AnnotationDraft(kind: .region, bounds: RectF(x: 100, y: 150, width: 80, height: 24),
                                    targets: [], surface: snapshot.surface)
        try host.stage(draft)
        host.coordinator.configureOffscreenSession(snapshot, canvas: host.panel, mode: .region,
            draft: draft, toolbar: host.toolbar, composer: host.composer, persisted: true, clearAfterCopy: true)
        host.type("Unfinished second pin")
        let range = NSRange(location: 2, length: 4)
        host.text.setSelectedRange(range)
        host.toolbar.refreshControls()
        try host.tools.button("Copy 1 pin").performClick(nil)
        let copied = try XCTUnwrap(host.pasteboard.string(forType: .string))
        XCTAssertTrue(copied.contains("First pin"))
        XCTAssertFalse(copied.contains("Unfinished"))
        await host.coordinator.finishPendingCopy()
        XCTAssertEqual(host.coordinator.pendingDraftPinNumber, 2)
        XCTAssertEqual(host.coordinator.mode, .region)
        XCTAssertEqual(host.coordinator.copyablePinCount, 1)
        XCTAssertEqual(host.text.string, "Unfinished second pin")
        XCTAssertEqual(host.text.selectedRange(), range)
        try host.pressReturn()
        await host.coordinator.flushPendingPersistence()
        let saved = try host.coordinator.store.getSession(id: snapshot.id)
        XCTAssertEqual(saved?.annotations.map(\.comment), ["First pin", "Unfinished second pin"])
    }

    @MainActor
    func testCopyAndCloseCannotDiscardAnUnsentEditOrReply() async throws {
        for reply in [false, true] {
            var note = Annotation(pinNumber: 1, sessionId: "offline", kind: .region, comment: "Saved",
                                  bounds: RectF(x: 100, y: 110, width: 54, height: 25))
            if reply { note.thread = [ThreadMessage(author: "agent", body: "Which?", needsClarification: true)] }
            let host = try OffscreenSession(annotations: [note])
            addTeardownBlock { try await host.close() }
            let overlay = host.coordinator
            let snapshot = try overlay.store.createSession(XCTUnwrap(overlay.session))
            host.editorView.configureForExisting(note, markerColor: .blue) {}
            host.sizeComposer()
            overlay.configureOffscreenSession(snapshot, canvas: host.panel, mode: .region,
                                              composer: host.composer, persisted: true, clearAfterCopy: reply)
            host.text.selectAll(nil)
            host.type("Unsent text")
            overlay.onShowOnboardingRequested = { XCTFail("Setup discarded an edit or reply") }
            overlay.openPermissionsFromOverlay()
            XCTAssertTrue(overlay.isActive)
            XCTAssertTrue(overlay.hasUnsubmittedInput)
            overlay.copyAllToPasteboard(andDismiss: true)
            await overlay.finishPendingCopy()
            XCTAssertTrue(overlay.isActive)
            XCTAssertEqual(overlay.activeAnnotationID, note.id)
            XCTAssertEqual(host.text.string, "Unsent text")
            let copy = try XCTUnwrap(host.pasteboard.string(forType: .string))
            XCTAssertTrue(copy.contains("Saved"))
            XCTAssertFalse(copy.contains("Unsent text"))
            XCTAssertNotNil(try overlay.store.getAnnotation(id: note.id))
        }
    }

    @MainActor
    func testClearAfterCopyYieldsToAnEditorOpenedDuringExport() async throws {
        let (overlay, _, panel) = try makeCoordinator(clear: true)
        let snapshot = try XCTUnwrap(overlay.session)
        overlay.copyAllToPasteboard()
        let composer = PopoverComposerPanel(coordinator: overlay)
        defer { composer.close() }
        let view = try XCTUnwrap(composer.contentView?.controls(of: PopoverComposerView.self).first)
        view.configureForExisting(snapshot.annotations[0], markerColor: .blue) {}
        overlay.configureOffscreenSession(snapshot, canvas: panel, mode: .element,
                                          composer: composer, persisted: true, clearAfterCopy: true)
        let editor = try XCTUnwrap(view.controls(of: NSTextView.self).first)
        editor.setMarkedText("候補", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        await overlay.finishPendingCopy()
        XCTAssertEqual(overlay.activeAnnotationID, "p1")
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertNotNil(try overlay.store.getAnnotation(id: "p1"))
        XCTAssertFalse(overlay.canUndoRemoval)
    }

    @MainActor
    func testQueuedCropCannotOverwriteANewerCopy() async throws {
        let (overlay, board, _) = try makeCoordinator()
        overlay.updateAnnotationComment(id: "p1", comment: "Updated pin")
        overlay.copySingleAnnotationCrop(id: "p1")
        board.clearContents()
        XCTAssertTrue(board.setString("Cut from another app", forType: .string))
        await overlay.flushPendingPersistence()
        await overlay.finishPendingCopy()
        await Task.yield()
        XCTAssertEqual(board.string(forType: .string), "Cut from another app")
        XCTAssertEqual(try overlay.store.getAnnotation(id: "p1")?.annotation.comment, "Updated pin")
    }

    @MainActor
    func testNewestQueuedCropWinsAndStillIncludesTheCommittedEdit() async throws {
        let (overlay, board, _) = try makeCoordinator()
        overlay.updateAnnotationComment(id: "p2", comment: "Updated second pin")
        overlay.copySingleAnnotationCrop(id: "p1")
        overlay.copySingleAnnotationCrop(id: "p2")
        await overlay.finishPendingCopy()
        let copy = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(copy.contains("Updated second pin"))
        XCTAssertFalse(copy.contains("Caption 1"))
    }

    @MainActor
    func testCopyTextIsImmediateAndOnlyClearsIncludedPins() async throws {
        let (coordinator, board, _) = try makeCoordinator(clear: true)
        coordinator.copyAllToPasteboard()
        let text = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(text.contains("Caption 1"))
        XCTAssertTrue(text.contains("Caption 2"))
        XCTAssertFalse(text.contains("Caption 3"))
        await coordinator.finishPendingCopy()
        XCTAssertEqual(try coordinator.store.getSession(id: "local")?.annotations.map(\.id), ["p3"])
        XCTAssertTrue(coordinator.canUndoRemoval)
        coordinator.undoRemoval()
        XCTAssertEqual(coordinator.copyablePinCount, 2)
        XCTAssertFalse(try XCTUnwrap(board.string(forType: .string)).contains("Caption 3"))
    }

    @MainActor
    func testDelayedCopyCannotReplaceNewerClipboardOrClearOriginal() async throws {
        let (coordinator, board, _) = try makeCoordinator(clear: true)
        coordinator.copyAllToPasteboard()
        board.clearContents()
        XCTAssertTrue(board.setString("Subsequent copy", forType: .string))
        await coordinator.finishPendingCopy()
        XCTAssertEqual(board.string(forType: .string), "Subsequent copy")
        XCTAssertEqual(try coordinator.store.getSession(id: "local")?.annotations.count, 3)
    }

    @MainActor
    func testLateAgentEditSurvivesClearAndClipboardStaysAtRequestTime() async throws {
        let (coordinator, board, _) = try makeCoordinator(clear: true)
        coordinator.copyAllToPasteboard()
        let text = board.string(forType: .string)
        try coordinator.store.replyToAnnotation(id: "p1", author: "agent", body: "New question")
        await coordinator.finishPendingCopy()
        XCTAssertEqual(board.string(forType: .string), text)
        XCTAssertEqual(try coordinator.store.getAnnotation(id: "p1")?.annotation.thread.last?.body, "New question")
    }

    @MainActor
    func testCopyLastImmediatelyAfterDismissalWaitsForThatNewPinEvenOnQuit() async throws {
        let (overlay, board, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let session = AnnotationSession(id: "newest", title: "New", surface: capture.surface)
        overlay.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        let draft = AnnotationDraft(
            kind: .region, bounds: .init(x: -150, y: 45, width: 21, height: 14),
            targets: [], surface: capture.surface
        )
        overlay.saveNewAnnotation(from: draft, comment: "Change only this newer button.")
        overlay.dismissOverlay()
        let request = overlay.copyLastPromptWhenInactive()
        let mayQuit = await overlay.prepareToQuit()
        let result = await request.value
        XCTAssertTrue(mayQuit)
        XCTAssertEqual(result, .copied)
        let text = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(text.contains("Change only this newer button."))
        XCTAssertFalse(text.contains("Caption 1"))
        XCTAssertNotNil(board.data(forType: .png))
        XCTAssertEqual(try overlay.store.getSession(id: "local")?.annotations.count, 3)
    }

    @MainActor
    func testDelayedCopyLastRespectsNewPasteboardOwnerAndLaterOverlay() async throws {
        let (overlay, board, panel) = try makeCoordinator()
        overlay.dismissOverlay()
        let copy = overlay.copyLastPromptWhenInactive()
        board.clearContents()
        board.setString("Another app", forType: .string)
        let result = await copy.value
        XCTAssertEqual(result, .superseded)
        let second = overlay.copyLastPromptWhenInactive()
        overlay.configureOffscreenSession(makeSession(), canvas: panel, mode: .region)
        let reopened = await second.value
        XCTAssertEqual(reopened, .superseded)
        XCTAssertEqual(board.string(forType: .string), "Another app")
    }

    @MainActor
    func testFailedLatestSaveCannotCopyAnUnrelatedSessionAfterDiskRecovery() async throws {
        let (overlay, board, panel) = try makeCoordinator()
        let capture = try makeCapture()
        let session = AnnotationSession(id: "blocked", title: "Blocked", surface: capture.surface)
        overlay.configureOffscreenSession(session, canvas: panel, mode: .region, capture: capture)
        let path = overlay.store.storeFilePath
        let backup = path + ".preserved"
        let fm = FileManager.default
        try fm.moveItem(atPath: path, toPath: backup)
        try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
        overlay.saveNewAnnotation(from: AnnotationDraft(
            kind: .region, bounds: .init(x: -150, y: 45, width: 21, height: 14),
            targets: [], surface: capture.surface
        ), comment: "Only this note belongs to the new session.")
        overlay.dismissOverlay()
        await overlay.flushPendingPersistence()
        try fm.removeItem(atPath: path)
        try fm.moveItem(atPath: backup, toPath: path)
        board.clearContents()
        board.setString("Preserve this", forType: .string)
        let first = await overlay.copyLastPromptWhenInactive().value
        XCTAssertEqual(first, .unsaved)
        XCTAssertEqual(board.string(forType: .string), "Preserve this")
        overlay.retryUnsavedPins()
        let second = await overlay.copyLastPromptWhenInactive().value
        XCTAssertEqual(second, .copied)
        XCTAssertTrue(try XCTUnwrap(board.string(forType: .string)).contains("Only this note belongs"))
    }

    @MainActor
    func testInactiveCopySkipsDismissedOnlySessionWithoutMutation() throws {
        let (coordinator, board, _) = try makeCoordinator()
        var recent = makeSession()
        recent.id = "new"
        recent.annotations = [recent.annotations[2]]
        recent.annotations[0].id = "unwanted"
        recent.annotations[0].sessionId = recent.id
        try coordinator.store.createSession(recent)
        let before = try coordinator.store.currentEventSeq()
        XCTAssertTrue(coordinator.exporter.copyLastSessionFromStore(verbosity: .standard))
        XCTAssertTrue(try XCTUnwrap(board.string(forType: .string)).contains("Caption 1"))
        XCTAssertFalse(try XCTUnwrap(board.string(forType: .string)).contains("Caption 3"))
        XCTAssertEqual(try coordinator.store.currentEventSeq(), before)
    }

    @MainActor
    func testMissingFrameNeverBorrowsPixelsFromAnotherFrame() async throws {
        let (coordinator, _, _) = try makeCoordinator()
        var source = makeSession()
        source.frames = [CaptureFrame(id: "missing"), CaptureFrame(id: "selected")]
        source.annotations = Array(source.annotations.prefix(2))
        source.annotations[0].frameId = "missing"
        source.annotations[1].frameId = "selected"
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 260, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.75, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 260))
        let image = try XCTUnwrap(context.makeImage())
        let prepared = try await coordinator.exporter.exportSessionAsync(
            source, frozenImage: SendableCGImage(image), imageOriginPoints: .zero,
            verbosity: .standard, copyToPasteboard: false, activeFrameID: "selected", persistToStore: false
        )
        XCTAssertNil(prepared.session.annotations[0].cropImagePath)
        XCTAssertNil(prepared.session.frames?.first?.compositeImagePath)
        XCTAssertNotNil(prepared.session.annotations[1].cropImagePath)
        XCTAssertNotNil(prepared.session.frames?.last?.compositeImagePath)
    }

    @MainActor
    func testSampleExportsTheEditedRequestToAPrivateBoard() throws {
        let (_, board, _) = try makeCoordinator()
        let markdown = SamplePin.markdown(for: "Size the button to fit.")
        XCTAssertTrue(markdown.contains("Size the button to fit."))
        XCTAssertTrue(markdown.contains("Export"))
        XCTAssertFalse(markdown.contains(NSHomeDirectory()))
        XCTAssertTrue(SamplePin.write(markdown, to: board))
        XCTAssertEqual(board.string(forType: .string), markdown)
    }
}

@MainActor
final class DraftTextSelectionTests: XCTestCase {
    private let target = TargetElementMeta(
        role: "AXStaticText", title: "All words on this line",
        screenRect: .init(x: 12, y: 50, width: 340, height: 24)
    )
    private let drag = RectF(x: 90, y: 50, width: 95, height: 24)
    private let surface = TargetSurfaceContext(surfaceKind: .nativeMacOS, appName: "Mock")

    private func draft() -> AnnotationDraft {
        AnnotationDraft(kind: .textSelection, bounds: drag, targets: [target], textLineBounds: [drag], surface: surface)
    }

    func testFailedDragKeepsItsRegionWithoutBorrowingFocusedOrSurroundingText() async {
        let selection = TargetSelectionResult(element: target, surface: surface, selectedText: "Different control")
        var pin = draft()
        await pin.readSelection(target: target, selection: selection, isDrag: true) { TextExtractionResult() }
        XCTAssertNil(pin.quotedText)
        XCTAssertEqual(pin.bounds, drag)
        XCTAssertEqual(pin.textLineBounds, [drag])

        await pin.readSelection(target: target, selection: selection, isDrag: false) { TextExtractionResult() }
        XCTAssertEqual(pin.quotedText, target.title)
    }

    func testMultilingualQuoteAndLineGeometrySurviveDelayedRecognition() async {
        let selection = TargetSelectionResult(element: target, surface: surface, selectedText: "Different control")
        let lines = [
            RectF(x: 90, y: 50, width: 91, height: 10),
            RectF(x: 91, y: 62, width: 40, height: 10),
        ]
        var pin = draft()
        await pin.readSelection(target: target, selection: selection, isDrag: true) {
            await Task.yield()
            return TextExtractionResult(quotedText: "すべての注文\n確認", lineBounds: lines, source: .visionOCR)
        }
        XCTAssertEqual(pin.quotedText, "すべての注文\n確認")
        XCTAssertEqual(pin.textLineBounds, lines)
        XCTAssertEqual(pin.bounds, lines[0].union(lines[1]))
    }

    func testNearbyLabelsExcludeTheSelectedLinesAndSecureFields() async {
        var pin = draft()
        pin.quotedText = "すべての注文\n確認"
        let elements = ["確認", "すべての注文", "配送先", "注文履歴"].map {
            TargetElementMeta(role: "AXStaticText", title: $0, screenRect: drag)
        } + [TargetElementMeta(role: "AXSecureTextField", title: "Hidden", screenRect: drag), target]
        let capture = CaptureSessionBootstrap(
            surface: surface, frozenImage: nil, displayID: 1,
            displayBounds: .init(x: 0, y: 0, width: 600, height: 300),
            imageOriginPoints: .zero, displayScale: 1,
            warmUp: AXWarmUpSnapshot(pid: 1, cachedElements: elements),
            permissions: .init(screenRecording: false, accessibility: false),
            captureError: nil, activationDurationMs: 0
        )
        let labels = await TargetPipeline().collectNearbyText(
            around: pin.bounds, excluding: pin.nearbyTextExclusions, in: capture
        )
        XCTAssertEqual(Set(labels), ["配送先", "注文履歴"])
    }

    func testSecureSelectionSkipsRecognitionEvenWhenTargetWasFilteredOut() async {
        for selection in [
            TargetSelectionResult(element: nil, surface: surface, isSecureField: true),
            TargetSelectionResult(element: nil, surface: surface, selectedText: ReticleConstants.redactedSecureFieldValue),
            TargetSelectionResult(element: .init(role: "AXSecureTextField", screenRect: drag), surface: surface),
        ] {
            var pin = draft()
            await pin.readSelection(target: nil, selection: selection, isDrag: true) {
                XCTFail("Read a secure selection")
                return TextExtractionResult()
            }
            XCTAssertEqual(pin.quotedText, ReticleConstants.redactedSecureFieldValue)
            XCTAssertTrue(pin.containsSecureText)
        }
    }

    func testPrefetchAndQuickSubmitPublishLabelsExactlyOnceToTheirOwnPins() async {
        let context = DraftNearbyText()
        let first = UUID(), second = UUID()
        var published: [String: [String]] = [:]
        let early = context.start(first) { ["Account"] } publish: { _, _ in
            XCTFail("Labels already included in the new annotation were republished")
        }
        await early.value
        XCTAssertEqual(context.submit(first, as: "one"), ["Account"])
        XCTAssertNil(context.submit(first, as: "one"))

        let late = context.start(second) { ["Settings"] } publish: { id, labels in
            published[id] = labels
        }
        XCTAssertNil(context.submit(second, as: "two"))
        let afterQuote = context.start(UUID(), savedAs: "three") { ["Preferences"] } publish: { id, labels in
            published[id] = labels
        }
        await afterQuote.value
        await late.value
        XCTAssertEqual(published, ["two": ["Settings"], "three": ["Preferences"]])
    }

    func testCloseDeleteAndDismissDiscardLateLabelsEvenAfterSubmission() async throws {
        let context = DraftNearbyText()
        for action in ["close", "delete", "dismiss"] {
            let token = UUID()
            let (requests, started) = AsyncStream<CheckedContinuation<[String], Never>>.makeStream()
            let work = context.start(token) {
                await withCheckedContinuation { reply in started.yield(reply) }
            } publish: { _, _ in
                XCTFail("Applied late nearby text after \(action)")
            }
            var iterator = requests.makeAsyncIterator()
            let pending = await iterator.next()
            let reply = try XCTUnwrap(pending)
            if action == "close" {
                context.cancel(token)
            } else {
                XCTAssertNil(context.submit(token, as: "saved"))
                if action == "delete" { context.cancel(pins: ["saved"]) }
                else { context.cancelAll() }
            }
            XCTAssertTrue(work.isCancelled)
            reply.resume(returning: ["Late"])
            await work.value
            XCTAssertNil(context.submit(token, as: "next"))
        }
    }
}
