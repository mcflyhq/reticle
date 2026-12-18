import AppKit
import ReticleCore
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

/// The persistent store outlives the temporary clip index. Use synthetic PNGs,
/// a home containing spaces and a private pasteboard throughout.
@MainActor
final class ClipReferenceTests: XCTestCase {
    @MainActor private struct Fixture {
        let exporter: PasteboardExporter
        let session: AnnotationSession
        let crop: Data
        let composite: Data

        var clips: ClipCache { exporter.clipCache }

        func export(_ mode: AssetReferenceMode, session: AnnotationSession? = nil) async throws -> PasteboardExportResult {
            try await exporter.exportSessionAsync(
                session ?? self.session, frozenImage: nil, imageOriginPoints: .zero,
                verbosity: .standard, assetMode: mode, copyToPasteboard: false, persistToStore: false
            )
        }
    }

    private func png(_ gray: CGFloat) throws -> Data {
        let pixels = try XCTUnwrap(CGContext(
            data: nil, width: 24, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        pixels.setFillColor(CGColor(gray: gray, alpha: 1))
        pixels.fill(CGRect(x: 0, y: 0, width: 24, height: 12))
        return try XCTUnwrap(ImageRenderer.encodePNG(try XCTUnwrap(pixels.makeImage())))
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reticle-clip-test-\(UUID())")
        let store = AnnotationStore(homeDir: root.appendingPathComponent("Application Support/Reticle").path, environment: [:])
        let clips = ClipCache(cacheDir: root.appendingPathComponent("clips").path, environment: [:])
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock { @MainActor in
            board.releaseGlobally()
            try FileManager.default.removeItem(at: root)
        }
        let crop = try png(0.25)
        let composite = try png(0.75)
        let pin = Annotation(
            id: "pin", pinNumber: 1, sessionId: "fixture", kind: .region,
            comment: "Synthetic clip", bounds: RectF(x: 4, y: 4, width: 6, height: 6),
            cropImagePath: try store.saveExportImage(crop, filename: "crop.png"),
            clipId: try clips.registerPNGData(crop).id, frameId: "frame"
        )
        let frame = CaptureFrame(
            id: "frame", compositeImagePath: try store.saveExportImage(composite, filename: "composite.png"),
            compositeClipId: try clips.registerPNGData(composite).id,
            compositeFingerprint: CaptureFrame.makeCompositeFingerprint(
                annotations: [pin], markerColor: .blue, windowBounds: nil, webAreaFrame: nil
            )
        )
        let session = AnnotationSession(
            id: "fixture", title: "Synthetic", surface: .init(surfaceKind: .nativeMacOS, appName: "Fixture"),
            compositeImagePath: frame.compositeImagePath, frames: [frame], annotations: [pin]
        )
        return Fixture(
            exporter: PasteboardExporter(store: store, clipCache: clips, pasteboard: board),
            session: session, crop: crop, composite: composite
        )
    }

    func testFramedExportBindsPathsAndTokensToPNGBytesAfterManifestLoss() async throws {
        let f = try fixture()
        try FileManager.default.removeItem(atPath: f.clips.manifestPath)
        let decoys = try [f.clips.registerPNGData(png(0)), f.clips.registerPNGData(png(1))]
        XCTAssertEqual(decoys.map(\.id), [1, 2])

        let paths = try await f.export(.path)
        let tokens = try await f.export(.token, session: paths.session)
        XCTAssertEqual(paths.primaryClipPNG, f.composite)
        for (id, bytes) in [(paths.session.annotations[0].clipId, f.crop),
                            (paths.session.frames?.first?.compositeClipId, f.composite)] {
            let entry = try XCTUnwrap(f.clips.resolve(id: XCTUnwrap(id)))
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.path)), bytes)
            XCTAssertTrue(paths.markdown.contains("@\(entry.path)"))
            XCTAssertTrue(tokens.markdown.contains(ClipCache.formattedOutput(for: entry, mode: .token)))
        }
        for decoy in decoys {
            XCTAssertFalse(paths.markdown.contains(decoy.path))
            XCTAssertFalse(tokens.markdown.contains("[reticle#\(decoy.id) "))
        }
        XCTAssertEqual(try f.clips.list().count, 4, "A warm export must reuse the matching clips")
    }

    func testLegacyAndSinglePinExportsRecoverAfterClear() async throws {
        let f = try fixture()
        var session = f.session
        session.frames = nil
        session.annotations[0].frameId = nil
        try f.clips.clear()
        let decoy = try f.clips.registerPNGData(png(1))
        let legacy = try await f.export(.path, session: session)
        let single = try f.exporter.exportSingleAnnotation(
            session.annotations[0], in: session, frozenImage: nil, imageOriginPoints: .zero,
            verbosity: .standard, assetMode: .token, copyToPasteboard: false
        )
        let clip = try XCTUnwrap(f.clips.resolve(id: XCTUnwrap(single.annotation.clipId)))
        XCTAssertNotEqual(clip.id, decoy.id)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: clip.path)), f.crop)
        XCTAssertEqual(single.cropPNG, f.crop)
        XCTAssertTrue(single.markdown.contains(ClipCache.formattedOutput(for: clip, mode: .token)))
        XCTAssertTrue(legacy.markdown.contains("@\(clip.path)"))
        XCTAssertFalse(legacy.markdown.contains(decoy.path))
    }

    func testUnavailableCacheFallsBackToEscapedStorePathWithoutFabricatingTokens() async throws {
        let f = try fixture()
        try Data("damaged".utf8).write(to: URL(fileURLWithPath: f.clips.manifestPath))
        let result = try await f.export(.token)
        XCTAssertNil(result.session.annotations[0].clipId)
        XCTAssertNil(result.session.frames?.first?.compositeClipId)
        let original = MarkdownExporter.export(session: f.session, options: .init(assetMode: .token))
        for markdown in [original, result.markdown] {
            XCTAssertFalse(markdown.contains("[reticle#"))
            XCTAssertTrue(markdown.contains("Application\\ Support/Reticle/exports/crop.png"))
        }
    }

    func testMissingCropCannotBorrowAnotherPinsValidLookup() async throws {
        let f = try fixture()
        var session = f.session
        var missing = session.annotations[0]
        missing.id = "missing"
        missing.pinNumber = 2
        missing.cropImagePath = nil
        session.annotations.append(missing)
        let result = try await f.export(.token, session: session)
        XCTAssertNil(result.session.annotations[1].clipId)
        XCTAssertFalse(try XCTUnwrap(result.markdown.components(separatedBy: "### #2").last).contains("[reticle#"))
    }

    func testSameLengthClipReplacementCannotRedirectExport() async throws {
        let f = try fixture()
        let stale = try XCTUnwrap(f.clips.resolve(id: 1))
        var changed = f.crop
        changed[changed.count / 2] ^= 1
        try changed.write(to: URL(fileURLWithPath: stale.path), options: .atomic)
        let result = try await f.export(.path)
        let clip = try XCTUnwrap(f.clips.resolve(id: XCTUnwrap(result.session.annotations[0].clipId)))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: clip.path)), f.crop)
        XCTAssertFalse(result.markdown.contains(stale.path))
        let next = try await f.export(.path)
        XCTAssertEqual(next.session.annotations[0].clipId, clip.id)
        XCTAssertEqual(try f.clips.list().count, 2)
        XCTAssertNil(try f.clips.resolve(id: stale.id))
    }

    func testConcurrentPinCannotInheritAReissuedClipFromTheExport() async throws {
        let f = try fixture()
        var stored = f.session
        var other = stored.annotations[0]
        other.id = "other"
        other.pinNumber = 2
        other.comment = "Concurrent pin"
        let bytes = try png(0.5)
        other.cropImagePath = try f.exporter.store.saveExportImage(bytes, filename: "other.png")
        other.clipId = try f.clips.registerPNGData(bytes).id
        stored.annotations.append(other)
        try f.exporter.store.createSession(stored)
        try f.clips.clear()
        // Simulate losing the whole temporary index, including its next ID.
        try FileManager.default.removeItem(atPath: f.clips.manifestPath)
        try f.clips.registerPNGData(png(0))
        try f.clips.registerPNGData(png(1))
        let result = try await f.exporter.exportSessionAsync(
            f.session, frozenImage: nil, imageOriginPoints: .zero,
            verbosity: .standard, assetMode: .token, copyToPasteboard: false, persistToStore: true
        )
        XCTAssertEqual(result.session.annotations[0].clipId, other.clipId)
        let otherText = try XCTUnwrap(result.markdown.components(separatedBy: "### #2").last)
        XCTAssertTrue(otherText.contains("Concurrent pin"))
        XCTAssertFalse(otherText.contains("[reticle#"))
        XCTAssertTrue(otherText.contains("Application\\ Support/Reticle/exports/other.png"))
        XCTAssertNil(result.compositePNG, "The merged pin invalidates the original composite.")
        XCTAssertEqual(try f.exporter.store.getAnnotation(id: other.id)?.annotation.comment, other.comment)
    }

    func testSinglePinExportDropsItsClipIfTheStoreLearnedOfANewMask() throws {
        let f = try fixture()
        var stored = f.session
        stored.prepareImagePrivacy(additionalBounds: [stored.annotations[0].bounds], frameID: "frame")
        try f.exporter.store.createSession(stored)
        let result = try f.exporter.exportSingleAnnotation(
            f.session.annotations[0], in: f.session, frozenImage: nil, imageOriginPoints: .zero,
            verbosity: .standard, assetMode: .token, copyToPasteboard: false
        )
        XCTAssertNil(result.cropPNG)
        XCTAssertNil(result.annotation.clipId)
        XCTAssertNil(result.annotation.cropImagePath)
        XCTAssertFalse(result.markdown.contains("[reticle#"))
    }
}
