import AppKit
import ImageIO
import ReticleCore
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class ScreenshotWorkspaceTests: XCTestCase {
    @MainActor
    private func setupImage() throws -> (ScreenshotWorkspace, AnnotationStore, NSPasteboard, Data) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let store = AnnotationStore(homeDir: root.appendingPathComponent("space in home").path, environment: [:])
        let clips = ClipCache(cacheDir: root.appendingPathComponent("clips").path, environment: [:])
        let board = NSPasteboard.withUniqueName()
        let workspace = ScreenshotWorkspace(exporter: PasteboardExporter(store: store, clipCache: clips, pasteboard: board))
        addTeardownBlock { @MainActor in
            board.releaseGlobally()
            try FileManager.default.removeItem(at: root)
        }
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 480, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 480, height: 320))
        let bytes = try XCTUnwrap(ImageRenderer.encodePNG(try XCTUnwrap(context.makeImage())))
        return (workspace, store, board, bytes)
    }

    @MainActor
    func testOpenImagePreventsUpdateUntilTheLastEditorCloses() throws {
        let (workspace, _, _, bytes) = try setupImage()
        let photo = try ScreenshotImport(data: bytes, filename: "Sample.png")
        XCTAssertEqual(workspace.updateActivity, .idle)
        let first = workspace.makeEditor(for: photo)
        let second = workspace.makeEditor(for: photo)
        XCTAssertEqual(workspace.updateActivity, .image)
        first.close()
        XCTAssertEqual(workspace.updateActivity, .image)
        second.close()
        XCTAssertEqual(workspace.updateActivity, .idle)
    }

    @MainActor
    func testImageOnlyCommandKeepsEditorOpenAndRespectsClipboardRevisionOnRetry() async throws {
        let (_, _, _, bytes) = try setupImage()
        let photo = try ScreenshotImport(data: bytes, filename: "Sensitive.png")
        final class Clipboard { var revision = 14 }
        let board = Clipboard()
        var writes = 0, closes = 0
        let copy = RedactedPNGCopy(photo: photo, revision: { board.revision }) { item, expected in
            XCTAssertEqual(expected, 15)
            XCTAssertEqual(item.types, [.png])
            XCTAssertNil(item.string(forType: .string))
            XCTAssertNil(item.string(forType: .fileURL))
            writes += 1
            return writes > 1
        }
        let editor = ScreenshotEditorController(image: photo.image, filename: photo.filename, imageCopy: copy) { _ in
            XCTFail("Copying a masked image must never create a session.")
            return .copied
        } onClose: { closes += 1 }
        let window = try XCTUnwrap(editor.window)
        defer { window.close() }
        let draft = editor.draft
        draft.setRedacting(true)
        draft.coverCenter(in: CGSize(width: photo.image.width, height: photo.image.height))
        let masks = draft.masks
        func command(_ key: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: key == "s" ? 1 : 8))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
        }
        func waitForCopy() async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while draft.copyingPNG, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(draft.copyingPNG)
            XCTAssertNil(draft.saved)
            XCTAssertFalse(draft.saving)
            XCTAssertEqual(closes, 0)
        }
        try command("s")
        XCTAssertFalse(draft.saving)
        XCTAssertFalse(draft.copyingPNG)
        try command("c")
        XCTAssertTrue(draft.copyingPNG)
        XCTAssertFalse(editor.shouldAllowTermination())
        draft.startDrag()
        draft.undoMask()
        draft.setRedacting(false)
        XCTAssertFalse(draft.dragging)
        XCTAssertTrue(draft.redacting)
        XCTAssertEqual(draft.masks, masks)
        board.revision += 1 // A newer copy arrives before the main actor runs the queued job.
        try await waitForCopy()
        XCTAssertEqual(draft.pngResult, .clipboardChanged)
        XCTAssertEqual(writes, 0)
        try command("c")
        editor.copyRedactedPNG()
        try await waitForCopy()
        XCTAssertEqual(draft.pngResult, .failed)
        XCTAssertTrue(draft.hasChanges)
        XCTAssertTrue(draft.canCopyPNG)
        XCTAssertEqual(writes, 1)
        try command("c")
        try await waitForCopy()
        XCTAssertEqual(draft.pngResult, .copied)
        XCTAssertFalse(draft.hasChanges)
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(draft.masks, masks)
        draft.nudge(dx: 1, dy: 0, pixels: CGSize(width: photo.image.width, height: photo.image.height))
        XCTAssertNil(draft.pngResult)
        XCTAssertTrue(draft.hasChanges)
        draft.undoMask()
        XCTAssertFalse(draft.hasChanges)
        draft.undoMask()
        try command("c")
        XCTAssertFalse(draft.copyingPNG)
        XCTAssertEqual(writes, 2)
    }

    @MainActor
    func testImageOnlyRenderFailsClosedAndChecksClipboardAfterEncoding() async throws {
        let (_, _, _, bytes) = try setupImage()
        let photo = try ScreenshotImport(data: bytes, filename: "Sensitive.png")
        let mask = RectF(x: 100, y: 82, width: 18, height: 26)
        var item: NSPasteboardItem?
        let copy = RedactedPNGCopy(photo: photo, revision: { 42 }) { value, _ in
            item = value
            return true
        }
        for invalid in [[], [RectF(x: 0, y: 0, width: 0, height: 2)],
                        [mask, RectF(x: 4.5, y: 0, width: 1, height: 1)],
                        [mask, RectF(x: 479, y: 0, width: 2, height: 1)]] {
            let result = await copy.copy(invalid, replacing: 42)
            XCTAssertEqual(result, .failed)
            XCTAssertNil(item)
        }
        var checks = 0
        let race = RedactedPNGCopy(photo: photo, revision: {
            checks += 1
            return checks == 1 ? 42 : 43
        }, publish: copy.publish)
        let conflict = await race.copy([mask], replacing: 42)
        XCTAssertEqual(conflict, .clipboardChanged)
        XCTAssertNil(item)
        let result = await copy.copy([mask], replacing: 42)
        XCTAssertEqual(result, .copied)
        XCTAssertEqual(item?.types, [.png])
        let png = try XCTUnwrap(item?.data(forType: .png))
        XCTAssertNil(png.range(of: Data(photo.filename.utf8)))
        let image = NSBitmapImageRep(cgImage: try ScreenshotImport(data: png, filename: "Copy.png").image)
        XCTAssertEqual(image.pixelsWide, 480)
        XCTAssertEqual(image.pixelsHigh, 320)
        for (x, y) in [(100, 82), (117, 107)] {
            let pixel = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            XCTAssertEqual(pixel.redComponent + pixel.greenComponent + pixel.blueComponent, 0)
            XCTAssertEqual(pixel.alphaComponent, 1)
        }
        XCTAssertGreaterThan(try XCTUnwrap(image.colorAt(x: 99, y: 82)?.usingColorSpace(.sRGB)).redComponent, 0.4)
    }

    @MainActor
    func testCopyOnlyWritesOnePrivatePNGWithoutCreatingSessionOrClipCache() async throws {
        let (workspace, store, board, bytes) = try setupImage()
        let root = URL(fileURLWithPath: store.homeDir).deletingLastPathComponent()
        let url = root.appendingPathComponent("Sensitive filename.png")
        try bytes.write(to: url)
        let photo = try ScreenshotImport(url: url)
        let editor = workspace.makeEditor(for: photo)
        defer { editor.close() }
        let draft = editor.draft
        func waitForCopy() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while draft.copyingPNG, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(draft.copyingPNG)
            XCTAssertNil(draft.saved)
        }
        draft.setRedacting(true)
        for mask in [RectF(x: 12, y: 45, width: 31, height: 90), RectF(x: 479, y: 319, width: 1, height: 1)] {
            draft.startDrag()
            draft.endDrag(mask)
        }
        editor.copyRedactedPNG()
        board.clearContents()
        XCTAssertTrue(board.setString("Newer copy", forType: .string))
        try await waitForCopy()
        XCTAssertEqual(draft.pngResult, .clipboardChanged)
        XCTAssertTrue(draft.hasChanges)
        XCTAssertEqual(board.string(forType: .string), "Newer copy")
        XCTAssertNil(board.data(forType: .png))
        editor.copyRedactedPNG()
        try await waitForCopy()
        XCTAssertEqual(draft.pngResult, .copied)
        XCTAssertFalse(draft.hasChanges)
        XCTAssertEqual(board.pasteboardItems?.count, 1)
        let item = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(item.types, [.png])
        XCTAssertNil(item.string(forType: .string))
        XCTAssertNil(item.string(forType: .fileURL))
        let png = try XCTUnwrap(item.data(forType: .png))
        XCTAssertEqual(png, try ImageRenderer.encodePNG(photo.redacting(draft.masks).image))
        XCTAssertNil(png.range(of: Data(photo.filename.utf8)))
        XCTAssertNil(png.range(of: Data(root.path.utf8)))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [url.lastPathComponent])
    }

    @MainActor
    func testRedactedSaveCoversRawCropCompositeAndPrivateClipboardButKeepsNoteText() async throws {
        let (workspace, store, board, bytes) = try setupImage()
        board.clearContents()
        XCTAssertTrue(board.setString("Previous copy", forType: .string))
        let revision = board.changeCount
        let photo = try ScreenshotImport(data: bytes, filename: "Sample.png")
        let editor = workspace.makeEditor(for: photo)
        defer { editor.close() }
        let area = RectF(x: 150, y: 120, width: 90, height: 64)
        let note = "Keep the filename Example.png in this note."
        editor.draft.begin(area)
        editor.draft.type(note, for: try XCTUnwrap(editor.draft.editing?.id))
        editor.draft.setRedacting(true)
        // One rectangle is in the crop's padding. The other is outside the crop.
        for mask in [RectF(x: 100, y: 82, width: 18, height: 26), RectF(x: 410, y: 300, width: 70, height: 20)] {
            editor.draft.startDrag()
            editor.draft.endDrag(mask)
        }
        XCTAssertEqual(board.changeCount, revision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.exportsDir))
        editor.save()
        let deadline = ContinuousClock.now + .seconds(5)
        while editor.draft.saving, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(editor.draft.saved, .copied)
        let snapshot = try await store.readSnapshotForReview()
        XCTAssertEqual(snapshot.sessions.count, 1)
        let session = try XCTUnwrap(snapshot.sessions.first)
        XCTAssertEqual(session.title, "Sample.png")
        XCTAssertEqual(session.annotations.map(\.comment), [note])
        XCTAssertEqual(session.annotations.map(\.bounds), [area])
        let raw = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(session.rawFreezeImagePath)))
        let composite = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(session.compositeImagePath)))
        let crop = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(session.annotations.first?.cropImagePath)))
        let copied = try XCTUnwrap(board.data(forType: .png))
        XCTAssertEqual(copied, composite)
        XCTAssertEqual(board.string(forType: .string), MarkdownExporter.export(session: session))
        func bitmap(_ data: Data) throws -> NSBitmapImageRep {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            return NSBitmapImageRep(cgImage: try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        }
        func expectBlack(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) throws {
            let color = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            XCTAssertLessThan(color.redComponent + color.greenComponent + color.blueComponent, 0.02)
            XCTAssertEqual(color.alphaComponent, 1)
        }
        for data in [raw, composite, copied] {
            let image = try bitmap(data)
            try expectBlack(image, 105, 93)
            try expectBlack(image, 479, 319)
        }
        try expectBlack(bitmap(crop), 105 - (150 - 56), 93 - (120 - 56))
        let original = NSBitmapImageRep(cgImage: photo.image)
        XCTAssertGreaterThan(try XCTUnwrap(original.colorAt(x: 105, y: 93)?.usingColorSpace(.sRGB)).redComponent, 0.4)
        XCTAssertGreaterThan(try XCTUnwrap(bitmap(raw).colorAt(x: 99, y: 93)?.usingColorSpace(.sRGB)).redComponent, 0.4)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.exportsDir).count, 3)
    }

    @MainActor
    func testInvalidRedactionAndBlockedStoreDoNotPublishAnyPixels() async throws {
        let (workspace, store, board, bytes) = try setupImage()
        let revision = board.changeCount
        let photo = try ScreenshotImport(data: bytes, filename: "Sample.png")
        let note = ScreenshotNote(id: UUID(), bounds: RectF(x: 20, y: 20, width: 50, height: 80), comment: "Keep me")
        do {
            _ = try await workspace.save(photo, notes: [note], masks: [RectF(x: 479, y: 0, width: 2, height: 1)],
                                         replacing: revision)
            XCTFail("Out-of-bounds masks must fail before any asset is staged.")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.homeDir))
            XCTAssertEqual(board.changeCount, revision)
        }
        // A regular file in place of the store directory forces a real write failure.
        try Data("blocked".utf8).write(to: URL(fileURLWithPath: store.homeDir))
        let editor = workspace.makeEditor(for: photo)
        defer { editor.close() }
        editor.draft.begin(note.bounds)
        editor.draft.type(note.comment, for: try XCTUnwrap(editor.draft.editing?.id))
        editor.draft.setRedacting(true)
        editor.draft.coverCenter(in: CGSize(width: 480, height: 320))
        let masks = editor.draft.masks
        editor.save()
        let deadline = ContinuousClock.now + .seconds(5)
        while editor.draft.saving, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(editor.draft.failed)
        XCTAssertTrue(editor.draft.canSave)
        XCTAssertEqual(editor.draft.masks, masks)
        XCTAssertEqual(editor.draft.notes.map(\.comment), [note.comment])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.exportsDir))
        XCTAssertEqual(board.changeCount, revision)
    }

    @MainActor
    func testSaveAndCopyCommitsOnceFromAnImageOnlyClipboardAndReviewAgrees() async throws {
        let (workspace, store, board, bytes) = try setupImage()
        board.clearContents()
        XCTAssertTrue(board.setData(bytes, forType: .png))
        let revision = board.changeCount
        let photo = try XCTUnwrap(ScreenshotSource.pasted(from: board)).decode()
        XCTAssertEqual(photo.filename, "Pasted Image.png")
        let editor = workspace.makeEditor(for: photo) { result in XCTFail("Copy failed with \(result)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.storeFilePath))
        XCTAssertEqual(board.changeCount, revision)
        for (bounds, text) in [
            (RectF(x: 0, y: 0, width: 1, height: 1), "First pin"),
            (RectF(x: 410, y: 280, width: 70, height: 40), "Second pin"),
        ] {
            editor.draft.begin(bounds)
            editor.draft.type(text, for: try XCTUnwrap(editor.draft.editing?.id))
        }
        editor.save()
        editor.save()
        let deadline = ContinuousClock.now + .seconds(5)
        while board.changeCount == revision, !editor.draft.failed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let saved = try await store.readSnapshotForReview()
        XCTAssertEqual(saved.sessions.count, 1)
        let session = try XCTUnwrap(saved.sessions.first)
        XCTAssertEqual(session.annotations.map(\.comment), ["First pin", "Second pin"])
        XCTAssertEqual(session.annotations.map(\.pinNumber), [1, 2])
        XCTAssertEqual(board.string(forType: .string), MarkdownExporter.export(session: session))
        let composite = URL(fileURLWithPath: try XCTUnwrap(session.compositeImagePath))
        XCTAssertEqual(board.data(forType: .png), try Data(contentsOf: composite))
        XCTAssertNotEqual(board.data(forType: .png), bytes)
        let review = FeedbackReview()
        await review.reload(from: store)
        XCTAssertEqual(review.pins.map(\.comment), ["First pin", "Second pin"])
        XCTAssertTrue(workspace.shouldAllowTermination())
    }

    @MainActor
    func testSaveClickKeepsCopyMadeBeforeTheFirstTaskRuns() async throws {
        let (workspace, store, board, bytes) = try setupImage()
        board.clearContents()
        XCTAssertTrue(board.setData(bytes, forType: .png))
        let photo = try XCTUnwrap(ScreenshotSource.pasted(from: board)).decode()
        var outcomes: [ScreenshotWorkspace.SaveResult] = []
        let editor = workspace.makeEditor(for: photo) { outcomes.append($0) }
        defer { editor.close() }
        editor.draft.begin(.init(x: 7, y: 9, width: 1, height: 1))
        editor.draft.type("Protect the newer copy", for: try XCTUnwrap(editor.draft.editing?.id))
        editor.save()
        // Change the pasteboard in the same main actor turn, before yielding.
        board.clearContents()
        XCTAssertTrue(board.setString("A newer copy", forType: .string))
        let newer = board.changeCount

        let deadline = ContinuousClock.now + .seconds(5)
        while editor.draft.saving, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(editor.draft.saved, .clipboardChanged)
        XCTAssertEqual(outcomes, [.clipboardChanged])
        XCTAssertEqual(board.changeCount, newer)
        XCTAssertEqual(board.string(forType: .string), "A newer copy")
        XCTAssertNil(board.data(forType: .png))
        let saved = try await store.readSnapshotForReview()
        XCTAssertEqual(saved.sessions.count, 1)
        XCTAssertEqual(saved.sessions.first?.annotations.map(\.comment), ["Protect the newer copy"])
    }

    @MainActor
    func testChangedClipboardKeepsNewerContentsButStillCommitsTheOriginalImage() async throws {
        let (workspace, store, board, bytes) = try setupImage()
        board.clearContents()
        board.setData(bytes, forType: .png)
        let source = try XCTUnwrap(ScreenshotSource.pasted(from: board))
        let revision = board.changeCount
        board.clearContents()
        board.setString("An unrelated copy", forType: .string)
        XCTAssertNil(ScreenshotSource.pasted(from: board))
        let note = ScreenshotNote(id: UUID(), bounds: .init(x: 479, y: 319, width: 1, height: 1), comment: "Corner")
        let result = try await workspace.save(source.decode(), notes: [note], replacing: revision)
        XCTAssertEqual(result, .clipboardChanged)
        XCTAssertEqual(board.string(forType: .string), "An unrelated copy")
        XCTAssertNil(board.data(forType: .png))
        let snapshot = try await store.readSnapshotForReview()
        XCTAssertEqual(snapshot.sessions.map(\.title), ["Pasted Image.png"])
        XCTAssertEqual(snapshot.sessions.first?.annotations.first?.bounds, note.bounds)
    }

    @MainActor
    func testOpeningAndClosingAPastedFileURLLeavesNoSavedSessionOrExports() async throws {
        let (workspace, store, board, bytes) = try setupImage()
        let source = URL(fileURLWithPath: store.homeDir).deletingLastPathComponent().appendingPathComponent("pasted image.png")
        try bytes.write(to: source)
        board.clearContents()
        board.setString(source.absoluteString, forType: .fileURL)
        let photo = try XCTUnwrap(ScreenshotSource.pasted(from: board)).decode()
        XCTAssertEqual(photo.filename, source.lastPathComponent)
        let editor = workspace.makeEditor(for: photo)
        editor.close()
        XCTAssertTrue(workspace.shouldAllowTermination())
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.storeFilePath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.exportsDir))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }
}
