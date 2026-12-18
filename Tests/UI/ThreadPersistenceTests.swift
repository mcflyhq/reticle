import AppKit
import ReticleCore
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

/// Keep every interaction in the same MainActor turn until the point under test.
/// The first save needs MainActor to finish, so the second pin cannot be on disk.
final class ThreadPersistenceTests: XCTestCase {
    @MainActor
    private func fixture() throws -> (OffscreenSession, AnnotationDraft) {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let draft = AnnotationDraft(
            kind: .region, bounds: RectF(x: 110, y: 120, width: 60, height: 40),
            targets: [], surface: try XCTUnwrap(host.coordinator.session?.surface)
        )
        return (host, draft)
    }

    @MainActor
    func testImmediateEditReplyAndResolutionReachReviewAfterEscape() async throws {
        let (host, draft) = try fixture()
        let overlay = host.coordinator
        overlay.saveNewAnnotation(from: draft, comment: "First")
        overlay.saveNewAnnotation(from: draft, comment: "Second")
        let id = try XCTUnwrap(overlay.session?.annotations.last?.id)
        overlay.updateAnnotationComment(id: id, comment: " Updated ")
        overlay.sendThreadReply(annotationID: id, body: " First reply ")
        overlay.sendThreadReply(annotationID: id, body: "Another reply")
        overlay.resolveAnnotation(id: id)
        let local = try XCTUnwrap(overlay.session?.annotations.last)
        XCTAssertEqual(local.comment, "Updated")
        XCTAssertEqual(local.thread.map(\.body), ["First reply", "Another reply", "Resolved in overlay"])
        XCTAssertEqual(local.status, .resolved)
        overlay.dismissOverlay()
        await overlay.flushPendingPersistence()
        let snapshot = try await overlay.store.readSnapshotForReview()
        let saved = try XCTUnwrap(snapshot.sessions.first?.annotations.last)
        XCTAssertEqual(saved.id, id)
        XCTAssertEqual(saved.comment, "Updated")
        XCTAssertEqual(saved.thread, local.thread)
        XCTAssertEqual(saved.status, .resolved)
        XCTAssertEqual(saved.resolutionSummary, "Resolved in overlay")
        XCTAssertEqual(snapshot.lastEventSeq, 6)
        XCTAssertEqual(overlay.unsavedPinCount, 0)
    }

    @MainActor
    func testDismissThenRemoveAndUndoStayOrdered() async throws {
        let (host, draft) = try fixture()
        let overlay = host.coordinator
        overlay.saveNewAnnotation(from: draft, comment: "First")
        overlay.saveNewAnnotation(from: draft, comment: "Second")
        let id = try XCTUnwrap(overlay.session?.annotations.last?.id)
        overlay.dismissAnnotation(id: id)
        XCTAssertEqual(overlay.copyablePinCount, 1)
        overlay.deleteAnnotation(id: id)
        overlay.undoRemoval()
        overlay.dismissOverlay()
        await overlay.flushPendingPersistence()
        let saved = try XCTUnwrap(overlay.store.getSession(id: "offline")?.annotations.last)
        XCTAssertEqual(saved.id, id)
        XCTAssertEqual(saved.status, .dismissed)
        XCTAssertEqual(saved.dismissalReason, "Dismissed by user")
        XCTAssertEqual(saved.thread.map(\.body), ["Dismissed: Dismissed by user"])
    }

    @MainActor
    func testFailedCreationAndQueuedEditsRecoverTogether() async throws {
        let (host, draft) = try fixture()
        let overlay = host.coordinator
        let path = overlay.store.storeFilePath
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        overlay.saveNewAnnotation(from: draft, comment: "Original")
        let id = try XCTUnwrap(overlay.session?.annotations.last?.id)
        overlay.updateAnnotationComment(id: id, comment: "Revised")
        overlay.sendThreadReply(annotationID: id, body: "Also this")
        overlay.dismissOverlay()
        let canQuit = await overlay.prepareToQuit()
        XCTAssertFalse(canQuit)
        XCTAssertEqual(overlay.unsavedPinCount, 1)
        XCTAssertEqual(overlay.unsavedNotes, "Revised\n\nAlso this")
        try FileManager.default.removeItem(atPath: path)
        overlay.retryUnsavedPins()
        overlay.retryUnsavedPins()
        await overlay.flushPendingPersistence()
        XCTAssertEqual(overlay.unsavedPinCount, 0)
        let saved = try XCTUnwrap(overlay.store.getSession(id: "offline"))
        XCTAssertEqual(saved.annotations.map(\.comment), ["Revised"])
        XCTAssertEqual(saved.annotations.first?.thread.map(\.body), ["Also this"])
        XCTAssertEqual(try overlay.store.currentEventSeq(), 1)
    }

    @MainActor
    private func blockExistingStore(_ overlay: OverlayCoordinator) throws -> () throws -> Void {
        let path = overlay.store.storeFilePath, backup = path + ".backup"
        let fm = FileManager.default
        try fm.moveItem(atPath: path, toPath: backup)
        try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
        return {
            try fm.removeItem(atPath: path)
            try fm.moveItem(atPath: backup, toPath: path)
        }
    }

    @MainActor
    func testRetryPreservesConcurrentAgentQuestionAndOnlyCommitsTheLatestEditOnce() async throws {
        let (host, draft) = try fixture()
        let overlay = host.coordinator
        overlay.saveNewAnnotation(from: draft, comment: "Original")
        await overlay.flushPendingPersistence()
        let id = try XCTUnwrap(overlay.session?.annotations.first?.id)
        let unblock = try blockExistingStore(overlay)
        overlay.updateAnnotationComment(id: id, comment: "Revised")
        overlay.sendThreadReply(annotationID: id, body: "My reply")
        await overlay.flushPendingPersistence()
        XCTAssertEqual(overlay.statusBannerTone, .danger)
        XCTAssertEqual(overlay.unsavedPinCount, 1)
        XCTAssertTrue(overlay.copyUnsavedNotes())
        XCTAssertEqual(host.pasteboard.string(forType: .string), "Revised\n\nMy reply")
        try unblock()
        let other = AnnotationStore(homeDir: overlay.store.homeDir)
        try other.replyToAnnotation(id: id, author: "agent", body: "Which?", needsClarification: true)
        overlay.updateAnnotationComment(id: id, comment: "Final")
        overlay.retryUnsavedPins()
        overlay.retryUnsavedPins()
        await overlay.flushPendingPersistence()
        let stored = try XCTUnwrap(other.getSession(id: "offline")?.annotations.first)
        XCTAssertEqual(stored.comment, "Final")
        XCTAssertEqual(stored.thread.map(\.body), ["Which?", "My reply"])
        XCTAssertEqual(stored.status, .acknowledged)
        XCTAssertEqual(overlay.session?.annotations.first, stored)
        XCTAssertEqual(overlay.unsavedPinCount, 0)
        XCTAssertEqual(try other.currentEventSeq(), 3)
        XCTAssertNotEqual(overlay.statusBannerTone, .danger)
    }

    @MainActor
    func testRemoveAndUndoOfUnsavedEditRetainsRetryUntilDiscarded() async throws {
        let (host, draft) = try fixture()
        let overlay = host.coordinator
        overlay.saveNewAnnotation(from: draft, comment: "Original")
        await overlay.flushPendingPersistence()
        let id = try XCTUnwrap(overlay.session?.annotations.first?.id)
        let unblock = try blockExistingStore(overlay)
        overlay.updateAnnotationComment(id: id, comment: "Recover this")
        await overlay.flushPendingPersistence()
        try unblock()
        overlay.deleteAnnotation(id: id)
        await overlay.flushPendingPersistence()
        XCTAssertEqual(overlay.unsavedPinCount, 0)
        XCTAssertEqual(try overlay.store.getSession(id: "offline")?.annotations.count, 0)
        overlay.undoRemoval()
        await overlay.flushPendingPersistence()
        XCTAssertEqual(overlay.unsavedNotes, "Recover this")
        XCTAssertEqual(overlay.session?.annotations.first?.comment, "Recover this")
        overlay.clearAnnotations()
        overlay.retryUnsavedPins()
        overlay.dismissOverlay()
        let mayQuit = await overlay.prepareToQuit()
        XCTAssertTrue(mayQuit)
        XCTAssertEqual(try overlay.store.getSession(id: "offline")?.annotations.count, 0)
    }

    @MainActor
    func testDeletedPinNeverResurrectsOrSilentlyCopiesStaleFeedback() async throws {
        let (host, draft) = try fixture()
        let overlay = host.coordinator
        overlay.saveNewAnnotation(from: draft, comment: "Other")
        overlay.saveNewAnnotation(from: draft, comment: "Original")
        await overlay.flushPendingPersistence()
        let id = try XCTUnwrap(overlay.session?.annotations.last?.id)
        try overlay.store.deleteAnnotation(id: id)
        overlay.sendThreadReply(annotationID: id, body: "Keep this text")
        overlay.dismissOverlay()
        let copy = await overlay.copyLastPromptWhenInactive().value
        XCTAssertEqual(copy, .unsaved)
        XCTAssertNil(host.pasteboard.string(forType: .string))
        let mayQuit = await overlay.prepareToQuit()
        XCTAssertFalse(mayQuit)
        XCTAssertEqual(overlay.unsavedNotes, "Keep this text")
        XCTAssertEqual(try overlay.store.getSession(id: "offline")?.annotations.map(\.comment), ["Other"])
    }

    @MainActor
    func testWriterContentionDoesNotBlockTheEditor() async throws {
        let (host, draft) = try fixture()
        let overlay = host.coordinator
        overlay.saveNewAnnotation(from: draft, comment: "Original")
        await overlay.flushPendingPersistence()
        let id = try XCTUnwrap(overlay.session?.annotations.first?.id)
        let fd = Darwin.open(overlay.store.lockFilePath, O_RDWR)
        guard fd >= 0 else { return XCTFail("Couldn’t open the test store lock") }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        // A synchronous writer should fail this test instead of hanging it.
        let release = Task.detached {
            defer { Darwin.close(fd) }
            do { try await Task.sleep(for: .seconds(2)) } catch { return false }
            return true
        }
        defer { release.cancel() }
        let start = ContinuousClock.now
        overlay.updateAnnotationComment(id: id, comment: "Revised")
        overlay.sendThreadReply(annotationID: id, body: "Answer")
        let elapsed = start.duration(to: .now)
        release.cancel()
        let timedOut = await release.value
        XCTAssertFalse(timedOut, "Editor waited on the store lock for \(elapsed)")
        await overlay.flushPendingPersistence()
        let saved = try XCTUnwrap(overlay.store.getSession(id: "offline")?.annotations.first)
        XCTAssertEqual(saved.comment, "Revised")
        XCTAssertEqual(saved.thread.map(\.body), ["Answer"])
    }
}
