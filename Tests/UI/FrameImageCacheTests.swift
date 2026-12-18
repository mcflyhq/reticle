import CoreGraphics
import ReticleCore
import ReticleInspect
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class FrameImageCacheTests: XCTestCase {
    private func fixture() throws -> (AnnotationStore, ClipCache, FrameImageCache) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AnnotationStore(homeDir: root.path, environment: [:])
        let clips = ClipCache(cacheDir: root.appendingPathComponent("clips").path, environment: [:])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let pixels = try XCTUnwrap(CGContext(
            data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let pins = (1...2).map {
            Annotation(
                id: "p\($0)", pinNumber: $0, sessionId: "session", kind: .region,
                comment: "Pin \($0)", bounds: RectF(x: Double($0) * 42, y: 30, width: 25, height: 20),
                frameId: "frame"
            )
        }
        let source = try store.createSession(AnnotationSession(
            id: "session", title: "Test", surface: .init(surfaceKind: .nativeMacOS, appName: "Test"),
            frames: [CaptureFrame(id: "frame")], annotations: pins
        ))
        let job = FrameImageCache(
            source: source, pinID: "p2", frameID: "frame",
            image: SendableCGImage(try XCTUnwrap(pixels.makeImage())), color: .blue
        )
        return (store, clips, job)
    }

    func testCopyingASelectionCannotOverwriteTheStoredComposite() async throws {
        let (store, clips, job) = try fixture()
        XCTAssertTrue(try job.render(store: store))
        let original = try XCTUnwrap(store.getSession(id: job.source.id))
        let path = try XCTUnwrap(original.compositeImagePath)
        let originalPNG = try Data(contentsOf: URL(fileURLWithPath: path))
        let subset = SessionSyncPolicy.exportSelection(from: original, ids: ["p1"])
        let result = try await PasteboardExporter.prepareSessionExport(
            session: subset, activeFrozenImage: job.image, imageOriginPoints: .zero, markerColor: .blue,
            activeFrameID: "frame", store: store, clipCache: clips, persistToStore: false
        )
        XCTAssertNotEqual(try XCTUnwrap(result.compositePNG), originalPNG)
        XCTAssertNotEqual(result.session.compositeImagePath, path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), originalPNG)
        XCTAssertEqual(try store.getSession(id: job.source.id), original)
    }

    func testRepeatedFailedPinRetriesLeaveNoExportsAndRecoverTheCropOnce() throws {
        let (store, clips, job) = try fixture()
        var source = job.source
        var pin = source.annotations[0]
        pin.id = "retry"
        pin.pinNumber = 3
        pin.eventSeq = nil
        source.annotations.append(pin)
        let png = try XCTUnwrap(ImageRenderer.encodePNG(job.image.cgImage))
        var pending = UncommittedPin(pin, in: source, crop: png)
        pending.append(PinEdit(.reply("Follow up")))
        let fm = FileManager.default
        try fm.setAttributes([.immutable: true], ofItemAtPath: store.storeFilePath)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: store.storeFilePath) }
        for _ in 0..<2 {
            XCTAssertThrowsError(try pending.commit(store: store, clips: clips))
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: store.exportsDir).isEmpty)
        }
        try fm.setAttributes([.immutable: false], ofItemAtPath: store.storeFilePath)
        try store.replyToAnnotation(id: "p1", author: "agent", body: "Keep this")
        try pending.commit(store: store, clips: clips)
        try pending.commit(store: store, clips: clips)
        let saved = try XCTUnwrap(store.getSession(id: source.id))
        XCTAssertEqual(saved.annotations.map(\.id), ["p1", "p2", "retry"])
        XCTAssertEqual(saved.annotations[0].thread.map(\.body), ["Keep this"])
        let recovered = try XCTUnwrap(saved.annotations.first { $0.id == pin.id })
        XCTAssertEqual(recovered.thread.map(\.body), ["Follow up"])
        let path = try XCTUnwrap(recovered.cropImagePath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), png)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: store.exportsDir).count, 1)
    }

    func testCoalescedFrameDrawsSurvivingPinsAfterNewestIsRemoved() throws {
        let (store, _, job) = try fixture()
        try store.deleteAnnotation(id: "p2")
        XCTAssertTrue(try job.render(store: store))
        let saved = try XCTUnwrap(store.getSession(id: job.source.id))
        let frame = try XCTUnwrap(saved.frames?.first)
        XCTAssertEqual(saved.annotations.map(\.id), ["p1"])
        let raw = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(frame.rawImagePath)))
        let composite = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(frame.compositeImagePath)))
        XCTAssertEqual(raw, ImageRenderer.encodePNG(job.image.cgImage))
        XCTAssertEqual(composite, ImageRenderer.renderComposite(
            freezeImage: job.image.cgImage, annotations: saved.annotations, displayScale: frame.displayScale
        ))
        XCTAssertEqual(frame.compositeFingerprint, CaptureFrame.makeCompositeFingerprint(
            annotations: saved.annotations, markerColor: .blue, windowBounds: nil, webAreaFrame: nil
        ))
    }
}
