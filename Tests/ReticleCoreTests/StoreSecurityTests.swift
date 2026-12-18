import CoreGraphics
import Darwin
import Foundation
import XCTest
@testable import ReticleCore

final class StoreSecurityTests: XCTestCase {
    private var tempRoot: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = NSTemporaryDirectory()
        tempRoot = (base as NSString).appendingPathComponent("reticle-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(atPath: tempRoot)
        }
        try super.tearDownWithError()
    }

    private func makeTestPNGData(width: Int = 32, height: Int = 32, r: CGFloat = 0.3, g: CGFloat = 0.75, b: CGFloat = 0.6) -> Data {
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = ctx.makeImage()!
        return ImageRenderer.encodePNG(img)!
    }

    private func makeSampleSurface(kind: SurfaceKind = .nativeMacOS) -> TargetSurfaceContext {
        TargetSurfaceContext(
            surfaceKind: kind,
            appName: "MockApp",
            bundleIdentifier: "dev.reticle.MockApp",
            pid: 1234,
            windowTitle: "Main Window",
            windowID: 42,
            windowBounds: RectF(x: 100, y: 100, width: 800, height: 600),
            displayScale: 2.0
        )
    }

    private func makePinSession() -> AnnotationSession {
        let frames = (1...2).map { number in
            CaptureFrame(
                id: "f\(number)", rawImagePath: "raw-\(number).png",
                compositeImagePath: "marks-\(number).png", compositeClipId: number + 10,
                compositeFingerprint: "old-\(number)", capturedAt: Date(timeIntervalSince1970: TimeInterval(number))
            )
        }
        let annotations = (1...3).map { number in
            Annotation(
                id: "p\(number)", pinNumber: number, sessionId: "test", kind: .region,
                comment: "Note \(number)", bounds: RectF(x: 110, y: 105, width: 130, height: 44),
                cropImagePath: "crop-\(number).png", clipId: number, frameId: number == 1 ? "f1" : "f2"
            )
        }
        return AnnotationSession(
            id: "test", title: "Two frames", surface: makeSampleSurface(),
            compositeImagePath: "original.png", rawFreezeImagePath: "raw-1.png",
            frames: frames, annotations: annotations
        )
    }

    func testUndoRestoresOnlyAffectedFramesAndKeepsOtherReplies() throws {
        var session = makePinSession()
        let removed = session.removePins(ids: ["p1"], keepingFrame: "f2")
        XCTAssertEqual(session.frames?.map(\.id), ["f2"])
        XCTAssertEqual(session.rawFreezeImagePath, "raw-2.png")
        XCTAssertEqual(session.frames?.first?.compositeFingerprint, "old-2")
        XCTAssertNil(session.compositeImagePath)
        session.annotations[0].thread.append(ThreadMessage(author: "agent", body: "Which size?"))
        XCTAssertEqual(session.restorePins(removed).map(\.id), ["p1"])
        XCTAssertEqual(session.annotations.map(\.pinNumber), [1, 2, 3])
        XCTAssertEqual(session.annotations[1].thread.first?.body, "Which size?")
        XCTAssertEqual(session.frames?.map(\.id), ["f1", "f2"])
        XCTAssertNil(session.frames?.first?.compositeClipId)
        XCTAssertNil(session.frames?.first?.compositeImagePath)
        XCTAssertNil(session.frames?.first?.compositeFingerprint)
        XCTAssertEqual(session.frames?.last?.compositeImagePath, "marks-2.png")
        XCTAssertTrue(session.restorePins(removed).isEmpty)
        XCTAssertEqual(session.annotations.count, 3)
    }

    func testClearUndoWithNumberCollisionAndForeignSession() {
        var session = makePinSession()
        var newNote = session.annotations[0]
        newNote.id = "p4"
        let removed = session.removePins(ids: ["p1", "p2", "p3"], keepingFrame: "f1")
        XCTAssertEqual(session.frames?.map(\.id), ["f1"])
        XCTAssertTrue(session.annotations.isEmpty)
        var foreign = session
        foreign.id = "elsewhere"
        XCTAssertTrue(foreign.restorePins(removed).isEmpty)
        session.annotations = [newNote]
        let restored = session.restorePins(removed)
        XCTAssertEqual(session.annotations.map(\.pinNumber), [1, 2, 3, 4])
        XCTAssertEqual(session.annotations.first?.id, "p4")
        XCTAssertEqual(restored.first?.id, "p1")
        XCTAssertNil(restored.first?.cropImagePath)
        XCTAssertNil(restored.first?.clipId)
        XCTAssertEqual(restored.last?.clipId, 3)
    }

    func testLegacyFrameReferencesSurviveClearUndo() {
        var session = makePinSession()
        session.annotations = [session.annotations[0]]
        session.annotations[0].frameId = nil
        let removed = session.removePins(ids: ["p1"], keepingFrame: nil)
        XCTAssertNil(session.frames)
        XCTAssertNil(session.rawFreezeImagePath)
        session.restorePins(removed)
        XCTAssertEqual(session.frames?.map(\.id), ["f1", "f2"])
        XCTAssertNotNil(session.rawFreezeImagePath)
        XCTAssertTrue(session.frames?.allSatisfy { $0.compositeImagePath == nil } == true)
    }

    func testCopySelectionExcludesDismissedPinsAndTheirRenderedNumbers() {
        var current = makePinSession()
        current.annotations[2].status = .dismissed
        let selection = SessionSyncPolicy.exportSelection(from: current, ids: ["p2", "p3"])
        XCTAssertEqual(selection.annotations.map(\.id), ["p2"])
        XCTAssertEqual(selection.frames?.map(\.id), ["f2"])
        XCTAssertNil(selection.compositeImagePath)
        XCTAssertNil(selection.frames?.first?.compositeImagePath)
        XCTAssertNil(selection.frames?.first?.compositeFingerprint)
        XCTAssertEqual(current.annotations.count, 3)
        XCTAssertEqual(current.frames?.last?.compositeClipId, 12)
    }

    func testClearAfterCopyProtectsRepliesEditsAndConcurrentAdditions() {
        let original = makePinSession()
        var changed = original
        changed.annotations[0].thread.append(ThreadMessage(author: "agent", body: "Please check"))
        changed.annotations[1].comment = "An updated note"
        changed.annotations[2].clipId = 123
        var addition = changed.annotations[1]
        addition.id = "p4"
        addition.pinNumber = 4
        changed.annotations.append(addition)
        let safe = SessionSyncPolicy.unchangedPinIDs(from: original, in: changed)
        XCTAssertEqual(safe, ["p3"])
        _ = changed.removePins(ids: safe, keepingFrame: "f2")
        XCTAssertEqual(changed.annotations.map(\.id), ["p1", "p2", "p4"])
        changed.id = "different"
        XCTAssertTrue(SessionSyncPolicy.unchangedPinIDs(from: original, in: changed).isEmpty)
    }

    func testUndoPublishesRestoredPinWithoutRollingBackNewerAgentWork() throws {
        let store = AnnotationStore(homeDir: tempRoot + "/undo")
        let start = try store.createSession(makePinSession())
        var removal: RemovedPins?
        _ = try store.updateSession(id: start.id) {
            removal = $0.removePins(ids: ["p1", "p2"], keepingFrame: "f2")
        }
        let removed = try XCTUnwrap(removal)
        let reply = try store.replyToAnnotation(id: "p3", author: "agent", body: "Kept this one")
        let beforeUndo = try store.currentEventSeq()
        let updated = try store.updateSession(id: start.id) { $0.restorePins(removed) }
        XCTAssertGreaterThan(try store.currentEventSeq(), beforeUndo)
        XCTAssertGreaterThan(try XCTUnwrap(updated.annotations.first?.eventSeq), beforeUndo)
        XCTAssertEqual(updated.annotations.last?.eventSeq, reply.eventSeq)
        XCTAssertEqual(updated.annotations.last?.thread.last?.body, "Kept this one")
    }

    func testDirectoryAndFilePermissions() throws {
        let home = (tempRoot as NSString).appendingPathComponent("home")
        let store = AnnotationStore(homeDir: home)

        let session = AnnotationSession(
            id: "ses_perms",
            title: "MockApp",
            surface: makeSampleSurface()
        )
        try store.createSession(session)

        let pngData = makeTestPNGData()
        let exportPath = try store.saveExportImage(pngData, filename: "crop-1.png")

        XCTAssertEqual(try SecurityFS.permissions(of: home), 0o700)
        XCTAssertEqual(try SecurityFS.permissions(of: store.exportsDir), 0o700)
        XCTAssertEqual(try SecurityFS.permissions(of: store.storeFilePath), 0o600)
        XCTAssertEqual(try SecurityFS.permissions(of: store.lockFilePath), 0o600)
        XCTAssertEqual(try SecurityFS.permissions(of: exportPath), 0o600)
    }

    func testSymlinkRejectionOnSecureDirsAndFiles() throws {
        let realTarget = (tempRoot as NSString).appendingPathComponent("real-dir")
        try FileManager.default.createDirectory(atPath: realTarget, withIntermediateDirectories: true)

        let symlinkDir = (tempRoot as NSString).appendingPathComponent("symlink-home")
        try FileManager.default.createSymbolicLink(atPath: symlinkDir, withDestinationPath: realTarget)

        XCTAssertThrowsError(try SecurityFS.ensureSecureDir(symlinkDir)) { error in
            guard case SecurityFSError.symlinkRejected = error else {
                XCTFail("Expected symlinkRejected, got \(error)")
                return
            }
        }

        // Also test symlinked store.json rejection
        let home = (tempRoot as NSString).appendingPathComponent("real-home")
        let store = AnnotationStore(homeDir: home)
        try SecurityFS.ensureSecureDir(home)
        let decoyFile = (tempRoot as NSString).appendingPathComponent("decoy.json")
        try Data("{}".utf8).write(to: URL(fileURLWithPath: decoyFile))
        try FileManager.default.createSymbolicLink(atPath: store.storeFilePath, withDestinationPath: decoyFile)

        XCTAssertThrowsError(try store.readSnapshot()) { error in
            guard case SecurityFSError.symlinkRejected = error else {
                XCTFail("Expected symlinkRejected on store.json, got \(error)")
                return
            }
        }
    }

    func testTmpAndPrivateTmpRootConfinement() throws {
        let unique = "reticle-confine-\(UUID().uuidString)"
        let tmpRoot = "/tmp/\(unique)"
        let privateTmpRoot = "/private/tmp/\(unique)"
        defer { try? FileManager.default.removeItem(atPath: tmpRoot) }

        try SecurityFS.ensureSecureDir(tmpRoot)
        let validFile = (tmpRoot as NSString).appendingPathComponent("shot.png")
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: validFile))

        XCTAssertTrue(SecurityFS.isConfined(path: validFile, toRoots: [tmpRoot]))
        XCTAssertTrue(SecurityFS.isConfined(path: validFile, toRoots: [privateTmpRoot]))
        XCTAssertTrue(SecurityFS.isConfined(path: (privateTmpRoot as NSString).appendingPathComponent("shot.png"), toRoots: [tmpRoot]))

        // Prefix collision must fail
        XCTAssertFalse(SecurityFS.isConfined(path: "\(tmpRoot)-evil/shot.png", toRoots: [tmpRoot]))
        // Parent traversal must fail
        XCTAssertFalse(SecurityFS.isConfined(path: "\(tmpRoot)/../etc/passwd", toRoots: [tmpRoot]))

        // Symlink inside root escaping outside must fail
        let escapeLink = (tmpRoot as NSString).appendingPathComponent("escape.png")
        try FileManager.default.createSymbolicLink(atPath: escapeLink, withDestinationPath: "/etc/hosts")
        XCTAssertFalse(SecurityFS.isConfined(path: escapeLink, toRoots: [tmpRoot]))

        // Dangling symlink inside root must also fail
        let danglingLink = (tmpRoot as NSString).appendingPathComponent("dangling.png")
        try FileManager.default.createSymbolicLink(atPath: danglingLink, withDestinationPath: "/nonexistent/outside/secret")
        XCTAssertFalse(SecurityFS.isConfined(path: danglingLink, toRoots: [tmpRoot]))
    }

    func testReviewRejectsSymlinkedFolderAndFileWithoutChangingTheirTargets() async throws {
        let base = URL(fileURLWithPath: tempRoot)
        let external = base.appendingPathComponent("external")
        let contents = try ReticleJSON.makeEncoder().encode(StoreSnapshot(lastEventSeq: 42))
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        let source = external.appendingPathComponent("store.json")
        try contents.write(to: source)
        let home = base.appendingPathComponent("preview")
        let preview = AnnotationStore(homeDir: home.path, environment: [:])
        try FileManager.default.createSymbolicLink(at: home, withDestinationURL: external)
        do {
            _ = try await preview.readSnapshotForReview()
            XCTFail("Review followed a symlinked home")
        } catch is SecurityFSError {}
        try FileManager.default.removeItem(at: home)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("store.json"), withDestinationURL: source)
        do {
            _ = try await preview.readSnapshotForReview()
            XCTFail("Review followed a symlinked store")
        } catch is SecurityFSError {}
        XCTAssertEqual(try Data(contentsOf: source), contents)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["store.json"])
    }

    func testReviewReturnsTheCurrentSnapshotWithoutTakingTheWriteLock() async throws {
        let store = AnnotationStore(homeDir: tempRoot, environment: [:])
        let original = try store.createSession(.init(id: "r", title: "Before", surface: makeSampleSurface()))
        let first = try await store.readSnapshotForReview()
        XCTAssertEqual(first.sessions.first?.title, original.title)
        var next = first
        next.sessions[0].title = "Latest"
        next.lastEventSeq += 1
        try SecurityFS.atomicWrite(try ReticleJSON.makeEncoder().encode(next), to: store.storeFilePath, mode: 0o600)
        let fd = Darwin.open(store.lockFilePath, O_RDWR)
        guard fd >= 0 else { return XCTFail("Couldn’t open the fixture lock") }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        // A regression that takes the lock should fail the test instead of hanging the suite.
        let release = Task.detached {
            defer { Darwin.close(fd) }
            do {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return true
            } catch {
                return false
            }
        }
        defer { release.cancel() }
        let updated = try await store.readSnapshotForReview()
        release.cancel()
        let timedOut = await release.value
        XCTAssertFalse(timedOut, "Review waited for the writer lock")
        XCTAssertEqual(updated.sessions[0].title, "Latest")
        XCTAssertEqual(updated.lastEventSeq, first.lastEventSeq + 1)
    }

    func testConcurrentFlockWritesPreserveAllSessionsAndMonotonicSeq() async throws {
        let home = (tempRoot as NSString).appendingPathComponent("concurrent-home")
        let store = AnnotationStore(homeDir: home)

        let count = 20
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<count {
                group.addTask {
                    let s = AnnotationSession(
                        id: "ses_c_\(idx)",
                        title: "Session \(idx)",
                        surface: TargetSurfaceContext(surfaceKind: .nativeMacOS, appName: "App\(idx)")
                    )
                    try store.createSession(s)
                }
            }
            try await group.waitForAll()
        }

        let snapshot = try store.readSnapshot()
        XCTAssertEqual(snapshot.sessions.count, count)
        XCTAssertEqual(snapshot.lastEventSeq, UInt64(count))
    }

    func testCorruptStoreQuarantine() throws {
        let home = (tempRoot as NSString).appendingPathComponent("corrupt-home")
        let store = AnnotationStore(homeDir: home)
        try SecurityFS.ensureSecureDir(home)
        try SecurityFS.ensureSecureDir(store.exportsDir)

        let corruptData = Data("{ not valid json !!!".utf8)
        try SecurityFS.atomicWrite(corruptData, to: store.storeFilePath, mode: 0o600)

        let snapshot = try store.readSnapshot()
        XCTAssertTrue(snapshot.sessions.isEmpty)

        let items = try FileManager.default.contentsOfDirectory(atPath: home)
        let quarantined = items.filter { $0.hasPrefix("store.json.corrupt.") }
        XCTAssertEqual(quarantined.count, 1)

        let quarantinedPath = (home as NSString).appendingPathComponent(quarantined[0])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: quarantinedPath)), corruptData)
        XCTAssertEqual(try SecurityFS.permissions(of: quarantinedPath), 0o600)
    }

    func testOrphanedPNGPruningOnDeleteAndRetention() throws {
        let home = (tempRoot as NSString).appendingPathComponent("prune-home")
        let store = AnnotationStore(homeDir: home, retentionDays: 7)

        let keepCrop = try store.saveExportImage(makeTestPNGData(r: 0.1), filename: "keep.png")
        let delCrop = try store.saveExportImage(makeTestPNGData(r: 0.9), filename: "delete-me.png")
        let orphanCrop = try store.saveExportImage(makeTestPNGData(r: 0.5), filename: "orphan.png")
        let folder = URL(fileURLWithPath: store.exportsDir).appendingPathComponent("folder.png")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let notes = folder.appendingPathComponent("notes.txt")
        try Data("Keep".utf8).write(to: notes)

        let keepSession = AnnotationSession(
            id: "ses_keep",
            title: "Keep",
            surface: makeSampleSurface(),
            annotations: [
                Annotation(
                    id: "ann_keep",
                    pinNumber: 1,
                    sessionId: "ses_keep",
                    kind: .element,
                    comment: "Keep",
                    bounds: RectF(x: 10, y: 10, width: 20, height: 20),
                    cropImagePath: keepCrop
                ),
            ]
        )
        let deleteSession = AnnotationSession(
            id: "ses_del",
            title: "Delete",
            surface: makeSampleSurface(),
            annotations: [
                Annotation(
                    id: "ann_del",
                    pinNumber: 1,
                    sessionId: "ses_del",
                    kind: .element,
                    comment: "Del",
                    bounds: RectF(x: 10, y: 10, width: 20, height: 20),
                    cropImagePath: delCrop
                ),
            ]
        )
        try store.createSession(keepSession)
        try store.createSession(deleteSession)

        // Delete one session -> delCrop and orphanCrop should be pruned, keepCrop preserved.
        try store.deleteSession(id: "ses_del")
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepCrop))
        XCTAssertFalse(FileManager.default.fileExists(atPath: delCrop))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanCrop))
        XCTAssertTrue(FileManager.default.fileExists(atPath: notes.path))

        // Test retention pruning on expired session
        let expiredDate = Date().addingTimeInterval(-10 * 86400)
        var oldSession = AnnotationSession(
            id: "ses_old",
            title: "Old",
            surface: makeSampleSurface(),
            createdAt: expiredDate,
            updatedAt: expiredDate
        )
        let oldComposite = try store.saveExportImage(makeTestPNGData(b: 0.9), filename: "old-composite.png")
        oldSession.compositeImagePath = oldComposite
        // Write snapshot directly with expired timestamp so pruneExpiredAndOrphans can expire it.
        var snap = try store.readSnapshot()
        snap.sessions.append(oldSession)
        try SecurityFS.atomicWrite(ReticleJSON.makeEncoder().encode(snap), to: store.storeFilePath, mode: 0o600)

        let prunedCount = try store.pruneExpiredAndOrphans()
        XCTAssertGreaterThanOrEqual(prunedCount, 2)
        XCTAssertNil(try store.getSession(id: "ses_old"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldComposite))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepCrop))
    }

    func testSavedQuestionAnswerIsOneUserEventAndPreservesConcurrentChanges() async throws {
        let review = AnnotationStore(homeDir: tempRoot, environment: [:])
        let agent = AnnotationStore(homeDir: tempRoot, environment: [:])
        try review.createSession(makePinSession())
        let asked = try agent.replyToAnnotation(id: "p1", author: "agent", body: "Which size?", needsClarification: true)
        let question = try XCTUnwrap(asked.thread.last)
        let fingerprint: (Annotation) -> String = {
            CaptureFrame.makeCompositeFingerprint(annotations: [$0], markerColor: .blue,
                                                   windowBounds: nil, webAreaFrame: nil)
        }
        try agent.updateAnnotation(id: "p1") { $0.comment = "Set the height." }
        try agent.resolveAnnotation(id: "p2", summary: "Done.")
        let seq = try agent.currentEventSeq()
        let commit = try await review.answerQuestion(sessionID: "test", annotationID: "p1",
                                                     questionID: question.id, body: "  32 pt.\nKeep width. \n")
        XCTAssertEqual(commit.lastEventSeq, seq + 1)
        XCTAssertEqual(commit.annotation.eventSeq, commit.lastEventSeq)
        XCTAssertEqual(commit.annotation.comment, "Set the height.")
        XCTAssertEqual(commit.annotation.status, .acknowledged)
        XCTAssertNotEqual(fingerprint(asked), fingerprint(commit.annotation))
        XCTAssertEqual(commit.annotation.thread.map(\.author), ["agent", "user"])
        XCTAssertEqual(commit.annotation.thread.map(\.body), ["Which size?", "32 pt.\nKeep width."])
        XCTAssertEqual(commit.annotation.thread.map(\.needsClarification), [true, false])
        XCTAssertEqual(commit.session.annotations.first(where: { $0.id == "p2" })?.resolutionSummary, "Done.")
        let seen = try XCTUnwrap(agent.getAnnotation(id: "p1"))
        XCTAssertEqual(seen.annotation.thread.last?.id, commit.annotation.thread.last?.id)
        XCTAssertEqual(seen.annotation.eventSeq, seq + 1)
    }

    func testOnlyOneReviewerCanAnswerTheSameQuestion() async throws {
        let store = AnnotationStore(homeDir: tempRoot, environment: [:])
        try store.createSession(makePinSession())
        let ask = try store.replyToAnnotation(id: "p1", author: "agent", body: "Which size?", needsClarification: true)
        let id = try XCTUnwrap(ask.thread.last?.id)
        let before = try store.currentEventSeq()
        let root = store.homeDir
        let winners = try await withThrowingTaskGroup(of: String?.self) { group in
            for i in 0..<12 {
                group.addTask {
                    do {
                        let writer = AnnotationStore(homeDir: root, environment: [:])
                        let reply = try await writer.answerQuestion(sessionID: "test", annotationID: "p1",
                                                                    questionID: id, body: "Size \(i)")
                        return reply.annotation.thread.last?.id
                    } catch AnnotationStore.AnswerError.staleQuestion { return nil }
                }
            }
            var ids: [String] = []
            for try await result in group { if let result { ids.append(result) } }
            return ids
        }
        XCTAssertEqual(winners.count, 1)
        XCTAssertEqual(try store.currentEventSeq(), before + 1)
        let pin = try XCTUnwrap(store.getAnnotation(id: "p1")?.annotation)
        XCTAssertEqual(pin.thread.count, 2)
        XCTAssertEqual(pin.thread.last?.id, winners.first)
    }

    func testSavedReplyRejectsClosedReplacedOrAmbiguousQuestionsWithoutAnEvent() async throws {
        let store = AnnotationStore(homeDir: tempRoot, environment: [:])
        try store.createSession(makePinSession())
        let q = ThreadMessage(author: "agent", body: "How wide?", needsClarification: true)
        let second = ThreadMessage(author: "agent", body: "And how tall?", needsClarification: true)
        func reject(session: String = "test", answer: String = "42", error: AnnotationStore.AnswerError = .staleQuestion) async throws {
            let old = try Data(contentsOf: URL(fileURLWithPath: store.storeFilePath))
            do {
                _ = try await store.answerQuestion(sessionID: session, annotationID: "p1", questionID: q.id, body: answer)
                XCTFail("Committed an unexpected answer")
            } catch let thrown as AnnotationStore.AnswerError {
                XCTAssertEqual(thrown, error)
            }
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: store.storeFilePath)), old)
        }
        try store.updateAnnotation(id: "p1") { $0.thread = [q] }
        try await reject(answer: " \t\n ", error: .emptyAnswer)
        try await reject(session: "other")
        try store.updateAnnotation(id: "p1") { $0.thread = [q, second] }
        try await reject()
        try store.updateAnnotation(id: "p1") { $0.thread = [q, q] }
        try await reject()
        try store.updateAnnotation(id: "p1") { $0.thread = [q]; $0.thread[0].author = "user" }
        try await reject()
        try store.updateAnnotation(id: "p1") { $0.thread = [q]; $0.thread[0].needsClarification = false }
        try await reject()
        for status in [AnnotationStatus.resolved, .dismissed] {
            try store.updateAnnotation(id: "p1") { $0.thread = [q]; $0.status = status }
            try await reject()
        }
        try store.deleteAnnotation(id: "p1")
        try await reject()
    }

    func testCancelledReviewerDoesNotWriteAnAnswerAfterTheLockIsReleased() async throws {
        let store = AnnotationStore(homeDir: tempRoot, environment: [:])
        try store.createSession(makePinSession())
        let question = try store.replyToAnnotation(id: "p1", author: "agent", body: "Size?", needsClarification: true)
        let q = try XCTUnwrap(question.thread.last?.id)
        let before = try store.currentEventSeq()
        let fd = Darwin.open(store.lockFilePath, O_RDWR)
        guard fd >= 0 else { return XCTFail("Couldn’t open the fixture lock") }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return XCTFail("Couldn’t lock fixture") }
        let answer = Task {
            try await store.answerQuestion(sessionID: "test", annotationID: "p1", questionID: q, body: "32 pt")
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        answer.cancel()
        do {
            _ = try await answer.value
            XCTFail("Unexpected reply from a cancelled waiter")
        } catch is CancellationError {}
        guard flock(fd, LOCK_UN) == 0 else { return XCTFail("Couldn’t unlock fixture") }
        XCTAssertEqual(try store.currentEventSeq(), before)
        XCTAssertEqual(try store.getAnnotation(id: "p1")?.annotation.thread.count, 1)
    }

    func testThreadLifecycleHelpers() throws {
        let home = (tempRoot as NSString).appendingPathComponent("thread-home")
        let store = AnnotationStore(homeDir: home)

        let session = AnnotationSession(id: "ses_1", title: "App", surface: makeSampleSurface())
        try store.createSession(session)

        let ann = Annotation(
            id: "ann_1",
            pinNumber: 0, // auto-assign 1
            sessionId: "ses_1",
            kind: .element,
            comment: "Button clips label",
            bounds: RectF(x: 10, y: 20, width: 100, height: 32)
        )
        let added = try store.addAnnotation(ann, toSession: "ses_1")
        XCTAssertEqual(added.pinNumber, 1)
        XCTAssertEqual(added.status, .pending)

        let replied = try store.replyToAnnotation(
            id: "ann_1",
            author: "agent",
            body: "Should the icon truncate or wrap?",
            needsClarification: true
        )
        XCTAssertEqual(replied.status, .acknowledged)
        XCTAssertEqual(replied.thread.count, 1)
        XCTAssertTrue(replied.thread[0].needsClarification)

        let resolved = try store.resolveAnnotation(id: "ann_1", summary: "Increased horizontal padding to 16px")
        XCTAssertEqual(resolved.status, .resolved)
        XCTAssertEqual(resolved.resolutionSummary, "Increased horizontal padding to 16px")
        XCTAssertEqual(resolved.thread.count, 2)

        let pending = try store.getAllPending(includeAcknowledged: true)
        XCTAssertTrue(pending.isEmpty)
    }

    func testClipCacheDedupTokenScalingAndTTL() throws {
        let clipDir = (tempRoot as NSString).appendingPathComponent("clips")
        let cache = ClipCache(cacheDir: clipDir, ttlSeconds: 3600)

        let srcPngPath = (tempRoot as NSString).appendingPathComponent("sample.png")
        try makeTestPNGData(width: 200, height: 100).write(to: URL(fileURLWithPath: srcPngPath))

        let first = try cache.registerFile(atPath: srcPngPath)
        XCTAssertEqual(first.id, 1)
        XCTAssertEqual(first.width, 200)
        XCTAssertEqual(first.height, 100)
        XCTAssertEqual(ClipCache.formattedOutput(for: first, mode: .token), "[reticle#1 200x100]")
        XCTAssertEqual(ClipCache.formattedOutput(for: first, mode: .path), "@\(first.path)")
        XCTAssertEqual(try SecurityFS.permissions(of: clipDir), 0o700)
        XCTAssertEqual(try SecurityFS.permissions(of: first.path), 0o600)
        XCTAssertEqual(try SecurityFS.permissions(of: cache.manifestPath), 0o600)

        // Dedup returns identical entry ID
        let dup = try cache.registerFile(atPath: srcPngPath, dedupe: true)
        XCTAssertEqual(dup.id, first.id)

        // No-dedupe + maxDim scaling
        let scaled = try cache.registerFile(atPath: srcPngPath, maxDim: 100, dedupe: false)
        XCTAssertEqual(scaled.id, 2)
        XCTAssertEqual(scaled.width, 100)
        XCTAssertEqual(scaled.height, 50)

        // Resolve by ID
        let resolved = try cache.resolve(id: 2)
        XCTAssertEqual(resolved?.path, scaled.path)

        // TTL pruning when `now` advances past 3600s
        let future = Date().addingTimeInterval(4000)
        let afterTTL = try cache.list(now: future)
        XCTAssertTrue(afterTTL.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: scaled.path))

        // Clear
        _ = try cache.registerFile(atPath: srcPngPath)
        XCTAssertEqual(try cache.list().count, 1)
        try cache.clear()
        XCTAssertTrue(try cache.list().isEmpty)

        // Empty pasteboard throws noImageOnPasteboard (exit code 2)
        let emptyPBName = "dev.reticle.test.\(UUID().uuidString)"
        let pb = NSPasteboard(name: NSPasteboard.Name(emptyPBName))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        XCTAssertThrowsError(try cache.saveFromPasteboard(pasteboardName: emptyPBName)) { error in
            guard let clipErr = error as? ClipCacheError else {
                XCTFail("Unexpected error \(error)")
                return
            }
            XCTAssertEqual(clipErr, .noImageOnPasteboard)
            XCTAssertEqual(clipErr.exitCode, 2)
        }
    }

    func testResolveReticleHomeRespectsCustomHomeEnv() throws {
        let resolved = SecurityFS.resolveReticleHome(environment: ["HOME": "/tmp/custom-home"])
        XCTAssertEqual(resolved, "/tmp/custom-home/Library/Application Support/Reticle Dev")

        let tildeExpanded = SecurityFS.resolveReticleHome(
            environment: ["HOME": "/tmp/custom-home", "RETICLE_HOME": "~/reticle-state"]
        )
        XCTAssertEqual(tildeExpanded, "/tmp/custom-home/reticle-state")

        let directHome = SecurityFS.resolveHomeDirectory(environment: ["HOME": "/tmp/custom-home/"])
        XCTAssertEqual(directHome, "/tmp/custom-home")
    }

    func testAnnotationSessionDecodesWithAndWithoutImageOriginPoints() throws {
        var session = AnnotationSession(
            id: "ses_origin",
            title: "Origin Test",
            surface: makeSampleSurface(),
            imageOriginPoints: PointF(x: 1920, y: 0)
        )
        let encodedWithOrigin = try ReticleJSON.makeEncoder().encode(session)
        let decodedWithOrigin = try ReticleJSON.makeDecoder().decode(AnnotationSession.self, from: encodedWithOrigin)
        XCTAssertEqual(decodedWithOrigin.imageOriginPoints, PointF(x: 1920, y: 0))
        XCTAssertEqual(decodedWithOrigin.imageOriginPoints?.cgPoint, CGPoint(x: 1920, y: 0))

        // Existing JSON without imageOriginPoints decodes cleanly as nil
        session.imageOriginPoints = nil
        let encodedWithoutOrigin = try ReticleJSON.makeEncoder().encode(session)
        let jsonString = String(data: encodedWithoutOrigin, encoding: .utf8)!
        XCTAssertFalse(jsonString.contains("imageOriginPoints"))
        let decodedWithoutOrigin = try ReticleJSON.makeDecoder().decode(AnnotationSession.self, from: encodedWithoutOrigin)
        XCTAssertNil(decodedWithoutOrigin.imageOriginPoints)
    }

    func testAddAnnotationUpdatesSurfaceAndReDerivesTitleAtomically() throws {
        let home = (tempRoot as NSString).appendingPathComponent("surface-home")
        let store = AnnotationStore(homeDir: home)

        let arcSurface = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Arc",
            bundleIdentifier: "company.thebrowser.Browser",
            pid: 100,
            windowTitle: nil,
            windowID: 1,
            windowBounds: RectF(x: 0, y: 0, width: 1512, height: 949),
            displayScale: 2.0
        )
        let ann1 = Annotation(
            id: "ann_first",
            pinNumber: 1,
            sessionId: "ses_atomic_surface",
            kind: .region,
            comment: "First pin on Arc",
            bounds: RectF(x: 100, y: 100, width: 60, height: 40),
            thread: [ThreadMessage(author: "agent", body: "Need exact padding", needsClarification: true)]
        )
        let initialSession = AnnotationSession(
            id: "ses_atomic_surface",
            title: AnnotationSession.deriveTitle(from: arcSurface),
            surface: arcSurface,
            annotations: [ann1],
            frozen: false
        )
        try store.createSession(initialSession)

        let xcodeSurface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Xcode",
            bundleIdentifier: "com.apple.dt.Xcode",
            pid: 982,
            windowTitle: "Reticle.xcodeproj",
            windowID: 4949,
            windowBounds: RectF(x: 131, y: 144, width: 1400, height: 900),
            displayScale: 2.0
        )
        let ann2 = Annotation(
            id: "ann_second",
            pinNumber: 2,
            sessionId: "ses_atomic_surface",
            kind: .region,
            comment: "Second pin on Xcode",
            bounds: RectF(x: 409, y: 385, width: 309, height: 123)
        )
        try store.addAnnotation(ann2, toSession: initialSession.id, surface: xcodeSurface)

        let reloaded = try store.getSession(id: initialSession.id)
        XCTAssertNotNil(reloaded)
        XCTAssertEqual(reloaded?.surface, xcodeSurface)
        XCTAssertEqual(reloaded?.title, AnnotationSession.deriveTitle(from: xcodeSurface))
        XCTAssertEqual(reloaded?.annotations.count, 2)
        XCTAssertEqual(reloaded?.annotations.first(where: { $0.id == "ann_first" })?.thread.count, 1)
        XCTAssertEqual(reloaded?.annotations.first(where: { $0.id == "ann_first" })?.thread.first?.body, "Need exact padding")
        XCTAssertEqual(reloaded?.annotations.first(where: { $0.id == "ann_second" })?.comment, "Second pin on Xcode")
    }

    func testAnnotationDecodesLegacyJSONWithoutNearbyTextAndRoundTripsNearbyText() throws {
        let legacyJSON = """
        {
          "id": "ann_legacy",
          "pinNumber": 1,
          "sessionId": "ses_legacy",
          "kind": "element",
          "layoutIntent": "feedback",
          "intent": "change",
          "severity": "important",
          "status": "pending",
          "comment": "Check font",
          "bounds": {"x": 10, "y": 20, "width": 100, "height": 24},
          "targets": [],
          "thread": [],
          "createdAt": "2026-12-09T10:00:00.000Z",
          "updatedAt": "2026-12-09T10:00:00.000Z"
        }
        """
        let decodedLegacy = try ReticleJSON.makeDecoder().decode(Annotation.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.nearbyText)

        var enriched = decodedLegacy
        enriched.nearbyText = ["CUSDCV3 · Withdraw", "$10.19"]
        let encoded = try ReticleJSON.makeEncoder().encode(enriched)
        let roundTripped = try ReticleJSON.makeDecoder().decode(Annotation.self, from: encoded)
        XCTAssertEqual(roundTripped.nearbyText, ["CUSDCV3 · Withdraw", "$10.19"])
    }

    func testLegacySessionDecodeAndMultiFrameExportPruning() throws {
        let legacySessionJSON = """
        {
          "id": "ses_legacy_session",
          "title": "Journal",
          "surface": {
            "surfaceKind": "native_macos",
            "appName": "Journal",
            "displayScale": 2.0
          },
          "annotations": [],
          "frozen": true,
          "createdAt": "2026-12-09T10:00:00.000Z",
          "updatedAt": "2026-12-09T10:00:00.000Z"
        }
        """
        let decoded = try ReticleJSON.makeDecoder().decode(AnnotationSession.self, from: Data(legacySessionJSON.utf8))
        XCTAssertNil(decoded.frames)
        XCTAssertNil(decoded.surface.viewContext)

        let home = (tempRoot as NSString).appendingPathComponent("multiframe-home")
        let store = AnnotationStore(homeDir: home)
        let raw1 = try store.saveExportImage(makeTestPNGData(r: 0.2), filename: "freeze_ses_mf_frame_1.png")
        let comp1 = try store.saveExportImage(makeTestPNGData(g: 0.8), filename: "composite_ses_mf_frame_1.png")
        let raw2 = try store.saveExportImage(makeTestPNGData(b: 0.9), filename: "freeze_ses_mf_frame_2.png")

        let session = AnnotationSession(
            id: "ses_mf",
            title: "Journal",
            surface: makeSampleSurface(),
            compositeImagePath: comp1,
            rawFreezeImagePath: raw2,
            frames: [
                CaptureFrame(id: "frame_1", rawImagePath: raw1, compositeImagePath: comp1),
                CaptureFrame(id: "frame_2", rawImagePath: raw2),
            ],
            annotations: [
                Annotation(
                    id: "ann_1",
                    pinNumber: 1,
                    sessionId: "ses_mf",
                    kind: .element,
                    comment: "Check card",
                    bounds: RectF(x: 10, y: 10, width: 40, height: 20),
                    frameId: "frame_1"
                ),
            ]
        )
        try store.createSession(session)

        _ = try store.pruneExpiredAndOrphans()
        XCTAssertTrue(FileManager.default.fileExists(atPath: raw1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: comp1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: raw2))

        try store.deleteSession(id: "ses_mf")
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: comp1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw2))
    }

    func testAddAnnotationMergesCaptureFramesWithoutClobberingEarlierFrames() throws {
        let home = (tempRoot as NSString).appendingPathComponent("merge-frames-home")
        let store = AnnotationStore(homeDir: home)

        let frame1 = CaptureFrame(id: "frame_1", rawImagePath: "/tmp/f1.png", viewContext: "#hero")
        let frame2 = CaptureFrame(id: "frame_2", rawImagePath: "/tmp/f2.png", viewContext: "#comparison")
        let frame3 = CaptureFrame(id: "frame_3", rawImagePath: "/tmp/f3.png", viewContext: "#footer")

        let ann1 = Annotation(
            id: "ann_f1",
            pinNumber: 1,
            sessionId: "ses_merge_frames",
            kind: .element,
            comment: "Hero pin",
            bounds: RectF(x: 10, y: 83, width: 200, height: 100),
            frameId: "frame_1"
        )
        let session = AnnotationSession(
            id: "ses_merge_frames",
            title: "Arc",
            surface: makeSampleSurface(),
            rawFreezeImagePath: frame1.rawImagePath,
            imageOriginPoints: PointF(x: 0, y: 0),
            frames: [frame1],
            annotations: [ann1],
            frozen: false
        )
        try store.createSession(session)

        // Simulate concurrent agent reply on pin #1 before pin #2 is saved.
        _ = try store.replyToAnnotation(id: "ann_f1", author: "agent", body: "Looking at hero.")

        let ann2 = Annotation(
            id: "ann_f2",
            pinNumber: 2,
            sessionId: "ses_merge_frames",
            kind: .element,
            comment: "Comparison pin",
            bounds: RectF(x: 200, y: 229, width: 400, height: 200),
            frameId: "frame_2"
        )
        try store.addAnnotation(
            ann2,
            toSession: "ses_merge_frames",
            frames: [frame1, frame2],
            rawFreezeImagePath: frame2.rawImagePath,
            imageOriginPoints: PointF(x: 0, y: 0),
            frozen: false
        )

        let ann3 = Annotation(
            id: "ann_f3",
            pinNumber: 3,
            sessionId: "ses_merge_frames",
            kind: .region,
            comment: "Footer pin",
            bounds: RectF(x: 30, y: 159, width: 600, height: 300),
            frameId: "frame_3"
        )
        try store.addAnnotation(
            ann3,
            toSession: "ses_merge_frames",
            frames: [frame1, frame2, frame3],
            rawFreezeImagePath: frame3.rawImagePath,
            imageOriginPoints: PointF(x: 0, y: 0),
            frozen: false
        )

        let reloaded = try XCTUnwrap(try store.getSession(id: "ses_merge_frames"))
        XCTAssertEqual(reloaded.frames?.map(\.id), ["frame_1", "frame_2", "frame_3"])
        XCTAssertEqual(reloaded.rawFreezeImagePath, "/tmp/f3.png")
        XCTAssertEqual(reloaded.annotations.map(\.frameId), ["frame_1", "frame_2", "frame_3"])
        XCTAssertEqual(reloaded.annotations.first?.thread.first?.body, "Looking at hero.")
    }

    func testUpsertSessionPreservesConcurrentAgentStatusAndThread() throws {
        let home = (tempRoot as NSString).appendingPathComponent("upsert-merge")
        let store = AnnotationStore(homeDir: home)

        let baseTime = Date().addingTimeInterval(-10)
        let ann1 = Annotation(
            id: "ann_1",
            pinNumber: 1,
            sessionId: "ses_upsert",
            kind: .element,
            status: .pending,
            comment: "Align badge",
            bounds: RectF(x: 10, y: 20, width: 100, height: 40),
            createdAt: baseTime,
            updatedAt: baseTime
        )
        let created = AnnotationSession(
            id: "ses_upsert",
            title: "MockApp",
            surface: makeSampleSurface(),
            annotations: [ann1],
            createdAt: baseTime,
            updatedAt: baseTime
        )
        try store.createSession(created)
        let afterCreate = try XCTUnwrap(try store.getSession(id: "ses_upsert"))
        let createSeq = try XCTUnwrap(afterCreate.annotations.first?.eventSeq)
        XCTAssertGreaterThan(createSeq, 0)

        // Simulate stale in-memory copy from ReticleApp gaining a newly saved crop path.
        var staleSession = afterCreate
        staleSession.annotations[0].cropImagePath = "/tmp/crop-ann-1.png"

        let resolved = try store.resolveAnnotation(id: "ann_1", summary: "Fixed")
        let resolveSeq = try XCTUnwrap(resolved.eventSeq)
        XCTAssertGreaterThan(resolveSeq, createSeq)

        let merged = try store.upsertSession(staleSession)
        let mergedAnn = try XCTUnwrap(merged.annotations.first)
        XCTAssertEqual(mergedAnn.status, .resolved)
        XCTAssertEqual(mergedAnn.resolutionSummary, "Fixed")
        XCTAssertEqual(mergedAnn.thread.last?.body, "Fixed")
        XCTAssertEqual(mergedAnn.cropImagePath, "/tmp/crop-ann-1.png")
        XCTAssertEqual(mergedAnn.eventSeq, resolveSeq)

        // Verify addAnnotation also stamps a monotonically advancing eventSeq.
        let ann2 = Annotation(
            id: "ann_2",
            pinNumber: 2,
            sessionId: "ses_upsert",
            kind: .region,
            comment: "Second pin",
            bounds: RectF(x: 50, y: 60, width: 80, height: 30)
        )
        let added = try store.addAnnotation(ann2, toSession: "ses_upsert")
        XCTAssertGreaterThan(try XCTUnwrap(added.eventSeq), resolveSeq)
    }

    func testSessionSyncPolicyMergesStoreUpdatesAndResumesMatchingWindow() {
        let now = Date()
        let storedSurface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "Journal",
            bundleIdentifier: "dev.example.journal",
            pid: 500,
            windowTitle: "Overview",
            windowID: 101,
            windowBounds: RectF(x: 0, y: 0, width: 1200, height: 800),
            displayScale: 2.0
        )
        var liveSurface = storedSurface
        liveSurface.windowBounds = RectF(x: 40, y: 50, width: 1280, height: 860)

        let pendingAnn = Annotation(
            id: "ann_sync_1",
            pinNumber: 1,
            sessionId: "ses_live",
            kind: .element,
            status: .pending,
            comment: "Fix delta truncation",
            bounds: RectF(x: 20, y: 20, width: 120, height: 24),
            eventSeq: 10
        )
        var resolvedAnn = pendingAnn
        resolvedAnn.status = .resolved
        resolvedAnn.resolutionSummary = "Removed minWidth constraint"
        resolvedAnn.thread = [ThreadMessage(author: "agent", body: "Removed minWidth constraint")]
        resolvedAnn.eventSeq = 12

        let unsavedLocalAnn = Annotation(
            id: "ann_unsaved_2",
            pinNumber: 2,
            sessionId: "ses_live",
            kind: .element,
            status: .pending,
            comment: "Draft not yet flushed",
            bounds: RectF(x: 40, y: 80, width: 90, height: 24),
            eventSeq: nil
        )

        let localSession = AnnotationSession(
            id: "ses_live",
            title: "Journal — Overview",
            surface: liveSurface,
            annotations: [pendingAnn, unsavedLocalAnn],
            frozen: false,
            updatedAt: now
        )
        let storedSession = AnnotationSession(
            id: "ses_live",
            title: "Journal — Overview",
            surface: storedSurface,
            annotations: [resolvedAnn],
            frozen: true,
            updatedAt: now
        )

        let mergedKeepUnsaved = SessionSyncPolicy.mergeStoreSession(
            storedSession,
            into: localSession,
            preserveUnsavedLocalAnnotations: true
        )
        XCTAssertEqual(mergedKeepUnsaved.surface.windowBounds, liveSurface.windowBounds)
        XCTAssertEqual(mergedKeepUnsaved.frozen, false)
        XCTAssertEqual(mergedKeepUnsaved.annotations.map(\.id), ["ann_sync_1", "ann_unsaved_2"])
        XCTAssertEqual(mergedKeepUnsaved.annotations.first?.status, .resolved)
        XCTAssertEqual(mergedKeepUnsaved.annotations.first?.thread.last?.body, "Removed minWidth constraint")

        let mergedDropUnsaved = SessionSyncPolicy.mergeStoreSession(
            storedSession,
            into: localSession,
            preserveUnsavedLocalAnnotations: false
        )
        XCTAssertEqual(mergedDropUnsaved.annotations.map(\.id), ["ann_sync_1"])

        // Resume matching rules
        let emptySession = AnnotationSession(
            id: "ses_empty",
            title: "Journal — Overview",
            surface: storedSurface,
            annotations: [],
            updatedAt: now
        )
        var otherWindowSurface = storedSurface
        otherWindowSurface.windowID = 202
        let otherWindowSession = AnnotationSession(
            id: "ses_other_window",
            title: "Journal — Settings",
            surface: otherWindowSurface,
            annotations: [pendingAnn],
            updatedAt: now
        )
        let staleResolvedSession = AnnotationSession(
            id: "ses_stale_resolved",
            title: "Journal — Overview",
            surface: storedSurface,
            annotations: [resolvedAnn],
            updatedAt: now.addingTimeInterval(-3600)
        )
        let oldPendingSession = AnnotationSession(
            id: "ses_old_pending",
            title: "Journal — Overview",
            surface: storedSurface,
            annotations: [pendingAnn],
            updatedAt: now.addingTimeInterval(-7200)
        )
        let recentResolvedSession = AnnotationSession(
            id: "ses_recent_resolved",
            title: "Journal — Overview",
            surface: storedSurface,
            annotations: [resolvedAnn],
            updatedAt: now.addingTimeInterval(-300)
        )

        XCTAssertNil(
            SessionSyncPolicy.findResumableSession(
                in: [emptySession, otherWindowSession, staleResolvedSession],
                matching: storedSurface,
                now: now
            )
        )
        XCTAssertEqual(
            SessionSyncPolicy.findResumableSession(
                in: [emptySession, otherWindowSession, staleResolvedSession, oldPendingSession],
                matching: storedSurface,
                now: now
            )?.id,
            "ses_old_pending"
        )
        XCTAssertEqual(
            SessionSyncPolicy.findResumableSession(
                in: [oldPendingSession, recentResolvedSession],
                matching: storedSurface,
                now: now
            )?.id,
            "ses_recent_resolved"
        )
    }

    func testWebTabSwitchRequiresDocumentEvidenceEvenWhenBothURLsAreKnown() {
        let surface = TargetSurfaceContext(
            surfaceKind: .webBrowser, appName: "Browser", windowTitle: "Release review - Safari",
            web: WebPageMeta(url: "http://127.0.0.1:8123/review/#s9", pageTitle: "Release review")
        )
        func switched(url: String?, title: String?, isWebArea: Bool) -> Bool {
            SessionSyncPolicy.didSwitchWebTab(
                from: surface, probedURL: url, probedPageTitle: nil,
                probedWindowTitle: title, probedHasWebArea: isWebArea
            )
        }

        let resource = "http://127.0.0.1:8123/review/setup-4-dmg.png"
        XCTAssertFalse(switched(url: resource, title: "Installer", isWebArea: false))
        XCTAssertFalse(switched(url: nil, title: "Installer", isWebArea: false))
        // Opening that same image as its own document really does change the page.
        XCTAssertTrue(switched(url: resource, title: "Release review", isWebArea: true))
        XCTAssertFalse(switched(url: "http://127.0.0.1:8123/review/#s10", title: "Toolbar", isWebArea: true))
        XCTAssertFalse(switched(url: nil, title: "Release review - Safari", isWebArea: true))
        XCTAssertTrue(switched(url: nil, title: "Installer - Safari", isWebArea: true))
    }

    func testWebBrowserTabIsolationAndFragmentContinuity() {
        let now = Date()
        let xComSurface = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Arc",
            bundleIdentifier: "company.thebrowser.Browser",
            pid: 7057,
            windowTitle: "Example thread",
            windowID: 42,
            windowBounds: RectF(x: 10, y: 43, width: 1492, height: 929),
            displayScale: 2.0,
            web: WebPageMeta(
                url: "https://example.invalid/thread/123",
                pageTitle: "Example thread",
                browserBundleID: "company.thebrowser.Browser"
            )
        )
        let localhostTopSurface = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Arc",
            bundleIdentifier: "company.thebrowser.Browser",
            pid: 7057,
            windowTitle: "Localhost Dev Server",
            windowID: 42,
            windowBounds: RectF(x: 10, y: 43, width: 1492, height: 929),
            displayScale: 2.0,
            web: WebPageMeta(
                url: "http://localhost:8000/index.html#top",
                pageTitle: "Localhost Dev Server",
                browserBundleID: "company.thebrowser.Browser"
            )
        )
        let localhostPricingSurface = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Arc",
            bundleIdentifier: "company.thebrowser.Browser",
            pid: 7057,
            windowTitle: "Localhost Dev Server",
            windowID: 42,
            windowBounds: RectF(x: 10, y: 43, width: 1492, height: 929),
            displayScale: 2.0,
            web: WebPageMeta(
                url: "http://localhost:8000/index.html#pricing",
                pageTitle: "Localhost Dev Server",
                browserBundleID: "company.thebrowser.Browser"
            )
        )

        // Switching tabs inside the exact same Arc window (same pid & windowID) must NOT resume x.com on localhost.
        XCTAssertFalse(
            SessionSyncPolicy.surfacesMatchForResume(
                sessionSurface: xComSurface,
                targetSurface: localhostTopSurface
            )
        )
        XCTAssertTrue(
            SessionSyncPolicy.didSwitchWebTab(
                from: xComSurface,
                probedURL: localhostTopSurface.web?.url,
                probedPageTitle: localhostTopSurface.web?.pageTitle,
                probedWindowTitle: localhostTopSurface.windowTitle,
                probedHasWebArea: true
            )
        )

        // In-page #fragment navigation stays in the exact same browser tab session.
        XCTAssertTrue(
            SessionSyncPolicy.surfacesMatchForResume(
                sessionSurface: localhostTopSurface,
                targetSurface: localhostPricingSurface
            )
        )
        XCTAssertFalse(
            SessionSyncPolicy.didSwitchWebTab(
                from: localhostTopSurface,
                probedURL: localhostPricingSurface.web?.url,
                probedPageTitle: localhostPricingSurface.web?.pageTitle,
                probedWindowTitle: localhostPricingSurface.windowTitle,
                probedHasWebArea: true
            )
        )

        // Unread-count title badges on the same page do not trigger a false tab switch.
        let titleOnlyX = TargetSurfaceContext(
            surfaceKind: .webBrowser,
            appName: "Arc",
            bundleIdentifier: "company.thebrowser.Browser",
            pid: 7057,
            windowTitle: "Home / X - Arc",
            windowID: 42,
            displayScale: 2.0,
            web: WebPageMeta(url: nil, pageTitle: "Home / X", browserBundleID: "company.thebrowser.Browser")
        )
        XCTAssertFalse(
            SessionSyncPolicy.didSwitchWebTab(
                from: titleOnlyX,
                probedURL: nil,
                probedPageTitle: "(3) Home / X",
                probedWindowTitle: "(3) Home / X - Arc",
                probedHasWebArea: true
            )
        )
        XCTAssertTrue(
            SessionSyncPolicy.didSwitchWebTab(
                from: titleOnlyX,
                probedURL: nil,
                probedPageTitle: "Localhost Dev Server",
                probedWindowTitle: "Localhost Dev Server - Arc",
                probedHasWebArea: true
            )
        )

        // findResumableSession skips the x.com session when activating on localhost in the same browser window.
        let xSession = AnnotationSession(
            id: "ses_xcom",
            title: "Arc — x.com",
            surface: xComSurface,
            annotations: [
                Annotation(
                    pinNumber: 1,
                    sessionId: "ses_xcom",
                    kind: .region,
                    comment: "Check spacing",
                    bounds: RectF(x: 350, y: 200, width: 400, height: 180)
                ),
            ],
            updatedAt: now
        )
        XCTAssertNil(
            SessionSyncPolicy.findResumableSession(
                in: [xSession],
                matching: localhostTopSurface,
                now: now
            )
        )
        XCTAssertEqual(
            SessionSyncPolicy.findResumableSession(
                in: [xSession],
                matching: xComSurface,
                now: now
            )?.id,
            "ses_xcom"
        )
    }

    private func pendingFrame() -> AnnotationSession {
        var s = makePinSession()
        s.frames = [CaptureFrame(id: "f1")]
        s.annotations = Array(s.annotations.prefix(1))
        s.compositeImagePath = nil
        s.rawFreezeImagePath = nil
        return s
    }

    private func cacheTestImage(
        _ source: AnnotationSession, in store: AnnotationStore, renderedPins: [Annotation]? = nil
    ) throws -> Bool {
        try store.cacheFrameImages(
            for: source, frameID: "f1", pinID: "p1", rawPNG: makeTestPNGData(),
            compositePNG: makeTestPNGData(r: 0.7), compositeBounds: source.surface.windowBounds,
            markerColor: .blue, renderedPins: renderedPins
        )
    }

    func testDelayedExportKeepsNewlyWarmedFrameThroughPrune() throws {
        let app = AnnotationStore(homeDir: tempRoot)
        let cli = AnnotationStore(homeDir: tempRoot)
        let stale = try app.createSession(pendingFrame())
        XCTAssertTrue(try cacheTestImage(stale, in: app))
        let warmed = try XCTUnwrap(app.getSession(id: stale.id))
        let frame = try XCTUnwrap(warmed.frames?.first)
        let raw = try XCTUnwrap(frame.rawImagePath)
        let composite = try XCTUnwrap(frame.compositeImagePath)
        _ = try cli.upsertSession(stale)
        XCTAssertEqual(try app.pruneExpiredAndOrphans(), 0)
        let saved = try XCTUnwrap(app.getSession(id: stale.id))
        XCTAssertEqual(saved.rawFreezeImagePath, raw)
        XCTAssertEqual(saved.compositeImagePath, composite)
        XCTAssertEqual(saved.frames, warmed.frames)
        XCTAssertTrue(FileManager.default.fileExists(atPath: raw))
        XCTAssertTrue(FileManager.default.fileExists(atPath: composite))
    }

    func testFrameSaveFailureLeavesNoNewImagesAndPreservesPriorBytes() throws {
        let store = AnnotationStore(homeDir: tempRoot)
        let source = try store.createSession(pendingFrame())
        let fm = FileManager.default
        func failCommit() throws {
            try fm.setAttributes([.immutable: true], ofItemAtPath: store.storeFilePath)
            defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: store.storeFilePath) }
            XCTAssertThrowsError(try store.cacheFrameImages(
                for: source, frameID: "f1", pinID: "p1", rawPNG: makeTestPNGData(r: 0.1),
                compositePNG: makeTestPNGData(r: 0.9), compositeBounds: .zero, markerColor: .blue
            ))
        }
        try failCommit()
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: store.exportsDir).isEmpty)
        XCTAssertTrue(try cacheTestImage(source, in: store))
        let before = try store.readSnapshot()
        let files = try fm.contentsOfDirectory(atPath: store.exportsDir).sorted()
        let urls = files.map { URL(fileURLWithPath: store.exportsDir).appendingPathComponent($0) }
        let bytes = try urls.map { try Data(contentsOf: $0) }
        try failCommit()
        XCTAssertEqual(try store.readSnapshot(), before)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: store.exportsDir).sorted(), files)
        XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, bytes)
    }

    func testDeletingFinalFramePinRemovesPublishedImagesBeforeLateRender() throws {
        let app = AnnotationStore(homeDir: tempRoot)
        let source = try app.createSession(pendingFrame())
        XCTAssertTrue(try cacheTestImage(source, in: app))
        try AnnotationStore(homeDir: tempRoot).deleteAnnotation(id: "p1")
        XCTAssertFalse(try cacheTestImage(source, in: app))
        let current = try XCTUnwrap(app.getSession(id: source.id))
        XCTAssertNil(current.rawFreezeImagePath)
        XCTAssertNil(current.compositeImagePath)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.exportsDir).isEmpty)
    }

    func testPinCropSurvivesSweepBetweenImagePreparationAndSave() throws {
        let app = AnnotationStore(homeDir: tempRoot)
        let cleaner = AnnotationStore(homeDir: tempRoot)
        var session = pendingFrame()
        let png = makeTestPNGData()
        let images = app.prepareExportImages(for: session.id)
        let path = try images.stage(png, filename: "crop.png")
        session.annotations[0].cropImagePath = path
        _ = try cleaner.pruneExpiredAndOrphans()
        try app.upsertSession(session, images: images)
        XCTAssertEqual(try cleaner.getSession(id: session.id)?.annotations[0].cropImagePath, path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), png)
    }

    func testDelayedExportDiscardsFilesRejectedByMasksOrSessionDeletion() throws {
        let app = AnnotationStore(homeDir: tempRoot)
        let cli = AnnotationStore(homeDir: tempRoot)
        var stale = try app.createSession(pendingFrame())
        let unmasked = cli.prepareExportImages(for: stale.id)
        stale.annotations[0].cropImagePath = try unmasked.stage(makeTestPNGData(), filename: "unmasked.png")
        try app.updateSession(id: stale.id) {
            $0.prepareImagePrivacy(additionalBounds: [.init(x: 8, y: 12, width: 60, height: 12)], frameID: "f1")
        }
        var masked = try cli.upsertSession(stale, requireExisting: true, images: unmasked)
        XCTAssertNil(masked.annotations[0].cropImagePath)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.exportsDir).isEmpty)

        let images = cli.prepareExportImages(for: masked.id)
        let name = masked.imageRedactions(for: "f1").filename("crop.png")
        masked.annotations[0].cropImagePath = try images.stage(makeTestPNGData(), filename: name)
        try app.deleteSession(id: masked.id)
        let cursor = try app.currentEventSeq()
        XCTAssertThrowsError(try cli.upsertSession(masked, requireExisting: true, images: images)) {
            XCTAssertEqual($0 as? AnnotationStoreError, .sessionNotFound(masked.id))
        }
        XCTAssertEqual(try app.currentEventSeq(), cursor)
        XCTAssertNil(try app.getSession(id: masked.id))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.exportsDir).isEmpty)
    }

    func testStaleCropCannotReplaceNewPixelsAtTheSamePath() throws {
        let app = AnnotationStore(homeDir: tempRoot)
        let cli = AnnotationStore(homeDir: tempRoot)
        var stale = try app.createSession(pendingFrame())
        let pending = cli.prepareExportImages(for: stale.id)
        let path = try pending.stage(makeTestPNGData(r: 0.1), filename: "crop.png")
        stale.annotations[0].cropImagePath = path
        let current = app.prepareExportImages(for: stale.id)
        let moved = makeTestPNGData(r: 0.95)
        let updatedPath = try current.stage(moved, filename: "crop.png")
        let latest = try app.updateSession(id: stale.id, images: current) {
            $0.annotations[0].bounds.x += 50
            $0.annotations[0].cropImagePath = updatedPath
        }
        let result = try cli.upsertSession(stale, requireExisting: true, images: pending)
        XCTAssertEqual(result.annotations, latest.annotations)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), moved)
    }

    func testConcurrentPinSavesExportsRepliesAndPruningKeepAllCommittedData() async throws {
        let app = AnnotationStore(homeDir: tempRoot)
        let agent = AnnotationStore(homeDir: tempRoot)
        let cli = AnnotationStore(homeDir: tempRoot)
        let cleaner = AnnotationStore(homeDir: tempRoot)
        var session = pendingFrame()
        session.annotations[0].cropImagePath = nil
        session.annotations[0].clipId = nil
        let source = try app.createSession(session)
        let count = 8
        let png = makeTestPNGData()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for index in 1...count {
                    var pin = source.annotations[0]
                    pin.id = "new-\(index)"
                    pin.pinNumber = index + 1
                    pin.eventSeq = nil
                    let images = app.prepareExportImages(for: source.id)
                    pin.cropImagePath = try images.stage(png, filename: "\(pin.id).png")
                    // Force a full sweep at the most vulnerable point of each save.
                    _ = try cleaner.pruneExpiredAndOrphans()
                    try app.addAnnotation(pin, toSession: source.id, frames: source.frames, images: images)
                }
            }
            group.addTask {
                for index in 1...count {
                    _ = try agent.apply(.reply(body: "Reply \(index)", needsClarification: false), to: "p1")
                }
            }
            group.addTask {
                for _ in 1...count {
                    guard let stale = try cli.getSession(id: source.id) else {
                        throw AnnotationStoreError.sessionNotFound(source.id)
                    }
                    await Task.yield()
                    try cli.upsertSession(stale, requireExisting: true)
                }
            }
            group.addTask {
                for _ in 1...count {
                    try app.cacheFrameImages(
                        for: source, frameID: "f1", pinID: "p1", rawPNG: png,
                        compositePNG: nil, compositeBounds: nil, markerColor: .blue
                    )
                }
            }
            try await group.waitForAll()
        }
        _ = try cleaner.pruneExpiredAndOrphans()
        let snapshot = try cleaner.readSnapshot()
        XCTAssertEqual(snapshot.lastEventSeq, UInt64(1 + 3 * count))
        let saved = try XCTUnwrap(snapshot.sessions.first)
        XCTAssertEqual(saved.annotations.map(\.pinNumber), Array(1...(count + 1)))
        XCTAssertEqual(saved.annotations[0].thread.map(\.body), (1...count).map { "Reply \($0)" })
        var files = Set(saved.annotations.compactMap(\.cropImagePath))
        files.insert(try XCTUnwrap(saved.frames?.first?.rawImagePath))
        XCTAssertEqual(files.count, count + 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: app.exportsDir).count, files.count)
        for path in files {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), png)
        }
    }

    func testBackgroundFrameCacheDoesNotSendAnotherAgentEventOrUpdateRecency() throws {
        let store = AnnotationStore(homeDir: tempRoot)
        let source = try store.createSession(pendingFrame())
        let before = try store.readSnapshot()
        XCTAssertTrue(try cacheTestImage(source, in: store))
        let after = try AnnotationStore(homeDir: tempRoot).readSnapshot()
        XCTAssertEqual(after.lastEventSeq, before.lastEventSeq)
        XCTAssertEqual(after.updatedAt, before.updatedAt)
        XCTAssertEqual(after.sessions.first?.updatedAt, before.sessions.first?.updatedAt)
        XCTAssertEqual(after.sessions.first?.annotations, before.sessions.first?.annotations)
        let frame = try XCTUnwrap(after.sessions.first?.frames?.first)
        XCTAssertNil(frame.compositeClipId)
        XCTAssertNotNil(frame.compositeFingerprint)
        XCTAssertEqual(frame.rawImagePath, after.sessions.first?.rawFreezeImagePath)
        XCTAssertEqual(frame.compositeImagePath, after.sessions.first?.compositeImagePath)
        for path in [frame.rawImagePath, frame.compositeImagePath] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(path)))
        }
        var pin = source.annotations[0]
        pin.id = "other"
        pin.pinNumber = 2
        // This submission came from an older in-memory frame, before the
        // first job attached its raw image and composite.
        try store.addAnnotation(pin, toSession: source.id, frames: source.frames)
        let later = try XCTUnwrap(store.getSession(id: source.id))
        XCTAssertEqual(later.frames?.first?.rawImagePath, frame.rawImagePath)
        XCTAssertNil(later.frames?.first?.compositeImagePath)
        XCTAssertNil(later.compositeImagePath)
    }

    func testBackgroundFrameCachePreservesReplyAndRejectsObsoleteBadge() throws {
        let store = AnnotationStore(homeDir: tempRoot)
        let source = try store.createSession(pendingFrame())
        try store.replyToAnnotation(id: "p1", author: "agent", body: "Keep the size?", needsClarification: true)
        let replied = try store.readSnapshot()
        XCTAssertTrue(try cacheTestImage(source, in: store))
        let snapshot = try store.readSnapshot()
        XCTAssertEqual(snapshot.lastEventSeq, replied.lastEventSeq)
        let saved = try XCTUnwrap(snapshot.sessions.first)
        XCTAssertEqual(saved.annotations, replied.sessions.first?.annotations)
        XCTAssertNotNil(saved.frames?.first?.rawImagePath)
        XCTAssertNil(saved.frames?.first?.compositeImagePath)
        XCTAssertNil(saved.frames?.first?.compositeClipId)
        XCTAssertTrue(try cacheTestImage(saved, in: store))
        XCTAssertNotNil(try store.getSession(id: saved.id)?.frames?.first?.compositeImagePath)
    }

    func testBackgroundFrameCacheKeepsRawWhenNewestPinIsRemovedDuringRendering() throws {
        let store = AnnotationStore(homeDir: tempRoot)
        var session = pendingFrame()
        var older = session.annotations[0]
        older.id = "older"
        session.annotations[0].pinNumber = 2
        session.annotations.insert(older, at: 0)
        let source = try store.createSession(session)

        try store.deleteAnnotation(id: "p1")
        let before = try store.readSnapshot()
        XCTAssertTrue(try cacheTestImage(source, in: store))
        let after = try AnnotationStore(homeDir: tempRoot).readSnapshot()
        let saved = try XCTUnwrap(after.sessions.first)
        XCTAssertEqual(after.lastEventSeq, before.lastEventSeq)
        XCTAssertEqual(saved.annotations, before.sessions.first?.annotations)
        let path = try XCTUnwrap(saved.frames?.first?.rawImagePath)
        XCTAssertEqual(saved.rawFreezeImagePath, path)
        XCTAssertNil(saved.frames?.first?.compositeImagePath)
        let files = try FileManager.default.contentsOfDirectory(atPath: store.exportsDir)
        XCTAssertEqual(files, [URL(fileURLWithPath: path).lastPathComponent])
    }

    func testBackgroundFrameCacheRejectsNewAndMovedPinsAfterAllOriginalPinsLeaveFrame() throws {
        let store = AnnotationStore(homeDir: tempRoot)
        var session = makePinSession()
        session.frames = [CaptureFrame(id: "f1"), CaptureFrame(id: "f2")]
        session.rawFreezeImagePath = nil
        session.compositeImagePath = nil
        let source = try store.createSession(session)
        var replacement = source.annotations[0]
        replacement.id = "new"
        let current = try store.updateSession(id: source.id) {
            $0.annotations[0].frameId = "f2"
            $0.annotations[0].pinNumber = 4
            $0.annotations[1].frameId = "f1"
            $0.annotations.append(replacement)
        }
        let drawn = current.annotations.filter { $0.frameId == "f1" }
        XCTAssertFalse(try cacheTestImage(source, in: store, renderedPins: drawn))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.exportsDir).isEmpty)
    }

    func testBackgroundFrameCacheCannotResurrectDeletedReplacedOrRemaskedImages() throws {
        let store = AnnotationStore(homeDir: tempRoot)
        let source = try store.createSession(pendingFrame())
        try store.updateSession(id: source.id) {
            $0.prepareImagePrivacy(additionalBounds: [.init(x: 20, y: 25, width: 80, height: 16)], frameID: "f1")
        }
        XCTAssertFalse(try cacheTestImage(source, in: store))
        var replacement = source
        replacement.frames?[0].contentHash = "another-capture"
        try store.createSession(replacement)
        XCTAssertFalse(try cacheTestImage(source, in: store))
        try store.createSession(source)
        try store.deleteAnnotation(id: "p1")
        XCTAssertFalse(try cacheTestImage(source, in: store))
        try store.deleteSession(id: source.id)
        XCTAssertFalse(try cacheTestImage(source, in: store))
        let files = (try? FileManager.default.contentsOfDirectory(atPath: store.exportsDir)) ?? []
        XCTAssertTrue(files.isEmpty)
        XCTAssertNil(try store.getSession(id: source.id))
    }

    func testCaptureFrameCompositeFingerprintAndInMemoryClipRegistration() throws {
        let clipDir = (tempRoot as NSString).appendingPathComponent("inmem-clips")
        let clipCache = ClipCache(cacheDir: clipDir)

        let ann1 = Annotation(
            id: "ann_fp_1",
            pinNumber: 1,
            sessionId: "ses_fp",
            kind: .region,
            comment: "First comment",
            bounds: RectF(x: 100, y: 120, width: 320, height: 180),
            frameId: "frame_1"
        )
        var ann1EditedComment = ann1
        ann1EditedComment.comment = "Edited comment text only"

        let wb = RectF(x: 0, y: 0, width: 1200, height: 800)
        let fp1 = CaptureFrame.makeCompositeFingerprint(annotations: [ann1], markerColor: .blue, windowBounds: wb, webAreaFrame: wb)
        let fpEditedComment = CaptureFrame.makeCompositeFingerprint(annotations: [ann1EditedComment], markerColor: .blue, windowBounds: wb, webAreaFrame: wb)
        let fpOtherColor = CaptureFrame.makeCompositeFingerprint(annotations: [ann1], markerColor: .crimson, windowBounds: wb, webAreaFrame: wb)

        XCTAssertEqual(fp1, fpEditedComment)
        XCTAssertNotEqual(fp1, fpOtherColor)

        // Verify ClipCache.registerPNGData registers directly from in-memory PNG bytes and deduplicates.
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 320,
            height: 180,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.12, green: 0.24, blue: 0.48, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        let img = try XCTUnwrap(ctx.makeImage())
        let pngData = try XCTUnwrap(ImageRenderer.encodePNG(img))

        let entry1 = try clipCache.registerPNGData(pngData)
        let entry2 = try clipCache.registerPNGData(pngData)
        XCTAssertEqual(entry1.id, entry2.id)
        XCTAssertEqual(entry1.width, 320)
        XCTAssertEqual(entry1.height, 180)
        XCTAssertTrue(FileManager.default.fileExists(atPath: entry1.path))
    }
}
