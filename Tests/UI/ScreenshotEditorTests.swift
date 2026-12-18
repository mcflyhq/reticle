import AppKit
import ReticleCore
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class ScreenshotEditorTests: XCTestCase {
    private let point = RectF(x: 12, y: 22, width: 1, height: 1)

    func testProjectionUsesOrientedPixelsAndIgnoresLetterboxing() throws {
        for pixels in [CGSize(width: 201, height: 407), CGSize(width: 407, height: 201),
                       CGSize(width: 1, height: 1), CGSize(width: 4091, height: 2603)] {
            for zoom: CGFloat in [1, 2, 8] {
                let layout = ScreenshotLayout(pixels: pixels, viewport: CGSize(width: 583, height: 323), zoom: zoom)
                let frame = layout.frame
                XCTAssertEqual(frame.width / pixels.width, frame.height / pixels.height, accuracy: 1e-9)
                XCTAssertNil(layout.selection(from: .zero, to: frame.origin))
                let last = CGPoint(x: frame.maxX - layout.scale / 2, y: frame.maxY - layout.scale / 2)
                XCTAssertEqual(layout.selection(from: last, to: last),
                               RectF(x: pixels.width - 1, y: pixels.height - 1, width: 1, height: 1))
                XCTAssertEqual(layout.selection(from: frame.origin, to: frame.origin),
                               RectF(x: 0, y: 0, width: 1, height: 1))
                let full = try XCTUnwrap(layout.selection(from: last, to: CGPoint(x: -5, y: -1)))
                XCTAssertEqual(full, RectF(x: 0, y: 0, width: pixels.width, height: pixels.height))
                XCTAssertEqual(layout.rect(full), frame)
            }
        }
    }

    func testDragRoundsOutwardAndClipsAtImageEdges() {
        let layout = ScreenshotLayout(pixels: CGSize(width: 640, height: 240), viewport: CGSize(width: 360, height: 240))
        let a = CGPoint(x: 60.25, y: 75.75), b = CGPoint(x: 160, y: 140)
        let region = RectF(x: 80, y: 31, width: 200, height: 129)
        XCTAssertEqual(layout.selection(from: a, to: b), region)
        XCTAssertEqual(layout.selection(from: b, to: a), region)
        XCTAssertEqual(layout.selection(from: a, to: CGPoint(x: 420, y: 260)),
                       RectF(x: 80, y: 31, width: 560, height: 209))
        XCTAssertEqual(layout.selection(from: a, to: CGPoint(x: 61, y: 76)), RectF(x: 80, y: 31, width: 1, height: 1))
    }

    func testFractionalScaleRoundTripsPixelAlignedRegions() {
        for zoom: CGFloat in [1, 2, 4, 8, 16, 32] {
            let layout = ScreenshotLayout(pixels: CGSize(width: 3191, height: 1901),
                                          viewport: CGSize(width: 747, height: 509), zoom: zoom)
            for offset in stride(from: 0, to: 1800, by: 7) {
                let target = RectF(x: Double(offset), y: Double(offset), width: 115, height: 45)
                let area = layout.rect(target)
                let end = CGPoint(x: area.maxX, y: area.maxY)
                XCTAssertEqual(layout.selection(from: area.origin, to: end), target)
                XCTAssertEqual(layout.selection(from: end, to: area.origin), target)
            }
        }
    }

    @MainActor
    func testEditingNeverLosesTextOrRetargetsAnOldField() throws {
        let draft = ScreenshotDraft()
        draft.begin(point)
        let one = try XCTUnwrap(draft.editing?.id)
        draft.type("  ", for: one)
        XCTAssertFalse(draft.canSave)
        XCTAssertFalse(draft.hasChanges)
        draft.type("  Title\nSubtitle ", for: one)
        XCTAssertTrue(draft.hasChanges)
        draft.begin(RectF(x: 90, y: 30, width: 100, height: 64))
        let two = try XCTUnwrap(draft.editing?.id)
        draft.type("東京", for: two)
        draft.type("stale", for: one)
        draft.edit(one)
        XCTAssertEqual(draft.notes.map(\.comment), ["Title\nSubtitle", "東京"])
        draft.type("Updated", for: one)
        draft.nudge(dx: -90, dy: 120, pixels: CGSize(width: 100, height: 100))
        draft.step(1)
        XCTAssertEqual(draft.editing?.id, two)
        XCTAssertEqual(draft.notes[0].bounds, RectF(x: 0, y: 99, width: 1, height: 1))
        draft.type("", for: two)
        XCTAssertFalse(draft.canSave)
        draft.finish()
        XCTAssertEqual(draft.notes.map(\.comment), ["Updated", "東京"])
        draft.step(-1)
        draft.remove()
        XCTAssertEqual(draft.notes.map(\.id), [one])
    }

    @MainActor
    private func sampleImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1280, height: 800, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 400, width: 1280, height: 400))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1280, height: 400))
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor
    func testNativeCanvasAndEditorThroughSave() async throws {
        _ = NSApplication.shared
        var saves: [[ScreenshotNote]] = []
        var closed = 0
        let controller = ScreenshotEditorController(image: try sampleImage(), filename: "Sample.png", confirmationDuration: .zero) { submission in
            XCTAssertTrue(submission.masks.isEmpty)
            saves.append(submission.notes)
            return .copied
        } onClose: { closed += 1 }
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        let draft = controller.draft
        XCTAssertTrue(controller.shouldAllowTermination())
        window.layoutIfNeeded()
        let canvas = try XCTUnwrap(window.contentView?.controls(of: ScreenshotCanvas.self).first)
        func mouse(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(p, to: nil),
                                             modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        }
        func key(_ text: String, code: UInt16 = 0, flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                           characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        let location = canvas.projection.rect(point)
        let p = CGPoint(x: location.midX, y: location.midY)
        let abandoned = CGPoint(x: p.x + 125, y: p.y + 24)
        canvas.mouseDown(with: try mouse(.leftMouseDown, p))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, abandoned))
        XCTAssertTrue(window.firstResponder === canvas)
        canvas.cancelOperation(nil)
        canvas.mouseUp(with: try mouse(.leftMouseUp, abandoned))
        XCTAssertNil(draft.editing)
        canvas.mouseDown(with: try mouse(.leftMouseDown, p))
        canvas.mouseUp(with: try mouse(.leftMouseUp, p))
        XCTAssertEqual(draft.editing?.bounds, point)
        await Task.yield()
        window.layoutIfNeeded()
        let text = try XCTUnwrap(window.contentView?.controls(of: NSTextView.self).first)
        XCTAssertEqual(text.accessibilityLabel(), "Note for pin 1")
        XCTAssertTrue(window.firstResponder === text)
        text.insertText("Export", replacementRange: text.selectedRange())
        XCTAssertTrue(window.performKeyEquivalent(with: try key("/")))
        XCTAssertTrue(draft.showingShortcuts)
        window.cancelOperation(nil)
        XCTAssertFalse(draft.showingShortcuts)
        XCTAssertEqual(draft.editing?.comment, "Export")
        XCTAssertTrue(window.firstResponder === text)
        text.keyDown(with: try key("\r", code: 36, flags: .shift))
        text.insertText("PNG", replacementRange: text.selectedRange())
        text.keyDown(with: try key("\r", code: 36, flags: []))
        XCTAssertNil(draft.editing)
        XCTAssertEqual(draft.notes.map(\.comment), ["Export\nPNG"])
        XCTAssertTrue(saves.isEmpty)

        XCTAssertTrue(window.performKeyEquivalent(with: try key("n")))
        XCTAssertEqual(draft.editing?.bounds, RectF(x: 640, y: 400, width: 1, height: 1))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\u{f703}", code: 124, flags: [.option, .command])))
        XCTAssertEqual(draft.editing?.bounds.x, 641)
        window.cancelOperation(nil)
        XCTAssertNil(draft.editing)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("]")))
        XCTAssertEqual(draft.editing?.bounds, point)
        await Task.yield()
        window.layoutIfNeeded()
        let reopened = try XCTUnwrap(window.contentView?.controls(of: NSTextView.self).first)
        XCTAssertEqual(reopened.string, "Export\nPNG")
        reopened.keyDown(with: try key("\u{1b}", code: 53, flags: []))
        XCTAssertNil(draft.editing)

        XCTAssertTrue(window.performKeyEquivalent(with: try key("=")))
        await Task.yield()
        window.layoutIfNeeded()
        let frame = canvas.projection.frame
        XCTAssertGreaterThan(frame.width, window.frame.width)
        let start = CGPoint(x: frame.midX, y: frame.midY)
        let end = CGPoint(x: frame.maxX + 10, y: frame.maxY + 10)
        canvas.mouseDown(with: try mouse(.leftMouseDown, start))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, end))
        canvas.mouseUp(with: try mouse(.leftMouseUp, end))
        XCTAssertEqual(draft.editing?.bounds, RectF(x: 640, y: 400, width: 640, height: 400))
        await Task.yield()
        window.layoutIfNeeded()
        let second = try XCTUnwrap(window.contentView?.controls(of: NSTextView.self).first)
        second.insertText("Include format", replacementRange: second.selectedRange())
        XCTAssertTrue(window.performKeyEquivalent(with: try key("s")))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("s")))
        guard draft.saving else { return XCTFail("The final command must include the active note.") }
        XCTAssertFalse(controller.shouldAllowTermination())
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertFalse(window.isVisible)
        await Task.yield()
        XCTAssertEqual(saves.count, 1)
        XCTAssertEqual(saves.first?.map(\.comment), ["Export\nPNG", "Include format"])
        XCTAssertEqual(closed, 1)
    }

    @MainActor
    func testFailureKeepsPinsForRetryAndBlocksChangesWhileSaving() async throws {
        _ = NSApplication.shared
        var attempts: [[ScreenshotNote]] = []
        var closed = false
        let controller = ScreenshotEditorController(image: try sampleImage(), filename: "Sample.png", confirmationDuration: .zero) { submission in
            attempts.append(submission.notes)
            if attempts.count == 1 { throw CocoaError(.fileWriteUnknown) }
            return .copied
        } onClose: { closed = true }
        let draft = controller.draft
        controller.save()
        draft.begin(point)
        draft.type("A note", for: try XCTUnwrap(draft.editing?.id))
        controller.save()
        draft.begin(.zero)
        draft.step(-1)
        draft.remove()
        controller.save()
        await Task.yield()
        XCTAssertTrue(draft.canSave)
        XCTAssertTrue(draft.failed)
        XCTAssertFalse(closed)
        XCTAssertEqual(draft.notes.map(\.comment), ["A note"])
        controller.save()
        await Task.yield()
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first, attempts.last)
        XCTAssertTrue(closed)
    }

    @MainActor
    func testRedactionsNeedAPinAndSurviveRetryWithoutLosingUndoHistory() throws {
        let draft = ScreenshotDraft()
        let pixels = CGSize(width: 1280, height: 800)
        draft.setRedacting(true)
        draft.coverCenter(in: pixels)
        let center = RectF(x: 480, y: 375, width: 320, height: 50)
        XCTAssertEqual(draft.masks, [center])
        draft.coverCenter(in: pixels)
        draft.nudge(dx: -10, dy: 0, pixels: pixels)
        XCTAssertEqual(draft.masks.first, center)
        XCTAssertEqual(draft.masks.count, 2)
        draft.undoMask()
        draft.undoMask()
        XCTAssertEqual(draft.masks, [center])
        XCTAssertTrue(draft.hasChanges)
        XCTAssertNil(draft.startSave())
        draft.nudge(dx: 2000, dy: -2000, pixels: pixels)
        draft.nudge(dx: -2000, dy: 2000, pixels: pixels, resize: true)
        XCTAssertEqual(draft.masks, [RectF(x: 960, y: 0, width: 1, height: 800)])
        draft.undoMask()
        draft.undoMask()
        XCTAssertEqual(draft.masks, [center])
        draft.startDrag()
        draft.endDrag(point)
        XCTAssertFalse(draft.canRedoMask)
        draft.setRedacting(false)
        draft.undoMask()
        XCTAssertEqual(draft.masks, [center, point])
        draft.begin(point)
        draft.type("Export PNG", for: try XCTUnwrap(draft.editing?.id))
        draft.setRedacting(true)
        let snapshot = try XCTUnwrap(draft.startSave())
        XCTAssertEqual(snapshot.masks, [center, point])
        XCTAssertEqual(snapshot.notes.map(\.comment), ["Export PNG"])
        draft.startDrag()
        draft.endDrag(.zero)
        draft.undoMask()
        draft.nudge(dx: 10, dy: 10, pixels: pixels)
        draft.setRedacting(false)
        XCTAssertTrue(draft.redacting)
        XCTAssertFalse(draft.dragging)
        draft.saveFailed()
        XCTAssertTrue(draft.failed)
        draft.undoMask()
        XCTAssertFalse(draft.failed)
        XCTAssertEqual(draft.masks, [center])
        draft.redoMask()
        let retry = try XCTUnwrap(draft.startSave())
        XCTAssertEqual(retry.masks, snapshot.masks)
        XCTAssertEqual(retry.notes, snapshot.notes)
    }

    @MainActor
    func testNativeRedactionDragCancelZoomAndKeyboardAdjustments() throws {
        _ = NSApplication.shared
        let editor = ScreenshotEditorController(image: try sampleImage(), filename: "Test.png") { _ in
            XCTFail("A partial drag must never be saved.")
            return .copied
        } onClose: {}
        let window = try XCTUnwrap(editor.window)
        defer { window.close() }
        let draft = editor.draft
        draft.begin(point)
        draft.type("One note", for: try XCTUnwrap(draft.editing?.id))
        window.layoutIfNeeded()
        let frame = try XCTUnwrap(window.contentView?.superview)
        let canvas = try XCTUnwrap(window.contentView?.controls(of: ScreenshotCanvas.self).first)
        func mouse(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(p, to: nil),
                                             modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        }
        func key(_ text: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: text,
                                           charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("r")))
        window.layoutIfNeeded()
        XCTAssertTrue(draft.redacting)
        XCTAssertNil(draft.editing)
        XCTAssertEqual(draft.notes.map(\.comment), ["One note"])
        XCTAssertFalse(draft.canSave)
        let area = RectF(x: 530, y: 372, width: 130, height: 64)
        let rect = canvas.projection.rect(area)
        let a = CGPoint(x: rect.maxX, y: rect.maxY)
        canvas.mouseDown(with: try mouse(.leftMouseDown, a))
        canvas.mouseUp(with: try mouse(.leftMouseUp, a))
        XCTAssertTrue(draft.masks.isEmpty)
        canvas.mouseDown(with: try mouse(.leftMouseDown, a))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, rect.origin))
        XCTAssertFalse(draft.canSave)
        XCTAssertFalse(editor.shouldAllowTermination())
        editor.save()
        XCTAssertFalse(draft.saving)
        window.sendEvent(try key("\u{1b}", 53, []))
        XCTAssertFalse(draft.dragging)
        XCTAssertTrue(draft.redacting)
        canvas.mouseUp(with: try mouse(.leftMouseUp, rect.origin))
        XCTAssertTrue(draft.masks.isEmpty)
        XCTAssertFalse(draft.canSave)
        canvas.mouseDown(with: try mouse(.leftMouseDown, a))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, rect.origin))
        canvas.mouseUp(with: try mouse(.leftMouseUp, rect.origin))
        XCTAssertEqual(draft.masks, [area])
        XCTAssertTrue(draft.canSave)
        canvas.mouseDown(with: try mouse(.leftMouseDown, a))
        editor.save()
        XCTAssertFalse(draft.saving)
        canvas.cancelOperation(nil)
        draft.undoMask()
        XCTAssertFalse(draft.canSave)
        draft.redoMask()
        for zoom: CGFloat in [1, 4] {
            draft.zoom = zoom
            let bitmap = try ScreenshotEditorController.bitmap(of: window)
            let mask = canvas.projection.rect(area)
            func sample(_ x: CGFloat) throws -> NSColor {
                let p = canvas.convert(CGPoint(x: x, y: mask.midY), to: frame)
                let y = frame.isFlipped ? p.y : frame.bounds.height - p.y
                return try XCTUnwrap(bitmap.colorAt(x: Int(p.x * 2), y: Int(y * 2))?.usingColorSpace(.sRGB))
            }
            let black = try sample(mask.midX)
            XCTAssertLessThan(black.redComponent + black.greenComponent + black.blueComponent, 0.02)
            XCTAssertEqual(black.alphaComponent, 1)
            XCTAssertGreaterThan(try sample(mask.minX - 6).blueComponent, 0.9)
        }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("n")))
        window.layoutIfNeeded()
        XCTAssertTrue(window.firstResponder === canvas)
        window.sendEvent(try key("\u{f703}", 124, .shift))
        window.sendEvent(try key("\u{f701}", 125, .option))
        XCTAssertEqual(draft.masks.last, RectF(x: 490, y: 375, width: 320, height: 51))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("z")))
        XCTAssertEqual(draft.masks.last?.height, 50)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("Z", 6, [.command, .shift])))
        XCTAssertEqual(draft.masks.last?.height, 51)
        window.sendEvent(try key("\u{1b}", 53, []))
        XCTAssertFalse(draft.redacting)
        XCTAssertEqual(draft.masks.count, 2)
        XCTAssertTrue(draft.canSave)
    }

    @MainActor
    func testConfirmationIsReadOnlyAndDismissesOnlyTheOriginalWindow() async throws {
        _ = NSApplication.shared
        var writes = 0, closes = 0, otherCloses = 0
        let image = try sampleImage()
        let first = ScreenshotEditorController(image: image, filename: "First.png",
                                               confirmationDuration: .milliseconds(80)) { _ in
            writes += 1
            return .copied
        } onClose: { closes += 1 }
        let original = try XCTUnwrap(first.window)
        defer { original.close() }
        let draft = first.draft
        draft.begin(point)
        let id = try XCTUnwrap(draft.editing?.id)
        draft.type("Export PNG", for: id)
        first.save()
        await Task.yield()
        XCTAssertEqual(draft.saved, .copied)
        XCTAssertEqual(closes, 0)
        XCTAssertFalse(draft.canSave)
        guard !draft.hasChanges else { return XCTFail("Committed pins must never prompt for discard.") }
        XCTAssertTrue(first.shouldAllowTermination())
        draft.edit(id)
        draft.step(1)
        draft.type("Late text event", for: id)
        draft.remove()
        draft.begin(.zero)
        first.save()
        XCTAssertNil(draft.editing)
        XCTAssertEqual(draft.notes.map(\.comment), ["Export PNG"])

        let other = ScreenshotEditorController(image: image, filename: "Second.png") { _ in
            XCTFail("The new image must stay untouched.")
            return .copied
        } onClose: { otherCloses += 1 }
        defer { other.close() }
        other.draft.begin(point)
        other.draft.type("Still typing", for: try XCTUnwrap(other.draft.editing?.id))
        let deadline = ContinuousClock.now + .seconds(1)
        while closes == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(closes, 1)
        XCTAssertEqual(otherCloses, 0)
        XCTAssertEqual(other.draft.editing?.comment, "Still typing")
    }

    @MainActor
    func testLateSaveCannotConfirmOrCloseAReplacementWindow() async throws {
        _ = NSApplication.shared
        let image = try sampleImage()
        var completed = false, replacementClosed = false
        let initial = ScreenshotEditorController(image: image, filename: "First.png",
                                                  confirmationDuration: .zero) { _ in
            completed = true
            return .copied
        } onClose: {}
        let replacement = ScreenshotEditorController(image: image, filename: "Second.png") { _ in
            XCTFail("A stale save attempted to write the replacement.")
            return .copied
        } onClose: { replacementClosed = true }
        let originalWindow = try XCTUnwrap(initial.window)
        let newWindow = try XCTUnwrap(replacement.window)
        defer { originalWindow.close(); newWindow.close() }
        initial.draft.begin(point)
        initial.draft.type("One", for: try XCTUnwrap(initial.draft.editing?.id))
        replacement.draft.begin(point)
        replacement.draft.type("Two", for: try XCTUnwrap(replacement.draft.editing?.id))
        initial.save()
        // Change the target before the main actor receives the save result.
        initial.window = newWindow
        await Task.yield()
        XCTAssertTrue(completed)
        XCTAssertNil(initial.draft.saved)
        XCTAssertFalse(replacementClosed)
        XCTAssertEqual(replacement.draft.editing?.comment, "Two")
    }

    @MainActor
    func testPartialCopyStaysOpenWithoutOfferingAnotherSave() async throws {
        _ = NSApplication.shared
        for outcome in [ScreenshotWorkspace.SaveResult.savedOnly, .clipboardChanged] {
            var writes = 0, closes = 0
            let editor = ScreenshotEditorController(image: try sampleImage(), filename: "Sample.png",
                                                    confirmationDuration: .zero) { _ in
                writes += 1
                return outcome
            } onClose: { closes += 1 }
            editor.draft.begin(point)
            editor.draft.type("Keep this", for: try XCTUnwrap(editor.draft.editing?.id))
            editor.save()
            await Task.yield()
            editor.save()
            await Task.yield()
            XCTAssertEqual(editor.draft.saved, outcome)
            XCTAssertFalse(editor.draft.failed)
            XCTAssertFalse(editor.draft.canSave)
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(closes, 0)
            guard !editor.draft.hasChanges else { return XCTFail("The store write succeeded.") }
            XCTAssertTrue(editor.shouldAllowTermination())
            editor.close()
            XCTAssertEqual(closes, 1)
        }
    }

    @MainActor
    func testEditedDraftClearsFailureAndIgnoresStaleResults() throws {
        let draft = ScreenshotDraft()
        draft.begin(point)
        let id = try XCTUnwrap(draft.editing?.id)
        draft.type("First version", for: id)
        XCTAssertNotNil(draft.startSave())
        draft.saveFailed()
        XCTAssertTrue(draft.failed)
        draft.step(-1)
        XCTAssertFalse(draft.failed)
        draft.type("Revised", for: id)
        draft.saveSucceeded(.copied)
        XCTAssertNil(draft.saved)
        XCTAssertEqual(draft.startSave()?.notes.map(\.comment), ["Revised"])
        draft.saveSucceeded(.clipboardChanged)
        draft.saveFailed()
        XCTAssertEqual(draft.saved, .clipboardChanged)
    }

    @MainActor
    func testRedactedPNGRequiresACompletedMaskAndNoPinOrDraft() throws {
        let draft = ScreenshotDraft()
        draft.setRedacting(true)
        XCTAssertNil(draft.startCopyPNG())
        draft.startDrag()
        XCTAssertNil(draft.startCopyPNG())
        draft.endDrag(point)
        XCTAssertTrue(draft.canCopyPNG)
        XCTAssertFalse(draft.canSave)
        XCTAssertEqual(draft.startCopyPNG(), [point])
        draft.finishCopyPNG(.copied)
        XCTAssertFalse(draft.hasChanges)
        draft.startDrag()
        XCTAssertNil(draft.pngResult)
        XCTAssertNil(draft.startCopyPNG())
        draft.endDrag(nil)
        XCTAssertTrue(draft.canCopyPNG)
        XCTAssertFalse(draft.hasChanges)
        draft.undoMask()
        XCTAssertNil(draft.startCopyPNG())
        draft.redoMask()
        draft.setRedacting(false)
        XCTAssertTrue(draft.canCopyPNG)
        draft.begin(point)
        XCTAssertNil(draft.startCopyPNG())
        let id = try XCTUnwrap(draft.editing?.id)
        draft.type(" ", for: id)
        XCTAssertNil(draft.startCopyPNG())
        draft.type("Do not drop this note", for: id)
        XCTAssertNil(draft.startCopyPNG())
        XCTAssertTrue(draft.canSave)
        draft.finish()
        draft.setRedacting(true)
        XCTAssertNil(draft.startCopyPNG())
        XCTAssertEqual(draft.startSave()?.notes.map(\.comment), ["Do not drop this note"])
    }

    @MainActor
    func testSharingSummaryCountsTheActiveNoteOnceAndReflectsMasks() throws {
        let draft = ScreenshotDraft()
        draft.begin(point)
        let first = try XCTUnwrap(draft.editing?.id)
        draft.type("  ", for: first)
        XCTAssertFalse(draft.canSave)
        XCTAssertEqual(draft.agentSummary, "Full-size original + notes")
        draft.type("Move this", for: first)
        XCTAssertTrue(draft.canSave)
        XCTAssertEqual(draft.agentSummary, "Full-size original + 1 note")
        draft.finish()
        draft.edit(first)
        draft.type("Updated", for: first)
        XCTAssertEqual(draft.agentSummary, "Full-size original + 1 note")
        draft.setRedacting(true)
        draft.coverCenter(in: CGSize(width: 100, height: 100))
        draft.setRedacting(false)
        draft.begin(RectF(x: 62, y: 42, width: 18, height: 18))
        draft.type("New note", for: try XCTUnwrap(draft.editing?.id))
        XCTAssertEqual(draft.agentSummary, "Full-size redacted copy + 2 notes")
        let submitted = try XCTUnwrap(draft.startSave())
        XCTAssertEqual(submitted.notes.map(\.comment), ["Updated", "New note"])
        XCTAssertEqual(submitted.masks.count, 1)
        draft.saveFailed()
        XCTAssertEqual(draft.agentSummary, "Full-size redacted copy + 2 notes")
        XCTAssertTrue(draft.canSave)
    }

    @MainActor
    func testCompactLayoutExpandsTheCanvasAndRetainsTheCurrentTextSelection() throws {
        _ = NSApplication.shared
        let editor = ScreenshotEditorController(image: try sampleImage(), filename: "Resize.png") { _ in
            XCTFail("Resizing must never submit a note.")
            return .copied
        } onClose: {}
        let window = try XCTUnwrap(editor.window)
        defer { window.close() }
        editor.draft.begin(RectF(x: 996, y: 640, width: 180, height: 64))
        window.layoutIfNeeded()
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        field.insertText("Label this Export PNG", replacementRange: field.selectedRange())
        let selection = NSRange(location: 11, length: 6)
        field.setSelectedRange(selection)
        for (width, height) in [(708, 446), (919, 520), (920, 520), (1060, 446), (1060, 619)] {
            window.setContentSize(CGSize(width: width, height: height))
            let bitmap = try ScreenshotEditorController.bitmap(of: window)
            let canvas = try XCTUnwrap(window.contentView?.controls(of: ScreenshotCanvas.self).first)
            XCTAssertEqual(bitmap.pixelsWide, width * 2)
            if width == 708 {
                XCTAssertGreaterThanOrEqual(canvas.projection.frame.width, 480)
                XCTAssertGreaterThanOrEqual(canvas.projection.document.height, 394)
            }
            XCTAssertTrue(window.firstResponder === field)
            XCTAssertEqual(field.selectedRange(), selection)
            XCTAssertEqual(editor.draft.editing?.comment, "Label this Export PNG")
            XCTAssertTrue(editor.draft.notes.isEmpty)
            XCTAssertTrue(editor.draft.canSave)
        }
    }

    @MainActor
    func testOffscreenPreviewHasCorrectOrientationAtBothWindowSizes() throws {
        _ = NSApplication.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let image = try sampleImage()
        XCTAssertThrowsError(try ScreenshotEditorController.renderPreview(image: image, to: file, state: "unknown"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try ScreenshotEditorController.renderPreview(image: image, to: file)
        XCTAssertTrue(try Data(contentsOf: file).starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        for state in ["empty", "draft", "pins", "compact"] {
            let rep = try ScreenshotEditorController.previewBitmap(image: image, state: state)
            XCTAssertEqual(rep.pixelsWide, state == "compact" ? 1416 : 2120)
            let top = try XCTUnwrap(rep.colorAt(x: 190, y: 254)?.usingColorSpace(.sRGB))
            let bottom = try XCTUnwrap(rep.colorAt(x: 190, y: rep.pixelsHigh - 392)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(top.redComponent, 0.9)
            XCTAssertGreaterThan(bottom.blueComponent, 0.9)
        }
    }
}
