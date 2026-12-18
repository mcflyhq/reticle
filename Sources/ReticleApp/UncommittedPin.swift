import Foundation
import ReticleCore

/// One submission, reused for the immediate preview, the write and any retry.
/// Compare-and-clear after Copy also compares the exact message ID and date.
struct PinEdit: Sendable {
    enum Action: Sendable {
        case comment(String), reply(String), resolve, dismiss
    }

    let action: Action
    let message: ThreadMessage?
    private let date: Date
    private static let dismissal = "Dismissed by user"

    init(_ action: Action) {
        self.action = action
        date = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 * 1000).rounded() / 1000)
        let body: String
        switch action {
        case .comment:
            message = nil
            return
        case .reply(let text): body = text
        case .resolve: body = "Resolved in overlay"
        case .dismiss: body = "Dismissed: \(Self.dismissal)"
        }
        message = ThreadMessage(author: "user", body: body, createdAt: date)
    }

    func apply(to pin: inout Annotation) {
        if let message {
            guard !pin.thread.contains(where: { $0.id == message.id }) else { return }
            pin.thread.append(message)
        }
        switch action {
        case .comment(let text): pin.comment = text
        case .reply: break
        case .resolve:
            pin.status = .resolved
            pin.resolutionSummary = message?.body
        case .dismiss:
            pin.status = .dismissed
            pin.dismissalReason = Self.dismissal
        }
        pin.updatedAt = date
    }
}

/// Keep only the submitted note, its metadata and the masked crop on a
/// failed write. Never retain a full desktop capture for a retry.
struct UncommittedPin: Sendable {
    private(set) var pin: Annotation
    private let creation: AnnotationSession?
    private let crop: Data?
    private var edits: [PinEdit] = []
    var needsCreation: Bool { creation != nil }
    var notes: String {
        let includeComment = needsCreation || edits.contains { if case .comment = $0.action { true } else { false } }
        return ((includeComment ? [pin.comment] : []) + edits.compactMap(\.message?.body)).joined(separator: "\n\n")
    }

    init(_ pin: Annotation, in source: AnnotationSession, crop: Data?) {
        self.pin = pin
        var selection = SessionSyncPolicy.exportSelection(from: source, ids: [pin.id])
        selection.annotations = [pin]
        selection.invalidateComposites(affectedBy: [pin])
        selection.prepareImagePrivacy()
        self.creation = selection
        self.crop = crop
    }

    init(editing pin: Annotation) {
        self.pin = pin
        creation = nil
        crop = nil
    }

    mutating func append(_ edit: PinEdit) {
        edit.apply(to: &pin)
        edits.append(edit)
    }

    func applyEdits(to target: inout Annotation) {
        for edit in edits { edit.apply(to: &target) }
    }

    // An edit of a saved pin can never recreate a deleted pin. Apply just
    // the changed fields to the latest version under the store lock.
    private func commitEdits(store: AnnotationStore) throws {
        guard !edits.isEmpty else { return }
        try store.updateAnnotation(id: pin.id) { stored in
            guard stored.sessionId == pin.sessionId else { throw AnnotationStoreError.annotationNotFound(pin.id) }
            applyEdits(to: &stored)
        }
    }

    func commit(store: AnnotationStore, clips: ClipCache) throws {
        // An intervening session save may already have committed this pin.
        guard let session = creation else { return try commitEdits(store: store) }
        var recovered = session
        applyEdits(to: &recovered.annotations[0])
        if let stored = try store.getSession(id: session.id) {
            if stored.annotations.contains(where: { $0.id == pin.id }) { return try commitEdits(store: store) }
            recovered.mergeImagePrivacy(from: stored)
            recovered.prepareImagePrivacy()
        }
        let masks = recovered.imageRedactions(for: pin.frameId)
        let images = store.prepareExportImages(for: session.id)
        if let crop, masks.bounds == session.imageRedactions(for: pin.frameId).bounds {
            let name = masks.filename("crop_\(session.id)_\(pin.id).png")
            let path = try images.stage(crop, filename: name)
            recovered.annotations[0].cropImagePath = path
            recovered.annotations[0].clipId = try? clips.registerPNGData(crop).id
        }
        // upsert preserves replies and reconciles overlapping pin numbers.
        try store.upsertSession(recovered, images: images)
    }
}
