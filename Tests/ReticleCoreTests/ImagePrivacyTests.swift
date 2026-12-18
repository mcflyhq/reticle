import Foundation
import XCTest
@testable import ReticleCore

final class ImagePrivacyTests: XCTestCase {
    private let field = RectF(x: -91.25, y: 81, width: 25.5, height: 20)

    private func temporaryStore() throws -> AnnotationStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reticle-privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return AnnotationStore(homeDir: root.path, environment: [:])
    }

    private func pin(_ number: Int, frame: String?, secure: Bool = false) -> Annotation {
        // Only the crop padding of a neighboring pin overlaps this field.
        Annotation(
            id: "p\(number)", pinNumber: number, sessionId: "s", kind: .element, comment: "Note \(number)",
            bounds: secure ? field : RectF(x: -130, y: 80, width: 32, height: 25),
            targets: secure ? [TargetElementMeta(role: "AXTextField", subrole: "AXSecureTextField", screenRect: field)] : [],
            cropImagePath: "crop-\(number).png", clipId: 100 + number, frameId: frame
        )
    }

    private func session() -> AnnotationSession {
        let window = RectF(x: -180, y: 60, width: 160, height: 120)
        let frames = ["a", "b"].map { id in
            CaptureFrame(
                id: id, rawImagePath: "raw-\(id).png", compositeImagePath: "composite-\(id).png",
                compositeClipId: id == "a" ? 201 : 202, compositeFingerprint: "cached-\(id)",
                imageOriginPoints: PointF(x: -200, y: 40), displayScale: 2,
                windowBounds: window, compositeCropBounds: window
            )
        }
        return AnnotationSession(
            id: "s", title: "Synthetic",
            surface: TargetSurfaceContext(surfaceKind: .nativeMacOS, appName: "Fixture", windowBounds: window, displayScale: 2),
            compositeImagePath: "composite-a.png", rawFreezeImagePath: "raw-a.png",
            frames: frames, annotations: [pin(1, frame: "a"), pin(2, frame: "b")]
        )
    }

    private func assertNoCrop(_ pin: Annotation, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(pin.cropImagePath, pin.id, file: file, line: line)
        XCTAssertNil(pin.clipId, pin.id, file: file, line: line)
    }

    private func assertNoFrameImages(_ frame: CaptureFrame, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(frame.rawImagePath, file: file, line: line)
        XCTAssertNil(frame.compositeImagePath, file: file, line: line)
        XCTAssertNil(frame.compositeClipId, file: file, line: line)
        XCTAssertNil(frame.compositeFingerprint, file: file, line: line)
        XCTAssertNil(frame.compositeCropBounds, file: file, line: line)
    }

    func testLegacyReadSuppressesUnsafeReferencesWithoutRewritingStoreOrAssets() throws {
        let store = try temporaryStore()
        let bytes = Data("Original fixture bytes".utf8)
        let path = try store.saveExportImage(bytes, filename: "legacy.png")
        var legacy = session()
        legacy.frames = nil
        legacy.annotations = [pin(1, frame: nil), pin(2, frame: nil)]
        legacy.annotations[0].cropImagePath = path
        legacy.annotations[1].bounds = field
        legacy.annotations[1].quotedText = ReticleConstants.redactedSecureFieldValue
        let snapshot = StoreSnapshot(sessions: [legacy], lastEventSeq: 83)
        let encoded = try ReticleJSON.makeEncoder().encode(snapshot)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("imageMaskBounds"))
        try SecurityFS.atomicWrite(encoded, to: store.storeFilePath, mode: 0o600)
        func fileNumber(_ path: String) throws -> NSNumber {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber)
        }
        let storeFile = try fileNumber(store.storeFilePath)
        let assetFile = try fileNumber(path)

        let view = try XCTUnwrap(store.getSession(id: "s"))
        XCTAssertEqual(view.imageRedactions(for: nil).bounds, [field])
        XCTAssertNil(view.compositeImagePath)
        XCTAssertNil(view.rawFreezeImagePath)
        XCTAssertEqual(view.annotations.count, 2)
        for pin in view.annotations { assertNoCrop(pin) }
        // Repeated reads and pending results use the decoded snapshot cache.
        let pending = try store.getAllPending()
        XCTAssertEqual(pending.count, 2)
        for item in pending { assertNoCrop(item.annotation) }
        XCTAssertEqual(try store.currentEventSeq(), 83)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: store.storeFilePath)), encoded)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
        XCTAssertEqual(try fileNumber(store.storeFilePath), storeFile)
        XCTAssertEqual(try fileNumber(path), assetFile)
    }

    func testLateSecurePinInvalidatesNeighborsAndOrphansButPreservesOtherFrame() throws {
        let store = try temporaryStore()
        var initial = session()
        initial.annotations += [pin(3, frame: nil), pin(4, frame: "missing")]
        try store.createSession(initial)
        let before = try XCTUnwrap(store.getSession(id: "s"))
        let added = try store.addAnnotation(pin(5, frame: "a", secure: true), toSession: "s")
        assertNoCrop(added)
        let after = try XCTUnwrap(store.getSession(id: "s"))
        XCTAssertNil(after.rawFreezeImagePath)
        XCTAssertNil(after.compositeImagePath)
        assertNoFrameImages(try XCTUnwrap(after.frames?.first))
        XCTAssertEqual(after.frames?.last, before.frames?.last)
        XCTAssertEqual(after.annotations[1], before.annotations[1])
        XCTAssertTrue(after.imageRedactions(for: "b").bounds.isEmpty)
        for pin in after.annotations where pin.frameId != "b" {
            assertNoCrop(pin)
            XCTAssertEqual(after.imageRedactions(for: pin.frameId).bounds, [field])
        }
    }

    func testUnknownSecureFrameProtectsEveryCandidateEvenWhenPinIsExcluded() throws {
        for frame in [nil, "missing"] as [String?] {
            var current = session()
            current.annotations.append(pin(3, frame: frame, secure: true))
            let selected = SessionSyncPolicy.exportSelection(from: current, ids: ["p1", "p2"])
            XCTAssertEqual(selected.annotations.map(\.id), ["p1", "p2"])
            for pin in selected.annotations { assertNoCrop(pin) }
            let frames = try XCTUnwrap(selected.frames)
            XCTAssertEqual(frames.count, 2)
            for frame in frames {
                assertNoFrameImages(frame)
                XCTAssertEqual(selected.imageRedactions(for: frame.id).bounds, [field])
            }
        }
    }

    func testFilteringToAnOrphanPreservesMasksOfDismissedFramePins() throws {
        var current = session()
        current.annotations = [pin(1, frame: "missing"), pin(2, frame: "a", secure: true)]
        current.annotations[1].status = .dismissed
        let selected = SessionSyncPolicy.exportSelection(from: current, ids: ["p1", "p2"])
        XCTAssertEqual(selected.annotations.map(\.id), ["p1"])
        assertNoCrop(try XCTUnwrap(selected.annotations.first))
        XCTAssertEqual(selected.imageRedactions(for: "missing").bounds, [field])
        XCTAssertEqual(selected.imageRedactions(for: nil).bounds, [field])
    }

    func testNearbySecureFieldWithUnknownCaptureFrameProtectsEveryCandidate() throws {
        var current = session()
        // AX warm-up found a field in the padding. No pin targets the field itself.
        let orphan = pin(3, frame: "missing")
        current.annotations.append(orphan)
        current.prepareImagePrivacy(additionalBounds: [field], frameID: orphan.frameId)
        let selected = SessionSyncPolicy.exportSelection(from: current, ids: ["p1", "p2"])
        for pin in selected.annotations { assertNoCrop(pin) }
        let frames = try XCTUnwrap(selected.frames)
        XCTAssertEqual(frames.count, 2)
        for frame in frames {
            XCTAssertEqual(selected.imageRedactions(for: frame.id).bounds, [field])
            assertNoFrameImages(frame)
        }
    }

    func testStampedFilesSurviveReloadOnlyForTheSameBoundsOriginAndScale() throws {
        let store = try temporaryStore()
        var current = session()
        let other = RectF(x: -148, y: 136, width: 14, height: 20)
        current.prepareImagePrivacy(additionalBounds: [other, field, field], frameID: "a")
        let masks = current.imageRedactions(for: "a")
        XCTAssertEqual(masks.bounds, [field, other])
        XCTAssertNotEqual(masks.filename("crop.png"), "crop.png")
        XCTAssertEqual(current.imageRedactions(for: "b").filename("crop.png"), "crop.png")
        current.annotations[0].cropImagePath = masks.filename("crop.png")
        current.annotations[0].clipId = 501
        current.rawFreezeImagePath = masks.filename("raw.png")
        current.compositeImagePath = masks.filename("composite.png")
        current.frames?[0].rawImagePath = current.rawFreezeImagePath
        current.frames?[0].compositeImagePath = current.compositeImagePath
        current.frames?[0].compositeClipId = 502
        current.frames?[0].compositeFingerprint = "new"
        try store.createSession(current)

        var reloaded = try XCTUnwrap(store.getSession(id: "s"))
        reloaded.prepareImagePrivacy(additionalBounds: [field, other], frameID: "a")
        XCTAssertEqual(reloaded.annotations[0].cropImagePath, masks.filename("crop.png"))
        XCTAssertEqual(reloaded.annotations[0].clipId, 501)
        XCTAssertEqual(reloaded.compositeImagePath, masks.filename("composite.png"))
        XCTAssertEqual(reloaded.rawFreezeImagePath, masks.filename("raw.png"))
        XCTAssertEqual(reloaded.frames?.first?.compositeClipId, 502)
        XCTAssertEqual(reloaded.frames?.first?.compositeFingerprint, "new")

        var moved = reloaded
        moved.frames?[0].imageOriginPoints.x += 0.01
        var scaled = reloaded
        scaled.frames?[0].displayScale = 1.5
        var expanded = reloaded
        var fractional = field
        fractional.width += 0.01
        var shifted = session()
        shifted.prepareImagePrivacy(additionalBounds: [other, fractional], frameID: "a")
        XCTAssertNotEqual(shifted.imageRedactions(for: "a").filename("crop.png"), masks.filename("crop.png"))
        expanded.prepareImagePrivacy(additionalBounds: [fractional], frameID: "a")
        for var changed in [moved, scaled, expanded] {
            changed.prepareImagePrivacy()
            assertNoCrop(changed.annotations[0])
            assertNoFrameImages(try XCTUnwrap(changed.frames?.first))
            XCTAssertNil(changed.rawFreezeImagePath)
            XCTAssertNil(changed.compositeImagePath)
        }
    }

    func testStaleUpsertAndLocalSyncCannotRestoreUnsafePathsAfterSecurePinDeletion() throws {
        let store = try temporaryStore()
        let stale = try store.createSession(session())
        try store.addAnnotation(pin(3, frame: "a", secure: true), toSession: "s")
        try store.deleteAnnotation(id: "p3")
        let stored = try XCTUnwrap(store.getSession(id: "s"))
        let merged = SessionSyncPolicy.mergeStoreSession(stored, into: stale, preserveUnsavedLocalAnnotations: true)
        let updated = try store.upsertSession(stale)
        let reloaded = try XCTUnwrap(store.getSession(id: "s"))
        for result in [stored, merged, updated, reloaded] {
            XCTAssertEqual(result.imageRedactions(for: "a").bounds, [field])
            XCTAssertNil(result.compositeImagePath)
            XCTAssertNil(result.rawFreezeImagePath)
            assertNoFrameImages(try XCTUnwrap(result.frames?.first))
            assertNoCrop(result.annotations[0])
            XCTAssertEqual(result.annotations[1].cropImagePath, "crop-2.png")
        }
    }

    func testUndoRechecksCropsCreatedBeforeALateSecureFieldWasKnown() throws {
        var current = session()
        let removed = current.removePins(ids: ["p1"], keepingFrame: "a")
        current.annotations.append(pin(3, frame: "a", secure: true))
        current.prepareImagePrivacy()
        let restored = current.restorePins(removed)
        assertNoCrop(try XCTUnwrap(restored.first))
        assertNoCrop(try XCTUnwrap(current.annotations.first { $0.id == "p1" }))
    }

    func testStaleClipAloneCannotAttachToANewerMaskedPath() throws {
        let store = try temporaryStore()
        var stale = try store.createSession(session())
        stale.annotations[0].cropImagePath = nil
        XCTAssertEqual(stale.annotations[0].clipId, 101)
        let learned = try store.updateAnnotation(id: "p1") { pin in
            pin.targets = [TargetElementMeta(role: "AXSecureTextField", screenRect: field)]
        }
        assertNoCrop(learned)
        let current = try XCTUnwrap(store.getSession(id: "s"))
        let safePath = current.imageRedactions(for: "a").filename("crop.png")
        try store.updateAnnotation(id: "p1") { pin in
            pin.cropImagePath = safePath
            pin.clipId = 501
        }
        let merged = try store.upsertSession(stale)
        XCTAssertEqual(merged.annotations[0].cropImagePath, safePath)
        XCTAssertEqual(merged.annotations[0].clipId, 501)
    }

    func testLateSecureMetadataSurvivesAnAgentReplyDuringEnrichment() throws {
        let store = try temporaryStore()
        var enriched = try store.createSession(session())
        try store.replyToAnnotation(id: "p1", author: "agent", body: "Updated")
        enriched.annotations[0].targets = [TargetElementMeta(role: "AXSecureTextField", screenRect: field)]
        let stored = try XCTUnwrap(store.getSession(id: "s"))
        let synced = SessionSyncPolicy.mergeStoreSession(stored, into: enriched, preserveUnsavedLocalAnnotations: false)
        let committed = try store.upsertSession(enriched)
        let reloaded = try XCTUnwrap(store.getSession(id: "s"))
        for merged in [synced, committed, reloaded] {
            XCTAssertEqual(merged.annotations[0].thread.last?.body, "Updated")
            XCTAssertEqual(merged.imageRedactions(for: "a").bounds, [field])
            assertNoCrop(merged.annotations[0])
            assertNoFrameImages(try XCTUnwrap(merged.frames?.first))
        }
    }

    func testNewMaskedPathCannotInheritAnUnmaskedClipDuringConcurrentReply() throws {
        let store = try temporaryStore()
        var enriched = try store.createSession(session())
        try store.replyToAnnotation(id: "p1", author: "agent", body: "Updated")
        enriched.prepareImagePrivacy(additionalBounds: [field], frameID: "a")
        let masked = enriched.imageRedactions(for: "a").filename("crop.png")
        enriched.annotations[0].cropImagePath = masked
        XCTAssertNil(enriched.annotations[0].clipId)
        let merged = try store.upsertSession(enriched)
        XCTAssertEqual(merged.annotations[0].cropImagePath, masked)
        XCTAssertNil(merged.annotations[0].clipId)
    }

    func testLocalCompositeClipCannotAttachToADifferentStoredImage() throws {
        let local = session()
        var stored = local
        stored.prepareImagePrivacy(additionalBounds: [field], frameID: "a")
        let masked = stored.imageRedactions(for: "a").filename("composite.png")
        stored.frames?[0].compositeImagePath = masked
        let merged = SessionSyncPolicy.mergeStoreSession(stored, into: local, preserveUnsavedLocalAnnotations: true)
        let frame = try XCTUnwrap(merged.frames?.first)
        XCTAssertEqual(frame.compositeImagePath, masked)
        XCTAssertNil(frame.compositeClipId)
        XCTAssertNil(frame.compositeFingerprint)
    }
}
