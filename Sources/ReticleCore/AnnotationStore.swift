import CoreFoundation
import Darwin
import Foundation
import os

public enum AnnotationStoreError: Error, LocalizedError, Sendable, Equatable {
    case sessionNotFound(String)
    case annotationNotFound(String)
    case invalidFilename(String)

    public var errorDescription: String? {
        switch self {
        case .sessionNotFound(let id):
            return "Annotation session not found: \(id)"
        case .annotationNotFound(let id):
            return "Annotation not found: \(id)"
        case .invalidFilename(let name):
            return "Invalid export filename: \(name)"
        }
    }
}

public final class AnnotationStore: Sendable {
    // Reads and writes remain serialized by the store lock. Retain just the
    // last decoded file for this store, sharing its value-type arrays on reads.
    private struct CachedSnapshot: Sendable {
        let file: stat
        let snapshot: StoreSnapshot

        func matches(_ current: stat) -> Bool {
            file.st_dev == current.st_dev && file.st_ino == current.st_ino &&
            file.st_size == current.st_size &&
            file.st_mtimespec.tv_sec == current.st_mtimespec.tv_sec &&
            file.st_mtimespec.tv_nsec == current.st_mtimespec.tv_nsec &&
            file.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec &&
            file.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec
        }
    }

    private let cache = OSAllocatedUnfairLock<CachedSnapshot?>(initialState: nil)

    public let homeDir: String
    public let exportsDir: String
    public let storeFilePath: String
    public let lockFilePath: String
    public let retentionDays: Double

    public init(
        homeDir: String? = nil,
        retentionDays: Double? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let resolvedHome = SecurityFS.standardizeExpandedPath(
            homeDir ?? SecurityFS.resolveReticleHome(environment: environment),
            environment: environment
        )
        self.homeDir = resolvedHome
        self.exportsDir = SecurityFS.resolveExportsDir(home: resolvedHome, environment: environment)
        self.storeFilePath = (resolvedHome as NSString).appendingPathComponent("store.json")
        self.lockFilePath = (resolvedHome as NSString).appendingPathComponent(".store.lock")
        if let retentionDays, retentionDays.isFinite, retentionDays > 0 {
            self.retentionDays = retentionDays
        } else if let raw = environment["RETICLE_RETENTION_DAYS"],
                  let parsed = Double(raw),
                  parsed.isFinite,
                  parsed > 0 {
            self.retentionDays = parsed
        } else {
            self.retentionDays = ReticleConstants.defaultRetentionDays
        }
    }

    // MARK: - Read APIs

    public func readSnapshot() throws -> StoreSnapshot {
        try withStoreLock {
            try loadSnapshotLocked().snapshot
        }
    }

    /// Viewing saved feedback must never create directories, change modes or
    /// quarantine a file. Each Reticle commit atomically replaces store.json,
    /// so the descriptor pins one committed version even as a writer saves.
    public func readSnapshotForReview() async throws -> StoreSnapshot {
        try Task.checkCancellation()
        let directory = Darwin.open(homeDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else {
            if errno == ENOENT { return StoreSnapshot() }
            throw SecurityFSError.ioFailed("Cannot read the feedback folder.")
        }
        defer { Darwin.close(directory) }
        var parent = stat()
        guard Darwin.fstat(directory, &parent) == 0, parent.st_uid == Darwin.getuid() else {
            throw SecurityFSError.ownershipMismatch(homeDir)
        }
        let fd = Darwin.openat(directory, "store.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return StoreSnapshot() }
            throw SecurityFSError.ioFailed("Cannot open saved feedback.")
        }
        defer { Darwin.close(fd) }
        var before = stat()
        guard Darwin.fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == Darwin.getuid() else {
            throw SecurityFSError.ioFailed("Expected a regular feedback file owned by this account.")
        }
        if let previous = cache.withLock({ $0 }), previous.matches(before) { return previous.snapshot }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try file.readToEnd(), !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        let decoded = try Self.decodeSnapshot(data)
        var after = stat()
        // Legacy versions can write in place instead of using rename.
        guard Darwin.fstat(fd, &after) == 0, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
            throw SecurityFSError.ioFailed("Feedback changed during review. Reload to see the latest version.")
        }
        return decoded
    }

    /// A watch has a bounded lifetime. Suspend only when a writer is active
    /// and let cancellation interrupt the wait. A zero timeout still probes once.
    public func readSnapshot(until deadline: DispatchTime) async throws -> StoreSnapshot? {
        try await retryWhileBusy(until: deadline) {
            try withStoreLock(wait: .nonblocking) { try loadSnapshotLocked().snapshot }
        }
    }

    private func retryWhileBusy<T>(
        until deadline: DispatchTime, _ attempt: () throws -> T
    ) async throws -> T? {
        var retry: UInt64 = 1_000_000
        repeat {
            try Task.checkCancellation()
            do {
                return try attempt()
            } catch SecurityFS.LockError.busy {
                let now = DispatchTime.now()
                guard now < deadline else { break }
                try await Task.sleep(nanoseconds: min(retry, deadline.uptimeNanoseconds - now.uptimeNanoseconds))
                retry = min(retry * 2, 16_000_000)
            }
        } while DispatchTime.now() < deadline
        return nil
    }

    public func currentEventSeq() throws -> UInt64 {
        try readSnapshot().lastEventSeq
    }

    public func listSessions(includeResolved: Bool = true) throws -> [AnnotationSession] {
        let snapshot = try readSnapshot()
        if includeResolved {
            return snapshot.sessions
        }
        return snapshot.sessions.filter { session in
            session.annotations.isEmpty ||
            session.annotations.contains { $0.status == .pending || $0.status == .acknowledged }
        }
    }

    public func getSession(id: String) throws -> AnnotationSession? {
        let snapshot = try readSnapshot()
        return snapshot.sessions.first { $0.id == id }
    }

    public func getAnnotation(id: String) throws -> (session: AnnotationSession, annotation: Annotation)? {
        let snapshot = try readSnapshot()
        for session in snapshot.sessions {
            if let annotation = session.annotations.first(where: { $0.id == id }) {
                return (session, annotation)
            }
        }
        return nil
    }

    public func getAllPending(includeAcknowledged: Bool = false) throws -> [(session: AnnotationSession, annotation: Annotation)] {
        try readSnapshot().pendingAnnotations(includeAcknowledged: includeAcknowledged)
    }

    // MARK: - Write / CRUD APIs

    @discardableResult
    public func createSession(_ session: AnnotationSession, images: ExportImages? = nil) throws -> AnnotationSession {
        try mutateSnapshot(pruneExports: false, images: images) { snapshot, now, nextSeq in
            var created = session
            created.prepareImagePrivacy()
            created.updatedAt = now
            for idx in created.annotations.indices {
                created.annotations[idx].eventSeq = nextSeq
            }
            snapshot.sessions.removeAll { $0.id == created.id }
            snapshot.sessions.append(created)
            return created
        }
    }

    @discardableResult
    public func upsertSession(
        _ session: AnnotationSession,
        preserveConcurrentAgentState: Bool = true,
        requireExisting: Bool = false,
        images: ExportImages? = nil
    ) throws -> AnnotationSession {
        try mutateSnapshot(pruneExports: false, images: images) { snapshot, now, nextSeq in
            var updated = session
            updated.updatedAt = now
            let index = snapshot.sessions.firstIndex(where: { $0.id == updated.id })
            if requireExisting && index == nil { throw AnnotationStoreError.sessionNotFound(updated.id) }
            if let index { updated.mergeImagePrivacy(from: snapshot.sessions[index]) }
            // A newer reply can win a text edit while an older capture is the
            // first to learn about a secure control. Retain that knowledge and
            // reject stale clip IDs before merging either version of the pin.
            updated.prepareImagePrivacy()
            var previousByID: [String: Annotation] = [:]
            if let index, preserveConcurrentAgentState {
                let stored = snapshot.sessions[index]
                previousByID = Self.indexByID(stored.annotations)
                Self.reconcilePins(in: &updated, with: stored, previousByID: previousByID)
            }
            var changedDrawings: [Annotation] = []
            for i in updated.annotations.indices {
                let incoming = updated.annotations[i]
                let merged = Self.mergePin(incoming, stored: previousByID[incoming.id], now: now, nextSeq: nextSeq)
                updated.annotations[i] = merged
                if !incoming.hasSameCropGeometry(as: merged) {
                    // A moved pin's new crop can have exactly the same filename.
                    if let path = incoming.cropImagePath { images?.discard(path: path) }
                    changedDrawings.append(contentsOf: [incoming, merged])
                } else if incoming.status != merged.status {
                    changedDrawings.append(incoming)
                }
            }
            if !changedDrawings.isEmpty { updated.invalidateComposites(affectedBy: changedDrawings) }
            if let index, preserveConcurrentAgentState {
                Self.retainRenderedFrames(in: &updated, from: snapshot.sessions[index], images: images)
            }
            updated.prepareImagePrivacy()
            if let index {
                snapshot.sessions[index] = updated
            } else {
                snapshot.sessions.append(updated)
            }
            return updated
        }
    }

    @discardableResult
    public func updateSession(
        id: String, images: ExportImages? = nil, _ mutate: (inout AnnotationSession) throws -> Void
    ) throws -> AnnotationSession {
        try mutateSnapshot(pruneExports: false, images: images) { snapshot, now, nextSeq in
            guard let idx = snapshot.sessions.firstIndex(where: { $0.id == id }) else {
                throw AnnotationStoreError.sessionNotFound(id)
            }
            let previousByID = Self.indexByID(snapshot.sessions[idx].annotations)
            var session = snapshot.sessions[idx]
            try mutate(&session)
            session.mergeImagePrivacy(from: snapshot.sessions[idx])
            session.prepareImagePrivacy()
            for aIdx in session.annotations.indices {
                let ann = session.annotations[aIdx]
                if previousByID[ann.id] != ann {
                    session.annotations[aIdx].eventSeq = nextSeq
                }
            }
            session.updatedAt = now
            snapshot.sessions[idx] = session
            return session
        }
    }

    private static func indexByID(_ annotations: [Annotation]) -> [String: Annotation] {
        Dictionary(annotations.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// A background render attaches images without changing the pin revisions.
    /// An export that began before that render can still carry empty paths.
    private static func retainRenderedFrames(
        in incoming: inout AnnotationSession, from stored: AnnotationSession, images: ExportImages?
    ) {
        guard var frames = incoming.frames, let rendered = stored.frames else { return }
        let byID = Dictionary(rendered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let samePins = incoming.annotations == stored.annotations
        for i in frames.indices {
            guard let prior = byID[frames[i].id], prior.isSameCapture(as: frames[i]) else { continue }
            if frames[i].rawImagePath == nil, let raw = prior.rawImagePath {
                frames[i].rawImagePath = raw
                if incoming.rawFreezeImagePath == nil, stored.rawFreezeImagePath == raw {
                    incoming.rawFreezeImagePath = raw
                }
            }
            guard samePins, frames[i].compositeImagePath == nil, let composite = prior.compositeImagePath,
                  frames[i].webAreaFrame == prior.webAreaFrame,
                  (frames[i].windowBounds ?? incoming.surface.windowBounds) == (prior.windowBounds ?? stored.surface.windowBounds)
            else { continue }
            images?.discard(path: composite)
            frames[i].compositeImagePath = composite
            frames[i].compositeClipId = prior.compositeClipId
            frames[i].compositeFingerprint = prior.compositeFingerprint
            frames[i].compositeCropBounds = prior.compositeCropBounds
            if incoming.compositeImagePath == nil, stored.compositeImagePath == composite {
                incoming.compositeImagePath = composite
            }
        }
        incoming.frames = frames
    }

    private static func mergePin(
        _ incoming: Annotation,
        stored: Annotation?,
        now: Date,
        nextSeq: UInt64
    ) -> Annotation {
        var pin = incoming
        guard let stored else {
            pin.eventSeq = nextSeq
            return pin
        }
        let revisionAdvanced = (stored.eventSeq ?? 0) > (pin.eventSeq ?? 0)
        if !revisionAdvanced {
            // A freshly created pin still has submillisecond timestamps. Do not
            // publish it a second time just because it crossed the JSON boundary.
            pin.createdAt = ReticleJSON.matchingTimestamp(pin.createdAt, stored: stored.createdAt)
            pin.updatedAt = ReticleJSON.matchingTimestamp(pin.updatedAt, stored: stored.updatedAt)
            for i in pin.thread.indices where i < stored.thread.count && pin.thread[i].id == stored.thread[i].id {
                let time = pin.thread[i].createdAt
                if time != stored.thread[i].createdAt {
                    pin.thread[i].createdAt = ReticleJSON.matchingTimestamp(time, stored: stored.thread[i].createdAt)
                }
            }
            let preserveStatus = stored.status != .pending && pin.status == .pending && stored.updatedAt >= pin.createdAt
            if !preserveStatus && stored.updatedAt <= pin.updatedAt {
                pin.eventSeq = pin == stored ? (stored.eventSeq ?? nextSeq) : nextSeq
                return pin
            }
        }

        if revisionAdvanced && incoming.eventSeq != nil {
            // An export based on a known older revision may attach a crop, but
            // cannot roll back edits or move a pin.
            pin = stored
            if incoming.hasSameCropGeometry(as: stored) {
                if let path = incoming.cropImagePath {
                    pin.cropImagePath = path
                    pin.clipId = incoming.clipId ?? (path == stored.cropImagePath ? stored.clipId : nil)
                } else if stored.cropImagePath == nil {
                    pin.clipId = stored.clipId ?? incoming.clipId
                }
            }
        } else {
            pin.status = stored.status
            pin.resolutionSummary = stored.resolutionSummary ?? pin.resolutionSummary
            pin.dismissalReason = stored.dismissalReason ?? pin.dismissalReason
            if pin.cropImagePath == nil, let path = stored.cropImagePath {
                pin.cropImagePath = path
                pin.clipId = stored.clipId
            } else if pin.cropImagePath == stored.cropImagePath {
                pin.clipId = pin.clipId ?? stored.clipId
            }
            pin.frameId = pin.frameId ?? stored.frameId
            pin.nearbyText = pin.nearbyText ?? stored.nearbyText
            pin.quotedText = pin.quotedText ?? stored.quotedText
            if pin.targets.isEmpty { pin.targets = stored.targets }
        }
        pin.thread = stored.thread
        var messageIDs = Set(stored.thread.map(\.id))
        for message in incoming.thread where messageIDs.insert(message.id).inserted {
            pin.thread.append(message)
        }
        let hasNewReplies = pin.thread.count != stored.thread.count
        pin.updatedAt = hasNewReplies ? now : stored.updatedAt
        pin.eventSeq = hasNewReplies ? nextSeq : stored.eventSeq
        return pin
    }

    /// A delayed export may carry an older list of pins. Persisted IDs absent
    /// from the store were removed. Only unsequenced local pins are new. For
    /// explicit replacements use updateSession or opt out of preservation.
    private static func reconcilePins(
        in incoming: inout AnnotationSession,
        with stored: AnnotationSession,
        previousByID: [String: Annotation]
    ) {
        let deleted = Set(incoming.annotations.compactMap { pin in
            pin.eventSeq != nil && previousByID[pin.id] == nil ? pin.id : nil
        })
        if !deleted.isEmpty { _ = incoming.removePins(ids: deleted, keepingFrame: nil) }
        let known = Set(incoming.annotations.map(\.id))
        let added = Set(previousByID.keys.filter { !known.contains($0) })
        guard !added.isEmpty else { return }

        // Reuse the same frame restoration, composite invalidation and
        // pin-number collision rules as undo. Committed numbers take priority.
        let unsaved = Set(known.filter { previousByID[$0] == nil })
        let local = incoming.removePins(ids: unsaved, keepingFrame: nil)
        var other = stored
        // Restrict the source first so a shared or legacy pin cannot prevent
        // its frame from travelling with the concurrent additions.
        other.annotations.removeAll { !added.contains($0.id) }
        _ = incoming.restorePins(other.removePins(ids: added, keepingFrame: nil))
        _ = incoming.restorePins(local)
    }

    public func deleteSession(id: String) throws {
        try mutateSnapshot(pruneExports: true) { snapshot, _, _ in
            guard snapshot.sessions.contains(where: { $0.id == id }) else {
                throw AnnotationStoreError.sessionNotFound(id)
            }
            snapshot.sessions.removeAll { $0.id == id }
        }
    }

    public func clearAll() throws {
        try mutateSnapshot(pruneExports: true) { snapshot, _, _ in
            snapshot.sessions.removeAll()
        }
    }

    @discardableResult
    public func addAnnotation(
        _ annotation: Annotation,
        toSession sessionId: String,
        surface: TargetSurfaceContext? = nil,
        title: String? = nil,
        frames: [CaptureFrame]? = nil,
        imagePrivacy: AnnotationSession? = nil,
        rawFreezeImagePath: String? = nil,
        imageOriginPoints: PointF? = nil,
        frozen: Bool? = nil,
        images: ExportImages? = nil
    ) throws -> Annotation {
        try mutateSnapshot(pruneExports: false, images: images) { snapshot, now, nextSeq in
            guard let idx = snapshot.sessions.firstIndex(where: { $0.id == sessionId }) else {
                throw AnnotationStoreError.sessionNotFound(sessionId)
            }
            var session = snapshot.sessions[idx]
            if let surface {
                session.surface = surface
                session.title = title ?? AnnotationSession.deriveTitle(from: surface)
            } else if let title {
                session.title = title
            }
            if let frames {
                var mergedFrames = session.frames ?? []
                for incoming in frames {
                    if let fIdx = mergedFrames.firstIndex(where: { $0.id == incoming.id }) {
                        // A second pin can be submitted before the first pin's
                        // full-frame render reaches the overlay.
                        let previous = mergedFrames[fIdx]
                        mergedFrames[fIdx] = incoming
                        if incoming.rawImagePath == nil, previous.isSameCapture(as: incoming) {
                            mergedFrames[fIdx].rawImagePath = previous.rawImagePath
                        }
                    } else {
                        mergedFrames.append(incoming)
                    }
                }
                session.frames = mergedFrames
            }
            if let rawFreezeImagePath {
                session.rawFreezeImagePath = rawFreezeImagePath
            }
            if let imageOriginPoints {
                session.imageOriginPoints = imageOriginPoints
            }
            if let frozen {
                session.frozen = frozen
            }
            var item = annotation
            item.sessionId = sessionId
            if item.pinNumber <= 0 {
                let maxPin = session.annotations.map(\.pinNumber).max() ?? 0
                item.pinNumber = maxPin + 1
            }
            item.updatedAt = now
            item.eventSeq = nextSeq
            session.annotations.append(item)
            session.invalidateComposites(affectedBy: [item])
            if let imagePrivacy { session.mergeImagePrivacy(from: imagePrivacy) }
            session.prepareImagePrivacy()
            session.updatedAt = now
            snapshot.sessions[idx] = session
            return session.annotations.last ?? item
        }
    }

    @discardableResult
    public func updateAnnotation(id: String, _ mutate: (inout Annotation) throws -> Void) throws -> Annotation {
        try updateWithSession(id: id, mutate).annotation
    }

    /// The exact commit a client should use to advance its watch cursor.
    public struct AnnotationCommit: Sendable {
        public let session: AnnotationSession
        public let annotation: Annotation
        public let lastEventSeq: UInt64
    }

    private func updateWithSession(
        id: String, in expectedSession: String? = nil,
        wait: SecurityFS.LockWait = .blocking, _ mutate: (inout Annotation) throws -> Void
    ) throws -> AnnotationCommit {
        try mutateSnapshot(pruneExports: false, wait: wait) { snapshot, now, nextSeq in
            // Review starts with an old snapshot. Reject ambiguous or reused
            // IDs before updating a thread that an agent addresses by pin ID.
            if let expectedSession {
                let matches = snapshot.sessions.lazy.filter { $0.id == expectedSession }
                guard matches.prefix(2).count == 1,
                      matches.first?.annotations.contains(where: { $0.id == id }) == true,
                      snapshot.sessions.lazy.flatMap(\.annotations).filter({ $0.id == id }).prefix(2).count == 1
                else { throw AnswerError.staleQuestion }
            }
            for sIdx in snapshot.sessions.indices {
                if let aIdx = snapshot.sessions[sIdx].annotations.firstIndex(where: { $0.id == id }) {
                    var annotation = snapshot.sessions[sIdx].annotations[aIdx]
                    try mutate(&annotation)
                    annotation.updatedAt = now
                    annotation.eventSeq = nextSeq
                    snapshot.sessions[sIdx].annotations[aIdx] = annotation
                    snapshot.sessions[sIdx].prepareImagePrivacy()
                    annotation = snapshot.sessions[sIdx].annotations[aIdx]
                    snapshot.sessions[sIdx].updatedAt = now
                    return AnnotationCommit(session: snapshot.sessions[sIdx], annotation: annotation, lastEventSeq: nextSeq)
                }
            }
            throw AnnotationStoreError.annotationNotFound(id)
        }
    }

    public func deleteAnnotation(id: String) throws {
        try mutateSnapshot(pruneExports: true) { snapshot, now, _ in
            for sIdx in snapshot.sessions.indices {
                if snapshot.sessions[sIdx].annotations.contains(where: { $0.id == id }) {
                    _ = snapshot.sessions[sIdx].removePins(ids: [id], keepingFrame: nil)
                    snapshot.sessions[sIdx].updatedAt = now
                    return
                }
            }
            throw AnnotationStoreError.annotationNotFound(id)
        }
    }

    // MARK: - Two-Way Agent / Thread Helpers

    public enum AnswerError: Error, LocalizedError, Sendable, Equatable {
        case staleQuestion, emptyAnswer, busy

        public var errorDescription: String? {
            switch self {
            case .staleQuestion: "This question changed. Review the latest thread before replying."
            case .emptyAnswer: "Enter a reply first."
            case .busy: "Reticle is still saving other changes. Try sending again."
            }
        }
    }

    /// Post one answer to the question the reviewer actually saw. Verify
    /// the tail under the same lock that assigns the watch cursor. A retry
    /// after a successful commit cannot append a duplicate answer.
    public func answerQuestion(
        sessionID: String, annotationID: String, questionID: String, body: String
    ) async throws -> AnnotationCommit {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AnswerError.emptyAnswer }
        guard !sessionID.isEmpty, !annotationID.isEmpty, !questionID.isEmpty else { throw AnswerError.staleQuestion }
        let commit = try await retryWhileBusy(until: .now() + 2) {
            try updateWithSession(id: annotationID, in: sessionID, wait: .nonblocking) { annotation in
                try Task.checkCancellation()
                guard annotation.sessionId == sessionID,
                      annotation.status == .pending || annotation.status == .acknowledged,
                      let question = annotation.thread.last, question.id == questionID,
                      question.author == "agent", question.needsClarification,
                      !annotation.thread.dropLast().contains(where: { $0.id == questionID })
                else { throw AnswerError.staleQuestion }
                // Preserve the acknowledgement, as in a live overlay reply.
                // The new event is what wakes the agent watching this session.
                annotation.thread.append(ThreadMessage(author: "user", body: text))
            }
        }
        guard let commit else { throw AnswerError.busy }
        return commit
    }

    public enum AnnotationAction: Sendable {
        case acknowledge(note: String?)
        case reply(body: String, needsClarification: Bool)
        case resolve(summary: String?)
        case dismiss(reason: String)
    }

    public func apply(_ action: AnnotationAction, to id: String, author: String = "agent") throws -> AnnotationCommit {
        try perform(action, to: id, author: author, wait: .cancellable)
    }

    private func perform(
        _ action: AnnotationAction, to id: String, author: String, wait: SecurityFS.LockWait = .blocking
    ) throws -> AnnotationCommit {
        try updateWithSession(id: id, wait: wait) { annotation in
            // A client may have cancelled while waiting for the file lock.
            // Once mutation starts, finish the commit and return its cursor.
            try Task.checkCancellation()
            switch action {
            case .acknowledge(let note):
                annotation.status = .acknowledged
                if let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    annotation.thread.append(ThreadMessage(author: author, body: note))
                }
            case .reply(let body, let needsClarification):
                annotation.thread.append(ThreadMessage(author: author, body: body, needsClarification: needsClarification))
                if needsClarification && annotation.status == .pending {
                    annotation.status = .acknowledged
                }
            case .resolve(let summary):
                annotation.status = .resolved
                if let summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    annotation.resolutionSummary = summary
                    annotation.thread.append(ThreadMessage(author: author, body: summary))
                }
            case .dismiss(let reason):
                annotation.status = .dismissed
                annotation.dismissalReason = reason
                if !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    annotation.thread.append(ThreadMessage(author: author, body: "Dismissed: \(reason)"))
                }
            }
        }
    }

    @discardableResult
    public func acknowledgeAnnotation(id: String, note: String? = nil, author: String = "agent") throws -> Annotation {
        try perform(.acknowledge(note: note), to: id, author: author).annotation
    }

    @discardableResult
    public func replyToAnnotation(
        id: String,
        author: String,
        body: String,
        needsClarification: Bool = false
    ) throws -> Annotation {
        try perform(.reply(body: body, needsClarification: needsClarification), to: id, author: author).annotation
    }

    @discardableResult
    public func resolveAnnotation(id: String, summary: String? = nil, author: String = "agent") throws -> Annotation {
        try perform(.resolve(summary: summary), to: id, author: author).annotation
    }

    @discardableResult
    public func dismissAnnotation(id: String, reason: String, author: String = "agent") throws -> Annotation {
        try perform(.dismiss(reason: reason), to: id, author: author).annotation
    }

    // MARK: - Export Asset Management & Maintenance

    /// Stage one save's PNGs under temporary names outside the store lock.
    /// A concurrent cleanup sees only previously published images.
    public func prepareExportImages(for sessionID: String) -> ExportImages {
        ExportImages(store: self, sessionID: sessionID)
    }

    public final class ExportImages: Sendable {
        private let store: AnnotationStore
        private let sessionID: String
        // Parallel renders share only this map. Release its lock before any
        // file I/O or clip registration. Publication already holds the store lock.
        private let files = OSAllocatedUnfairLock(initialState: [String: String]())

        fileprivate init(store: AnnotationStore, sessionID: String) {
            self.store = store
            self.sessionID = sessionID
        }

        deinit { discard() }

        /// Returns the final path for the session being prepared.
        public func stage(_ data: Data, filename: String) throws -> String {
            let destination = try store.exportImagePath(filename: filename)
            let temp = (store.exportsDir as NSString).appendingPathComponent(".\(UUID().uuidString).tmp")
            try SecurityFS.atomicWrite(data, to: temp)
            if let old = files.withLock({ $0.updateValue(temp, forKey: destination) }) {
                _ = Darwin.unlink(old)
            }
            return destination
        }

        /// Clip registration can read a new image before the store commit.
        public func stagedPNG(for path: String) throws -> Data? {
            guard let temp = files.withLock({ $0[path] }) else { return nil }
            return try Data(contentsOf: URL(fileURLWithPath: temp), options: .mappedIfSafe)
        }

        fileprivate func discard(path: String) {
            if let temp = files.withLock({ $0.removeValue(forKey: path) }) { _ = Darwin.unlink(temp) }
        }

        fileprivate func discard() {
            let unused = files.withLock { paths in
                defer { paths.removeAll() }
                return paths
            }
            for temp in unused.values { _ = Darwin.unlink(temp) }
        }

        /// Called only under the store lock, after pin and mask reconciliation.
        /// Swap replacements so a failed JSON commit can restore the old bytes.
        fileprivate func publish(in snapshot: StoreSnapshot, store owner: AnnotationStore, save: () throws -> Void) throws {
            guard !files.withLock({ $0.isEmpty }) else { return try save() }
            guard store === owner, let session = snapshot.sessions.first(where: { $0.id == sessionID }) else {
                throw AnnotationStoreError.sessionNotFound(sessionID)
            }
            var referenced = Set(session.annotations.compactMap(\.cropImagePath))
            if let path = session.rawFreezeImagePath { referenced.insert(path) }
            if let path = session.compositeImagePath { referenced.insert(path) }
            for frame in session.frames ?? [] {
                if let path = frame.rawImagePath { referenced.insert(path) }
                if let path = frame.compositeImagePath { referenced.insert(path) }
            }
            var published: [(path: String, backup: String?)] = []
            do {
                for (path, temp) in files.withLock({ $0 }) where referenced.contains(path) {
                    if Darwin.renamex_np(temp, path, UInt32(RENAME_EXCL)) == 0 {
                        published.append((path, nil))
                    } else {
                        var info = stat()
                        guard errno == EEXIST, Darwin.lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                              Darwin.renamex_np(temp, path, UInt32(RENAME_SWAP)) == 0 else {
                            throw SecurityFSError.ioFailed("Could not save the screenshot image at \(path).")
                        }
                        published.append((path, temp))
                    }
                }
                try save()
            } catch {
                for (path, backup) in published.reversed() {
                    if let backup { _ = Darwin.rename(backup, path) }
                    else { _ = Darwin.unlink(path) }
                }
                throw error
            }
        }
    }

    /// The pin and its crop are already durable. Attaching derived images must
    /// neither advance the agent cursor nor change the session's recency.
    /// The slow rendering and encoding happen entirely outside the store lock.
    /// Keep the queued session as `source` even when `renderedPins` contains
    /// newer badges drawn after encoding the raw image.
    @discardableResult
    public func cacheFrameImages(
        for source: AnnotationSession, frameID: String, pinID: String,
        rawPNG: Data?, compositePNG: Data?, compositeBounds: RectF?,
        markerColor: MarkerColor, renderedPins: [Annotation]? = nil
    ) throws -> Bool {
        guard let basis = source.frames?.first(where: { $0.id == frameID }) else { return false }
        let masks = source.imageRedactions(for: frameID)
        func fingerprint(_ session: AnnotationSession, frame: CaptureFrame, pins: [Annotation]? = nil) -> String {
            CaptureFrame.makeCompositeFingerprint(
                annotations: pins ?? session.annotations.filter { ($0.frameId ?? frameID) == frameID },
                markerColor: markerColor, windowBounds: frame.windowBounds ?? session.surface.windowBounds,
                webAreaFrame: frame.webAreaFrame
            )
        }
        let expected = fingerprint(source, frame: basis, pins: renderedPins)
        let images = prepareExportImages(for: source.id)
        let rawPath = try rawPNG.map {
            try images.stage($0, filename: masks.filename("freeze_\(source.id)_\(frameID).png"))
        }
        let compositePath = try compositePNG.map {
            try images.stage($0, filename: masks.filename("composite_\(source.id)_\(frameID).png"))
        }
        return try withStoreLock {
            var snapshot = try loadSnapshotLocked().snapshot
            guard let index = snapshot.sessions.firstIndex(where: { $0.id == source.id }) else { return false }
            var current = snapshot.sessions[index]
            guard var frames = current.frames, let i = frames.firstIndex(where: { $0.id == frameID }),
                  frames[i].isSameCapture(as: basis),
                  basis.hasSurvivingPin(from: source, in: current, preferredID: pinID),
                  current.imageRedactions(for: frameID).bounds == masks.bounds else { return false }

            // A reply can change the badge while the full frame is encoding.
            // The unannotated source is still useful even if the badge changed.
            var frame = frames[i]
            if let rawPath {
                frame.rawImagePath = rawPath
                if current.annotations.last?.frameId == frameID {
                    current.rawFreezeImagePath = frame.rawImagePath
                }
            }
            if let compositePath, fingerprint(current, frame: frame) == expected {
                frame.compositeImagePath = compositePath
                frame.compositeCropBounds = compositeBounds
                frame.compositeFingerprint = expected
                // Assign a token only when someone requests a composite. A
                // superseded render must not leave a second copy in the cache.
                frame.compositeClipId = nil
                if current.compositeImagePath == nil { current.compositeImagePath = frame.compositeImagePath }
            } else if let compositePath {
                // The old and new badges can have the same filename.
                images.discard(path: compositePath)
            }
            frames[i] = frame
            current.frames = frames
            guard current != snapshot.sessions[index] else {
                // A referenced image can be missing even if its path is unchanged.
                try images.publish(in: snapshot, store: self) {}
                return false
            }
            snapshot.sessions[index] = current
            try saveSnapshotLocked(snapshot, images: images)
            return true
        }
    }

    public func saveExportImage(_ data: Data, filename: String) throws -> String {
        let destPath = try exportImagePath(filename: filename)
        try SecurityFS.atomicWrite(data, to: destPath, mode: 0o600)
        return destPath
    }

    private func exportImagePath(filename: String) throws -> String {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              trimmed != ".",
              trimmed != "..",
              (trimmed as NSString).lastPathComponent == trimmed else {
            throw AnnotationStoreError.invalidFilename(filename)
        }

        try SecurityFS.ensureSecureDir(homeDir)
        try SecurityFS.ensureSecureDir(exportsDir)

        let destPath = (exportsDir as NSString).appendingPathComponent(trimmed)
        try SecurityFS.ensureNotSymlink(destPath)
        guard SecurityFS.isConfined(path: destPath, toRoots: [exportsDir]) else {
            throw SecurityFSError.unconfinedPath(destPath)
        }

        return destPath
    }

    @discardableResult
    public func pruneExpiredAndOrphans() throws -> Int {
        try withStoreLock {
            let now = Date()
            var loaded = try loadSnapshotLocked()
            let expiredRemoved = pruneExpiredSessionsLocked(&loaded.snapshot, now: now)
            if expiredRemoved > 0 || loaded.didQuarantine {
                if expiredRemoved > 0 {
                    loaded.snapshot.lastEventSeq &+= 1
                }
                loaded.snapshot.updatedAt = now
                try saveSnapshotLocked(loaded.snapshot)
                postStoreChangedNotification()
            }
            let orphansRemoved = pruneUnreferencedExportsLocked(for: loaded.snapshot)
            return expiredRemoved + orphansRemoved
        }
    }

    // MARK: - Internal Locking & Persistence

    private func withStoreLock<T>(wait: SecurityFS.LockWait = .blocking, _ body: () throws -> T) throws -> T {
        try SecurityFS.ensureSecureDir(homeDir)
        try SecurityFS.ensureSecureDir(exportsDir)
        return try SecurityFS.withLock(lockPath: lockFilePath, wait: wait, body)
    }

    private func mutateSnapshot<T>(
        pruneExports: Bool,
        images: ExportImages? = nil,
        wait: SecurityFS.LockWait = .blocking,
        _ body: (inout StoreSnapshot, Date, UInt64) throws -> T
    ) throws -> T {
        defer { images?.discard() }
        return try withStoreLock(wait: wait) {
            let now = Date()
            var loaded = try loadSnapshotLocked()
            let expiredCount = pruneExpiredSessionsLocked(&loaded.snapshot, now: now)
            let nextSeq = loaded.snapshot.lastEventSeq &+ 1
            let result = try body(&loaded.snapshot, now, nextSeq)

            loaded.snapshot.lastEventSeq = nextSeq
            loaded.snapshot.updatedAt = now
            try saveSnapshotLocked(loaded.snapshot, images: images)
            // A failed encode or rename must leave the old snapshot's images intact.
            if pruneExports || expiredCount > 0 {
                _ = pruneUnreferencedExportsLocked(for: loaded.snapshot)
            }
            postStoreChangedNotification()
            return result
        }
    }

    private static func decodeSnapshot(_ data: Data) throws -> StoreSnapshot {
        var decoded = try ReticleJSON.makeDecoder().decode(StoreSnapshot.self, from: data)
        // Never serve an unmasked historical asset through a fresh read.
        for i in decoded.sessions.indices { decoded.sessions[i].prepareImagePrivacy() }
        return decoded
    }

    private func loadSnapshotLocked() throws -> (snapshot: StoreSnapshot, didQuarantine: Bool) {
        // Check the file we actually opened. Reticle commits with rename, so
        // a same-size replacement with a preserved timestamp is still distinct.
        let fd = Darwin.open(storeFilePath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            cache.withLock { $0 = nil }
            if err == ENOENT { return (StoreSnapshot(), false) }
            if err == ELOOP { throw SecurityFSError.symlinkRejected(storeFilePath) }
            throw SecurityFSError.ioFailed("Cannot open \(storeFilePath): \(String(cString: strerror(err)))")
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw SecurityFSError.ioFailed("Expected a regular file at \(storeFilePath)")
        }
        if let previous = cache.withLock({ $0 }), previous.matches(info) {
            return (previous.snapshot, false)
        }
        cache.withLock { $0 = nil }

        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try file.readToEnd(), !data.isEmpty else {
            return (StoreSnapshot(), false)
        }

        do {
            let decoded = try Self.decodeSnapshot(data)
            let entry = CachedSnapshot(file: info, snapshot: decoded)
            cache.withLock { $0 = entry }
            return (decoded, false)
        } catch {
            let quarantinedPath = try quarantineCorruptStoreLocked()
            let message = "reticle: corrupt store.json quarantined to \(quarantinedPath) (\(error.localizedDescription))\n"
            if let errData = message.data(using: .utf8) {
                FileHandle.standardError.write(errData)
            }
            return (StoreSnapshot(), true)
        }
    }

    private func quarantineCorruptStoreLocked() throws -> String {
        let timestamp = Int(Date().timeIntervalSince1970)
        var candidate = "\(storeFilePath).corrupt.\(timestamp)"
        var suffix = 1
        while FileManager.default.fileExists(atPath: candidate) {
            candidate = "\(storeFilePath).corrupt.\(timestamp).\(suffix)"
            suffix += 1
        }
        if Darwin.rename(storeFilePath, candidate) != 0 {
            let err = errno
            throw SecurityFSError.ioFailed("Failed to quarantine corrupt store: \(String(cString: strerror(err)))")
        }
        _ = Darwin.chmod(candidate, 0o600)
        return candidate
    }

    private func saveSnapshotLocked(_ snapshot: StoreSnapshot, images: ExportImages? = nil) throws {
        let encoder = ReticleJSON.makeEncoder(prettyPrinted: true)
        let data = try encoder.encode(snapshot)
        func save() throws { try SecurityFS.atomicWrite(data, to: storeFilePath, mode: 0o600) }
        if let images { try images.publish(in: snapshot, store: self, save: save) }
        else { try save() }
        // Cache only decoded snapshots. Persisted timestamps have millisecond
        // precision, while a caller's in-memory values may differ.
        cache.withLock { $0 = nil }
    }

    @discardableResult
    private func pruneExpiredSessionsLocked(_ snapshot: inout StoreSnapshot, now: Date) -> Int {
        let maxAge = retentionDays * 86400.0
        let beforeCount = snapshot.sessions.count
        snapshot.sessions.removeAll { session in
            now.timeIntervalSince(session.updatedAt) > maxAge
        }
        return beforeCount - snapshot.sessions.count
    }

    @discardableResult
    private func pruneUnreferencedExportsLocked(for snapshot: StoreSnapshot) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: exportsDir) else {
            return 0
        }

        var referencedCanonicalPaths = Set<String>()
        func recordPath(_ path: String?) {
            guard let path, !path.isEmpty else { return }
            if let canonical = SecurityFS.canonicalizeResolvingExistingPrefix(SecurityFS.standardizeExpandedPath(path)) {
                referencedCanonicalPaths.insert(canonical)
            }
        }

        for session in snapshot.sessions {
            recordPath(session.compositeImagePath)
            recordPath(session.rawFreezeImagePath)
            for frame in session.frames ?? [] {
                recordPath(frame.rawImagePath)
                recordPath(frame.compositeImagePath)
            }
            for annotation in session.annotations {
                recordPath(annotation.cropImagePath)
            }
        }

        var removed = 0
        for name in entries where name.lowercased().hasSuffix(".png") {
            let fullPath = (exportsDir as NSString).appendingPathComponent(name)
            // A .png suffix alone must never authorize recursive deletion.
            var info = stat()
            guard Darwin.lstat(fullPath, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  SecurityFS.isConfined(path: fullPath, toRoots: [exportsDir]),
                  let canonical = SecurityFS.canonicalizeResolvingExistingPrefix(fullPath),
                  !referencedCanonicalPaths.contains(canonical) else { continue }
            if Darwin.unlink(fullPath) == 0 { removed += 1 }
        }
        return removed
    }

    private func postStoreChangedNotification() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let name = CFNotificationName(ReticleConstants.darwinStoreChangedNotification as CFString)
        CFNotificationCenterPostNotification(center, name, nil, nil, true)
    }
}

public extension Annotation {
    /// A crop's filename survives a move. A clip rendered before the move
    /// still contains the old pixels and must not be exported for this pin.
    func referencesSameCrop(as other: Annotation) -> Bool {
        id == other.id && sessionId == other.sessionId && cropImagePath != nil &&
        cropImagePath == other.cropImagePath && hasSameCropGeometry(as: other)
    }

    fileprivate func hasSameCropGeometry(as other: Annotation) -> Bool {
        frameId == other.frameId && pinNumber == other.pinNumber &&
        bounds == other.bounds && proposedBounds == other.proposedBounds &&
        kind == other.kind && layoutIntent == other.layoutIntent && textLineBounds == other.textLineBounds &&
        targets.elementsEqual(other.targets, by: { $0.screenRect == $1.screenRect })
    }
}

public extension CaptureFrame {
    /// A queued render replaces the jobs for earlier pins on the same frame.
    /// New pins may be drawn, but only an original pin can keep that job alive.
    func hasSurvivingPin(from source: AnnotationSession, in current: AnnotationSession, preferredID: String) -> Bool {
        func preferred(_ pin: Annotation) -> Bool { pin.id == preferredID && pin.frameId == id }
        if source.annotations.last(where: preferred) != nil, current.annotations.last(where: preferred) != nil {
            return true
        }
        let originalIDs = Set(source.annotations.compactMap { $0.frameId == id ? $0.id : nil })
        return current.annotations.contains { $0.frameId == id && originalIDs.contains($0.id) }
    }

    func isSameCapture(as other: CaptureFrame) -> Bool {
        id == other.id && contentHash == other.contentHash &&
        imageOriginPoints == other.imageOriginPoints && displayScale == other.displayScale &&
        ReticleJSON.matchingTimestamp(other.capturedAt, stored: capturedAt) == capturedAt
    }
}

extension StoreSnapshot {
    public func pendingAnnotations(includeAcknowledged: Bool = false) -> [(session: AnnotationSession, annotation: Annotation)] {
        var results: [(AnnotationSession, Annotation)] = []
        for session in sessions {
            for annotation in session.annotations {
                if annotation.status == .pending || (includeAcknowledged && annotation.status == .acknowledged) {
                    results.append((session, annotation))
                }
            }
        }
        return results
    }
}
