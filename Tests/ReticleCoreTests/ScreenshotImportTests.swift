import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ReticleCore

final class ScreenshotImportTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var store: AnnotationStore { AnnotationStore(homeDir: root.appendingPathComponent("store").path) }
    private let marker = "private-source-metadata"

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    // EXIF orientation 6 puts the left half (black by default) at the top
    // of a 240 × 400 portrait image. The other half is always white.
    private func fixture(_ type: UTType = .png, orientation: Int = 1, leftGray: CGFloat = 0) throws -> Data {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        for x in [0, 200] {
            ctx.setFillColor(gray: x == 0 ? leftGray : 1, alpha: 1)
            ctx.fill(CGRect(x: x, y: 0, width: 200, height: 240))
        }
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: marker],
        ]
        CGImageDestinationAddImage(destination, try XCTUnwrap(ctx.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    private func asset(_ path: String?, width: Int, height: Int) throws -> Data {
        let url = URL(fileURLWithPath: try XCTUnwrap(path))
        XCTAssertEqual(url.deletingLastPathComponent().path, store.exportsDir)
        XCTAssertEqual(url.pathExtension, "png")
        XCTAssertEqual(try SecurityFS.permissions(of: url.path), 0o600)
        let bytes = try Data(contentsOf: url)
        XCTAssertNil(bytes.range(of: Data(marker.utf8)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, height)
        return bytes
    }

    func testTwoPinsCommitTogetherWithOrientedPixelsAndPrivateIndependentAssets() throws {
        let original = try fixture(.jpeg, orientation: 6)
        XCTAssertNotNil(original.range(of: Data(marker.utf8)))
        let folder = root.appendingPathComponent(marker)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("Checkout details.JPG")
        try original.write(to: url)
        let imported = try ScreenshotImport(url: url)
        let first = RectF(x: 70, y: 80, width: 1, height: 1)
        let second = RectF(x: 130, y: 300, width: 50, height: 32)
        let saved = try imported.save(notes: [(first, "Align"), (second, "Change price")], to: store)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(saved.title, url.lastPathComponent)
        XCTAssertEqual(saved.surface, TargetSurfaceContext(
            surfaceKind: .regionOnly, appName: "Image", windowTitle: saved.title,
            windowBounds: RectF(x: 0, y: 0, width: 240, height: 400), displayScale: 1
        ))
        XCTAssertEqual(saved.imageOriginPoints, .zero)
        XCTAssertTrue(saved.frozen)
        XCTAssertEqual(saved.annotations.map(\.pinNumber), [1, 2])
        XCTAssertEqual(saved.annotations.map(\.bounds), [first, second])
        XCTAssertEqual(saved.annotations.map(\.comment), ["Align", "Change price"])
        XCTAssertTrue(saved.annotations.allSatisfy {
            $0.kind == .region && $0.sessionId == saved.id && $0.eventSeq == 1 && $0.targets.isEmpty
        })
        let snapshot = try store.readSnapshot()
        XCTAssertEqual(snapshot.lastEventSeq, 1)
        XCTAssertEqual(try ReticleJSON.makeEncoder().encode(snapshot.sessions), try ReticleJSON.makeEncoder().encode([saved]))
        XCTAssertNil(try Data(contentsOf: URL(fileURLWithPath: store.storeFilePath)).range(of: Data(marker.utf8)))
        XCTAssertEqual(try SecurityFS.permissions(of: store.exportsDir), 0o700)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.exportsDir).count, 4)

        let raw = try asset(saved.rawFreezeImagePath, width: 240, height: 400)
        let composite = try asset(saved.compositeImagePath, width: 240, height: 400)
        XCTAssertEqual(composite, ImageRenderer.renderComposite(freezeImage: imported.image, session: saved))
        let clean = try XCTUnwrap(ClipCache.decodeCGImage(from: raw))
        let marked = try XCTUnwrap(ClipCache.decodeCGImage(from: composite))
        for (index, pin) in saved.annotations.enumerated() {
            let crop = try asset(pin.cropImagePath, width: index == 0 ? 113 : 162, height: index == 0 ? 113 : 144)
            XCTAssertEqual(crop, ImageRenderer.renderCrop(freezeImage: imported.image, annotation: pin, padding: 56))
            var renumbered = pin
            renumbered.pinNumber = 3 - pin.pinNumber
            XCTAssertNotEqual(crop, ImageRenderer.renderCrop(freezeImage: imported.image, annotation: renumbered, padding: 56))

            let patch = RectF(cgRect: pin.bounds.cgRect.insetBy(dx: -30, dy: -30))
            func pixels(_ image: CGImage) throws -> [UInt8] {
                try XCTUnwrap(ImageRenderer.lumaSignature(
                    of: image, cropBounds: patch, imageOriginPoints: .zero, displayScale: 1
                ))
            }
            let plain = try pixels(clean)
            XCTAssertTrue(plain.allSatisfy { index == 0 ? $0 < 5 : $0 > 250 })
            XCTAssertNotEqual(try pixels(marked), plain)
        }
    }

    func testRedactionsRequireWholeOrientedPixelsAndAnEmptyListReusesTheImage() throws {
        let photo = try ScreenshotImport(data: fixture(.jpeg, orientation: 6), filename: "Portrait.jpg")
        XCTAssertTrue(try photo.redacting([]).image === photo.image)
        let corner = RectF(x: 239, y: 399, width: 1, height: 1)
        XCTAssertNoThrow(try photo.redacting([corner]))
        for bad in [
            .zero, RectF(x: -1, y: 0, width: 1, height: 1), RectF(x: 0, y: -1, width: 1, height: 1),
            RectF(x: 239, y: 0, width: 2, height: 1), RectF(x: 0, y: 399, width: 1, height: 2),
            RectF(x: 5, y: 5, width: -1, height: 1), RectF(x: 0, y: 0, width: 1, height: 0),
            RectF(x: 0.5, y: 0, width: 1, height: 1), RectF(x: 0, y: 0, width: 1, height: 1.5),
            RectF(x: 0, y: .nan, width: 1, height: 1), RectF(x: 0, y: 0, width: .infinity, height: 1),
        ] {
            XCTAssertThrowsError(try photo.redacting([corner, bad]))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.homeDir))
    }

    func testRedactionsReplaceOnlyCoveredPixelsInANewDisplayP3Bitmap() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let pixels = Data([
            255, 0, 0, 255,  0, 128, 0, 128,  0, 0, 0, 0,       0, 0, 0, 0,
            0, 0, 255, 255,  32, 16, 8, 64,   47, 92, 201, 255, 0, 64, 0, 64,
        ])
        let source = try XCTUnwrap(CGImage(
            width: 4, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 16, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: try XCTUnwrap(CGDataProvider(data: pixels as CFData)),
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let photo = try ScreenshotImport(data: XCTUnwrap(ImageRenderer.encodePNG(source)), filename: "Color.png")
        let original = try XCTUnwrap(photo.image.dataProvider?.data) as Data
        let masks = [
            RectF(x: 0, y: 0, width: 1, height: 1),
            RectF(x: 3, y: 0, width: 1, height: 2),
            RectF(x: 2, y: 1, width: 2, height: 1),
        ]
        let result = try photo.redacting(masks)
        XCTAssertEqual(result.filename, photo.filename)
        XCTAssertEqual(result.image.colorSpace, space)
        XCTAssertEqual(result.image.width, 4)
        XCTAssertEqual(result.image.height, 2)
        XCTAssertEqual(try XCTUnwrap(result.image.dataProvider?.data) as Data, Data([
            0, 0, 0, 255,    0, 128, 0, 128,  0, 0, 0, 0,    0, 0, 0, 255,
            0, 0, 255, 255,  32, 16, 8, 64,   0, 0, 0, 255,  0, 0, 0, 255,
        ]))
        XCTAssertEqual(try XCTUnwrap(photo.image.dataProvider?.data) as Data, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.homeDir))
    }

    func testRedactionPreserves16BitSamplesBesideTheMask() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let samples: [UInt16] = [12345, 23456, 34567, 65535, 45678, 56789, 12345, 65535]
        let bytes = samples.withUnsafeBytes { Data($0) }
        let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        let source = try XCTUnwrap(CGImage(
            width: 2, height: 1, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: 16, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: format), provider: try XCTUnwrap(CGDataProvider(data: bytes as CFData)),
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let photo = try ScreenshotImport(data: XCTUnwrap(ImageRenderer.encodePNG(source)), filename: "16bit.png")
        let result = try photo.redacting([RectF(x: 1, y: 0, width: 1, height: 1)])
        XCTAssertEqual(result.image.bitsPerComponent, 16)
        let expected: [UInt16] = [12345, 23456, 34567, 65535, 0, 0, 0, 65535]
        XCTAssertEqual(try XCTUnwrap(result.image.dataProvider?.data) as Data, expected.withUnsafeBytes { Data($0) })
    }

    func testMaskedContentCannotAffectRawCompositePaddedCropsOrClips() throws {
        let cache = ClipCache(cacheDir: root.appendingPathComponent("clips").path)
        func export(leftGray: CGFloat) throws -> [Data] {
            let input = try fixture(.tiff, orientation: 6, leftGray: leftGray)
            XCTAssertNotNil(input.range(of: Data(marker.utf8)))
            let photo = try ScreenshotImport(data: input, filename: "Portrait.tiff")
            // The left half is at the top after rotation. The first pin is
            // inside the mask. The next 2 see it only in their crop padding.
            let mask = RectF(x: 0, y: 0, width: 240, height: 200)
            let saved = try photo.redacting([mask]).save(notes: [
                (RectF(x: 100, y: 120, width: 1, height: 1), "Covered"),
                (RectF(x: 70, y: 220, width: 1, height: 1), "Left"),
                (RectF(x: 160, y: 240, width: 1, height: 1), "Right"),
            ], to: store)
            XCTAssertEqual(saved.annotations.count, 3)
            func checked(_ path: String?, _ width: Int, _ height: Int) throws -> Data {
                let png = try asset(path, width: width, height: height)
                let clip = try cache.registerFile(atPath: XCTUnwrap(path), dedupe: false)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: clip.path)), png)
                return png
            }
            var output = [
                try checked(saved.rawFreezeImagePath, 240, 400),
                try checked(saved.compositeImagePath, 240, 400),
            ]
            for pin in saved.annotations {
                let crop = try checked(pin.cropImagePath, 113, 113)
                XCTAssertNotEqual(crop, ImageRenderer.renderCrop(freezeImage: photo.image, annotation: pin, padding: 56))
                output.append(crop)
            }
            return output
        }
        XCTAssertEqual(try export(leftGray: 0.25), try export(leftGray: 1))
    }

    func testPastedBytesShareDecodingButOnlyPasteAcceptsTIFF() throws {
        let bytes = try fixture(.tiff, orientation: 6)
        let url = root.appendingPathComponent("Pasted Image.tiff")
        try bytes.write(to: url)
        XCTAssertThrowsError(try ScreenshotImport(url: url))
        let imported = try ScreenshotImport(data: bytes, filename: url.path)
        XCTAssertEqual(imported.filename, url.lastPathComponent)
        XCTAssertEqual(imported.image.width, 240)
        XCTAssertEqual(imported.image.height, 400)
        let jpeg = try ScreenshotImport(data: fixture(.jpeg, orientation: 6), filename: "Pasted Image.jpg")
        XCTAssertEqual(jpeg.image.width, 240)
        XCTAssertEqual(jpeg.image.height, 400)
        XCTAssertThrowsError(try ScreenshotImport(data: bytes, filename: "Pasted Image.png"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.homeDir))
    }

    func testInvalidNotesDoNotCreateStoreOrCommitAPartialBatch() throws {
        let imported = try ScreenshotImport(data: fixture(), filename: "Pasted Image.png")
        let point = RectF(x: 399, y: 239, width: 1, height: 1)
        XCTAssertThrowsError(try imported.save(notes: [], to: store))
        XCTAssertThrowsError(try imported.save(notes: [(point, "Keep"), (point, " \n\t")], to: store))
        for bounds in [
            .zero, RectF(x: -1, y: 0, width: 1, height: 1), RectF(x: 399, y: 239, width: 2, height: 1),
            RectF(x: 0, y: 240, width: 1, height: 1), RectF(x: 0.5, y: 0, width: 1, height: 1),
            RectF(x: 0, y: 0, width: 1, height: 1.5), RectF(x: .nan, y: 0, width: 1, height: 1),
            RectF(x: 0, y: .infinity, width: 1, height: 1),
        ] {
            XCTAssertThrowsError(try imported.save(notes: [(point, "Keep"), (bounds, "Invalid")], to: store))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.homeDir))
    }

    func testConcurrentImportsAndOrphanSweepsKeepEveryCommittedImage() async throws {
        let imported = try ScreenshotImport(data: fixture(), filename: "Review.png")
        let home = store.homeDir
        let count = 6
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<count {
                group.addTask {
                    let writer = AnnotationStore(homeDir: home)
                    let notes = (1...4).map { pin in
                        (RectF(x: Double(pin * 60), y: 60, width: 1, height: 1), "Batch \(index), pin \(pin)")
                    }
                    _ = try imported.save(notes: notes, to: writer)
                    _ = try writer.pruneExpiredAndOrphans()
                }
            }
            try await group.waitForAll()
        }
        let snapshot = try store.readSnapshot()
        XCTAssertEqual(snapshot.sessions.count, count)
        XCTAssertEqual(snapshot.lastEventSeq, UInt64(count))
        var referenced = Set<String>()
        for session in snapshot.sessions {
            let assets = [session.rawFreezeImagePath, session.compositeImagePath] + session.annotations.map(\.cropImagePath)
            for path in assets {
                referenced.insert(try XCTUnwrap(path))
            }
        }
        XCTAssertEqual(referenced.count, count * 6)
        let exports = try FileManager.default.contentsOfDirectory(atPath: store.exportsDir)
        XCTAssertEqual(Set(exports.map { (store.exportsDir as NSString).appendingPathComponent($0) }), referenced)
    }

    func testFailedStoreReplacementRemovesOnlyThisImportsAssets() throws {
        let imported = try ScreenshotImport(data: fixture(), filename: "Screen.png")
        let point = RectF(x: 0, y: 0, width: 1, height: 1)
        let first = try imported.save(notes: [(point, "Existing")], to: store)
        let fm = FileManager.default
        let before = try fm.contentsOfDirectory(atPath: store.exportsDir).sorted()
        // The previous store is still readable, so the failure happens at
        // the final rename, after all screenshot assets have been published.
        try fm.setAttributes([.immutable: true], ofItemAtPath: store.storeFilePath)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: store.storeFilePath) }
        XCTAssertThrowsError(try imported.save(notes: [(point, "New"), (point, "Another")], to: store))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: store.exportsDir).sorted(), before)
        XCTAssertEqual(try store.listSessions().map(\.id), [first.id])
        XCTAssertEqual(try store.currentEventSeq(), 1)
    }

    func testRejectsUnsafeAndOversizedInputsBeforeSaving() throws {
        let file = root.appendingPathComponent("Source.png")
        let link = root.appendingPathComponent("Link.png")
        let pipe = root.appendingPathComponent("Pipe.png")
        let bytes = try fixture()
        try bytes.write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertEqual(Darwin.mkfifo(pipe.path, 0o600), 0)
        XCTAssertThrowsError(try ScreenshotImport(url: link))
        XCTAssertThrowsError(try ScreenshotImport(url: pipe))
        XCTAssertThrowsError(try ScreenshotImport(data: Data(), filename: "Empty.png"))
        XCTAssertThrowsError(try ScreenshotImport(data: bytes, filename: "Wrong.jpg"))
        XCTAssertThrowsError(try ScreenshotImport(data: bytes.prefix(bytes.count / 2), filename: "Cut.png"))
        let jpeg = try fixture(.jpeg)
        XCTAssertThrowsError(try ScreenshotImport(data: jpeg.dropLast(2), filename: "Cut.jpg"))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 50 * 1024 * 1024 + 1)
        try handle.close()
        XCTAssertThrowsError(try ScreenshotImport(url: file)) { XCTAssertTrue($0.localizedDescription.contains("50 MiB")) }
        // Valid 8001 × 8000 one-bit black PNG, compressed to 7860 bytes.
        // Reject its dimensions without allocating the full raster.
        let oversized = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAH0EAAB9AAQAAAADBSPtnAAAee0lEQVR4nOzBAQEAAACAkP6v7ggK"
            + String(repeating: "A", count: 5458) + "CA24MDEgAAAABB/1/3I1Q"
            + String(repeating: "A", count: 4894) + "ICDAFemAAGEjhY+AAAAAElFTkSuQmCC"
        ))
        XCTAssertThrowsError(try ScreenshotImport(data: oversized, filename: "Big.png")) {
            XCTAssertTrue($0.localizedDescription.contains("64 megapixels"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.homeDir))
    }
}
