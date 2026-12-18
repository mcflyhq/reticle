import AppKit
import ReticleCore
import SwiftUI
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class FeedbackImageTests: XCTestCase {
    private func store() throws -> AnnotationStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-image-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return AnnotationStore(homeDir: root.path, environment: [:])
    }

    private func session(_ store: AnnotationStore, legacy: Bool = false) -> AnnotationSession {
        let date = Date(timeIntervalSince1970: 1_797_242_400)
        let name = legacy ? "ses_team-pin-1.png" : "crop_ses_team_ann_1.png"
        let pin = Annotation(
            id: "ann_1", pinNumber: 1, sessionId: "ses_team", kind: .region, status: .acknowledged,
            comment: "Make the Invite button as tall as the email field.",
            bounds: .init(x: 318, y: 76, width: 76, height: 22),
            cropImagePath: store.exportsDir + "/" + name, clipId: 7, frameId: legacy ? nil : "f",
            thread: [.init(author: "agent", body: "Should the button stay the same width?",
                           createdAt: date.addingTimeInterval(60), needsClarification: true)], createdAt: date
        )
        return AnnotationSession(
            id: "ses_team", title: "Fieldwork · Team access",
            surface: .init(surfaceKind: .nativeMacOS, appName: "Fieldwork", windowTitle: "Team access"),
            frames: legacy ? nil : [.init(id: "f")],
            annotations: [
                pin,
                .init(id: "ann_2", pinNumber: 2, sessionId: "ses_team", kind: .region,
                      comment: "Show the invitation link below the email field.", bounds: .zero),
                .init(id: "ann_3", pinNumber: 3, sessionId: "ses_team", kind: .region, status: .resolved,
                      comment: "Keep the team owner at the top of the list.", bounds: .zero)
            ], createdAt: date, updatedAt: date
        )
    }

    private func write(_ sessions: [AnnotationSession], to store: AnnotationStore) throws {
        let data = try ReticleJSON.makeEncoder().encode(StoreSnapshot(sessions: sessions))
        try data.write(to: URL(fileURLWithPath: store.storeFilePath), options: .atomic)
    }

    @MainActor
    private func crop(_ session: AnnotationSession) throws -> Data {
        let row = HStack(spacing: 12) {
            Text("ana@example.com").foregroundStyle(.secondary)
                .padding(.leading, 10)
                .frame(width: 280, height: 34, alignment: .leading)
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.black.opacity(0.2)) }
            Text("Invite").fontWeight(.medium).foregroundStyle(.white)
                .frame(width: 76, height: 22)
                .background(Color.blue, in: .rect(cornerRadius: 6))
        }
        .frame(width: 420, height: 174)
        .background(.white)
        .environment(\.colorScheme, .light)
        let renderer = SwiftUI.ImageRenderer(content: row)
        renderer.scale = 2
        let surface = try XCTUnwrap(renderer.cgImage)
        return try XCTUnwrap(ReticleCore.ImageRenderer.renderCrop(
            freezeImage: surface, annotation: session.annotations[0], padding: 56, displayScale: 2,
            redactionBounds: session.imageRedactions(for: session.annotations[0].frameId).bounds
        ))
    }

    @MainActor
    private func record(_ window: ReviewWindow, _ name: String) throws {
        XCTAssertFalse(window.isVisible)
        let rep = try ScreenshotEditorController.bitmap(of: window)
        XCTAssertEqual(rep.pixelsWide, Int(try XCTUnwrap(window.contentView).bounds.width) * 2)
        if let path = ProcessInfo.processInfo.environment["RETICLE_UI_FRAMES"], !path.isEmpty {
            let url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(name + ".png")
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        }
    }

    @MainActor
    func testFindSelectionSpaceEscapeAndCopyStayOnOnePin() async throws {
        _ = NSApplication.shared
        let store = try store()
        let session = session(store)
        let data = try crop(session)
        _ = try store.saveExportImage(data, filename: "crop_ses_team_ann_1.png")
        try write([session], to: store)
        let model = FeedbackReview()
        let window = ReviewWindow(model: model, preview: true)
        defer { window.close() }
        var copied: String?
        window.copyPreview = { copied = model.preview }
        func key(_ text: String, _ code: UInt16, command: Bool = false, repeating: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? .command : [],
                                           timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                           characters: text, charactersIgnoringModifiers: text,
                                           isARepeat: repeating, keyCode: code))
        }
        let space = try key(" ", 49)
        await model.reload(from: store)
        window.layoutIfNeeded()
        XCTAssertNil(model.imageRequest)
        model.select([.pin("ann_1"), .pin("ann_2")])
        XCTAssertNil(model.imageRequest)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("f", 3, command: true)))
        await Task.yield()
        window.layoutIfNeeded()
        let search = try XCTUnwrap(model.find)
        model.open(try XCTUnwrap(search.current), in: search)
        await Task.yield()
        XCTAssertEqual(model.selection, [.pin("ann_1")])
        XCTAssertNil(model.imagePreview)
        let original = model.preview
        try record(window, "selected")
        window.sendEvent(space)
        guard case .loading = model.imagePreview else {
            return XCTFail("Space did not start a preview for the selected pin")
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while case .loading = model.imagePreview, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        guard case .ready(let image) = model.imagePreview else { return XCTFail("Missing selected crop") }
        XCTAssertEqual(image.width, 316)
        XCTAssertEqual(image.height, 268)
        XCTAssertEqual(image.thumbnail.width, image.width)
        XCTAssertEqual(model.preview, original)
        XCTAssertNil(copied)
        try record(window, "image")
        window.setContentSize(ReviewWindow.minimum)
        try record(window, "compact-image")
        window.sendEvent(try key(" ", 49, repeating: true))
        XCTAssertNotNil(model.imagePreview)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("c", 8, command: true)))
        XCTAssertEqual(copied, original)
        window.sendEvent(try key("\u{1b}", 53))
        XCTAssertNil(model.imagePreview)
        XCTAssertEqual(model.selection, [.pin("ann_1")])
        model.chooseFormat(.markdown)
        let markdown = model.preview
        await model.toggleImage(try XCTUnwrap(model.imageRequest))?.value
        try record(window, "compact-markdown-image")
        XCTAssertTrue(window.performKeyEquivalent(with: try key("c", 8, command: true)))
        XCTAssertEqual(copied, markdown)
        XCTAssertFalse(markdown.contains("invitation link"))
        window.sendEvent(space)
        XCTAssertNil(model.imagePreview)
        XCTAssertEqual(model.preview, markdown)
        let table = try XCTUnwrap(window.contentView?.controls(of: NSTableView.self).first)
        XCTAssertTrue(window.makeFirstResponder(table))
        window.sendEvent(space)
        XCTAssertNotNil(model.imagePreview)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36, command: true)))
        XCTAssertNil(model.imagePreview)
        await Task.yield()
        window.layoutIfNeeded()
        let editor = try XCTUnwrap(window.contentView?.controls(of: NSTextView.self).first(where: \.isEditable))
        XCTAssertTrue(window.makeFirstResponder(editor))
        window.sendEvent(space)
        await Task.yield()
        XCTAssertEqual(model.reply?.text, " ")
        XCTAssertNil(model.imagePreview)
        model.cancelReply()
        model.discardReply()
        window.layoutIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(table))
        window.sendEvent(space)
        XCTAssertNotNil(model.imagePreview)
        window.close()
        XCTAssertNil(model.imagePreview)
    }

    @MainActor
    func testDismissedSecureFieldInvalidatesOpenRequestAndRequiresCurrentMask() async throws {
        _ = NSApplication.shared
        let store = try store()
        var saved = session(store)
        let filename = "crop_ses_team_ann_1.png"
        _ = try store.saveExportImage(crop(saved), filename: filename)
        try write([saved], to: store)
        let model = FeedbackReview()
        await model.reload(from: store)
        model.select([.pin("ann_1")])
        let request = try XCTUnwrap(model.imageRequest)
        var secure = saved.annotations[1]
        secure.status = .dismissed
        secure.frameId = "f"
        secure.bounds = .init(x: 270, y: 74, width: 35, height: 29)
        secure.quotedText = ReticleConstants.redactedSecureFieldValue
        saved.annotations[1] = secure
        try write([saved], to: store)
        await model.toggleImage(request)?.value
        guard case .unavailable = model.imagePreview else { return XCTFail("Stale mask opened") }
        XCTAssertEqual(model.selection, [.pin("ann_1")])
        await model.reload(from: store)
        XCTAssertNil(model.imagePreview)
        XCTAssertNil(model.imageRequest)
        XCTAssertNil(model.toggleImage(request))

        // The old filename can survive the privacy pass if the dismissed
        // secure pin has neither a target rectangle nor a capture region.
        var damaged = saved
        damaged.annotations[1].bounds = .zero
        try write([damaged], to: store)
        await model.reload(from: store)
        if let unsafe = model.imageRequest {
            await model.toggleImage(unsafe)?.value
            guard case .unavailable = model.imagePreview else { return XCTFail("Unlocated secure field") }
        }

        saved.prepareImagePrivacy()
        let stamped = saved.imageRedactions(for: "f").filename(filename)
        let masked = try crop(saved)
        saved.annotations[0].cropImagePath = try store.saveExportImage(masked, filename: stamped)
        try write([saved], to: store)
        await model.reload(from: store)
        let safe = try XCTUnwrap(model.imageRequest)
        await model.toggleImage(safe)?.value
        guard case .ready(let image) = model.imagePreview else { return XCTFail("Missing masked crop") }
        let pixels = NSBitmapImageRep(cgImage: image.thumbnail)
        let redacted = try XCTUnwrap(pixels.colorAt(x: 44, y: 130))
        XCTAssertLessThan(redacted.redComponent, 0.1)
        XCTAssertLessThan(redacted.greenComponent, 0.1)
        XCTAssertLessThan(redacted.blueComponent, 0.1)
        model.closeImage()
        saved.frames?[0].displayScale = 1
        try write([saved], to: store)
        await model.toggleImage(safe)?.value
        guard case .unavailable = model.imagePreview else { return XCTFail("Stale scale opened") }
        await model.reload(from: store)
        XCTAssertNil(model.imageRequest)
    }

    @MainActor
    func testLegacyPinCropIsReadOnlyAndNeverAnImplicitAllPinsPreview() async throws {
        _ = NSApplication.shared
        let store = try store()
        var saved = session(store, legacy: true)
        saved.annotations = [saved.annotations[0]]
        let crop = try crop(saved)
        let image = try store.saveExportImage(crop, filename: "ses_team-pin-1.png")
        try write([saved], to: store)
        let storeURL = URL(fileURLWithPath: store.storeFilePath)
        let initial = try Data(contentsOf: storeURL)
        let model = FeedbackReview()
        await model.reload(from: store)
        XCTAssertEqual(model.pins.count, 1)
        XCTAssertNil(model.imageRequest)
        model.select([.pin("ann_1")])
        let request = try XCTUnwrap(model.imageRequest)
        await model.toggleImage(request)?.value
        guard case .ready = model.imagePreview else { return XCTFail("Missing imported crop") }
        model.beginFind()
        XCTAssertNil(model.imagePreview)
        XCTAssertNil(model.toggleImage(request))
        model.endFind()
        let pending = try XCTUnwrap(model.toggleImage(request))
        model.beginReply(to: try XCTUnwrap(model.pins.first))
        await pending.value
        XCTAssertNil(model.imagePreview)
        XCTAssertNotNil(model.reply)
        XCTAssertNil(model.toggleImage(request))
        model.cancelReply()
        let abandoned = try XCTUnwrap(model.toggleImage(request))
        model.select([])
        model.select([.pin("ann_1")])
        await abandoned.value
        XCTAssertNil(model.imagePreview)
        XCTAssertNil(model.toggleImage(request))
        XCTAssertEqual(try Data(contentsOf: storeURL), initial)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: image)), crop)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.homeDir).sorted(), ["exports", "store.json"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.exportsDir), ["ses_team-pin-1.png"])
    }

    @MainActor
    func testRejectsWrongNamesOutsidePathsAndAmbiguousPins() async throws {
        let store = try store()
        let session = session(store)
        var pin = session.annotations[0]
        for path in [
            "crop_ses_team_ann_1.png", store.homeDir + "/crop_ses_team_ann_1.png",
            store.exportsDir + "/../exports/crop_ses_team_ann_1.png", store.exportsDir + "/ses_team-pin-2.png",
            store.exportsDir + "/crop_ses_team_ann_2.png", store.exportsDir + "/crop_ses_other_ann_1.png",
            store.exportsDir + "/raw_ses_team.png", store.exportsDir + "/composite_ses_team_f.png",
            store.exportsDir + "/masked-invalid-crop_ses_team_ann_1.png",
            store.exportsDir + "/crop_ses_team_ann_1.png\0.png"
        ] {
            pin.cropImagePath = path
            XCTAssertNil(FeedbackImage.Request(store: store, session: session, pin: pin))
        }
        _ = try store.saveExportImage(crop(session), filename: "crop_ses_team_ann_1.png")
        let model = FeedbackReview()
        for index in 0...3 {
            var input = session
            switch index {
            case 0: input.annotations[1].id = input.annotations[0].id
            case 1: input.annotations[1].cropImagePath = input.annotations[0].cropImagePath
            case 2: input.frames?[0].rawImagePath = input.annotations[0].cropImagePath
            default: break
            }
            try write(index == 3 ? [input, input] : [input], to: store)
            await model.reload(from: store)
            model.select([.pin("ann_1")])
            if let request = model.imageRequest {
                await model.toggleImage(request)?.value
                guard case .unavailable = model.imagePreview else { return XCTFail("Opened ambiguous asset") }
            }
        }
    }

    @MainActor
    func testMissingLinkedReplacedAndOversizedFilesNeverFallBackToFrameOrClip() async throws {
        _ = NSApplication.shared
        let store = try store()
        var saved = session(store)
        let data = try crop(saved)
        let path = try XCTUnwrap(saved.annotations[0].cropImagePath)
        let fm = FileManager.default
        let other = try store.saveExportImage(data, filename: "freeze_ses_team_f.png")
        saved.frames?[0].rawImagePath = other
        saved.compositeImagePath = try store.saveExportImage(data, filename: "composite_ses_team_f.png")
        let model = FeedbackReview()
        let url = URL(fileURLWithPath: path)
        try write([saved], to: store)
        await model.reload(from: store)
        model.select([.pin("ann_1")])
        let request = try XCTUnwrap(model.imageRequest)
        func unavailable(_ reason: String) async {
            await model.toggleImage(request)?.value
            guard case .unavailable = model.imagePreview else { return XCTFail("Accepted \(reason)") }
            model.closeImage()
            XCTAssertEqual(model.selection, [.pin("ann_1")])
        }
        await unavailable("missing file")
        XCTAssertFalse(fm.fileExists(atPath: path))
        try fm.createSymbolicLink(atPath: path, withDestinationPath: other)
        await unavailable("symlink to frame")
        try fm.removeItem(atPath: path)
        try fm.linkItem(atPath: other, toPath: path)
        await unavailable("hard link to frame")
        try fm.removeItem(atPath: path)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        await unavailable("directory")
        try fm.removeItem(at: url)
        XCTAssertEqual(mkfifo(path, 0o600), 0)
        await unavailable("pipe")
        try fm.removeItem(at: url)
        try data.dropLast().write(to: url)
        try write([saved], to: store)
        await unavailable("truncated file")
        let oversized = try FileHandle(forWritingTo: url)
        try oversized.truncate(atOffset: 32 * 1024 * 1024 + 1)
        try oversized.close()
        try write([saved], to: store)
        await unavailable("oversized file")
        try data.write(to: url, options: .atomic)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: path)
        await unavailable("changed after store commit")
        try fm.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: path)
        let moved = store.homeDir + "/moved"
        try fm.moveItem(atPath: store.exportsDir, toPath: moved)
        try fm.createSymbolicLink(atPath: store.exportsDir, withDestinationPath: moved)
        await unavailable("redirected exports directory")
        let window = ReviewWindow(model: model, size: ReviewWindow.minimum, preview: true)
        defer { window.close() }
        await model.toggleImage(request)?.value
        try record(window, "compact-unavailable")
    }

    @MainActor
    func testThumbnailPixelLimitsAndSessionChange() async throws {
        let store = try store()
        let saved = session(store)
        let second = AnnotationSession(
            id: "other", title: "Other", surface: saved.surface,
            annotations: [.init(id: "ann_1", pinNumber: 1, sessionId: "other", kind: .region,
                                comment: "Different note", bounds: .zero)],
            createdAt: saved.createdAt.addingTimeInterval(-1), updatedAt: saved.updatedAt.addingTimeInterval(-1)
        )
        let model = FeedbackReview()
        for width in [3_200, 16_385] {
            let context = try XCTUnwrap(CGContext(
                data: nil, width: width, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            let png = try XCTUnwrap(ReticleCore.ImageRenderer.encodePNG(XCTUnwrap(context.makeImage())))
            _ = try store.saveExportImage(png, filename: "crop_ses_team_ann_1.png")
            try write([saved, second], to: store)
            await model.reload(from: store)
            model.chooseSession(saved.id)
            model.select([.pin("ann_1")])
            let request = try XCTUnwrap(model.imageRequest)
            await model.toggleImage(request)?.value
            if width == 3_200 {
                guard case .ready(let image) = model.imagePreview else { return XCTFail("No large thumbnail") }
                XCTAssertEqual(image.width, 3_200)
                XCTAssertEqual(image.thumbnail.width, 1_600)
            } else {
                guard case .unavailable = model.imagePreview else { return XCTFail("Excessive image width") }
            }
            model.chooseSession(second.id)
            XCTAssertNil(model.imagePreview)
            XCTAssertNil(model.imageRequest)
            XCTAssertNil(model.toggleImage(request))
        }
    }
}
