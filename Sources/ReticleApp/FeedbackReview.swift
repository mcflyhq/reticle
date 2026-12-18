import AppKit
import Observation
import ReticleCore
import SwiftUI

/// A review owns a snapshot. The clipboard and the preview use the same string
/// even if an agent updates a pin while the window is open.
@MainActor
@Observable
final class FeedbackReview {
    enum Format: String, CaseIterable {
        case notes = "Notes Only"
        case markdown = "Markdown"
    }

    enum Row: Hashable {
        case all
        case pin(String)
    }

    enum CopyResult { case copied, failed }

    struct MessageID: Hashable {
        let pin: String
        let message: String
    }

    private(set) var sessions: [AnnotationSession] = []
    private(set) var session: AnnotationSession?
    private(set) var selection: Set<Row> = [.all]
    private(set) var format: Format = .notes
    private(set) var pins: [Annotation] = []
    private(set) var conversations: [Annotation] = []
    private(set) var preview = ""
    private(set) var loading = false
    private(set) var notice: String?
    private(set) var copyResult: CopyResult?
    private(set) var find: SavedPinSearch?
    private(set) var openedPin: String?
    private(set) var reply: QuestionReply?
    private(set) var savedReply: MessageID?
    private var selectedImage: FeedbackImage.Request?
    private(set) var imagePreview: FeedbackImage.State?
    @ObservationIgnored private var imageStore: AnnotationStore?
    @ObservationIgnored private var imageTask: Task<Void, Never>?
    @ObservationIgnored private var confirmation: Task<Void, Never>?

    var canCopy: Bool { reply == nil && find == nil && !preview.isEmpty && !loading && notice == nil }
    var canFind: Bool { reply == nil && !sessions.isEmpty && !loading && notice == nil }
    var canReply: Bool { canFind && find == nil }
    var imageRequest: FeedbackImage.Request? { canCopy ? selectedImage : nil }

    var hasShortNote: Bool {
        format == .notes && pins.count == 1 && preview.utf8.count <= 96 && !preview.contains("\n")
    }

    var copyTitle: String { pins.count == 1 ? "Copy 1 pin" : "Copy \(pins.count) pins" }

    func reload(from store: AnnotationStore, preservingReview: Bool = false) async {
        guard !loading, reply == nil else { return }
        closeImage()
        endFind()
        loading = true
        defer { loading = false }
        let initialID = session?.id
        let initialSelection = selection
        let initialFormat = format
        do {
            let loaded = try await Self.read(from: store)
            guard !Task.isCancelled else { return }
            imageStore = store
            let changed = initialID != session?.id || initialSelection != selection || initialFormat != format
            receive(loaded, preservingReview: preservingReview || changed)
        } catch {
            guard !Task.isCancelled else { return }
            notice = "Couldn’t read the saved feedback. Try reloading."
        }
    }

    nonisolated private static func read(from store: AnnotationStore) async throws -> [AnnotationSession] {
        try await availableSessions(in: store.readSnapshotForReview())
    }

    nonisolated static func availableSessions(in snapshot: StoreSnapshot) -> [AnnotationSession] {
        snapshot.sessions.compactMap { original in
            var session = original
            // A dismissed secure field can still affect a neighboring pin.
            session.prepareImagePrivacy()
            session.annotations.removeAll { $0.status == .dismissed }
            guard !session.annotations.isEmpty else { return nil }
            // Legacy captures can carry stale AX labels or values. Keep the
            // reviewer's own note and replies, never the secure field contents.
            for i in session.annotations.indices where session.annotations[i].hasSecureContext {
                session.annotations[i].targets = []
                session.annotations[i].quotedText = ReticleConstants.redactedSecureFieldValue
                session.annotations[i].nearbyText = nil
            }
            if session.annotations.count != original.annotations.count { session.omitComposites() }
            session.annotations.sort { $0.pinNumber < $1.pinNumber }
            return session
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    func receive(_ loaded: [AnnotationSession], preservingReview: Bool = false) {
        guard reply == nil else { return }
        closeImage()
        endFind()
        let previous = session
        let current = loaded.first { $0.id == previous?.id }
        if preservingReview, let previous, previous != current {
            notice = "This session changed. Reload before copying or replying."
            return
        }
        notice = nil
        sessions = loaded
        if let current {
            if preservingReview, current == previous { return }
            session = current
            if !selection.contains(.all) {
                selection.formIntersection(current.annotations.map { .pin($0.id) })
            }
            rebuildPreview()
        } else {
            // Losing a session or the last selected pin must never broaden a
            // selection to every pin in this or another session.
            session = loaded.first
            format = .notes
            selection = previous == nil ? [.all] : []
            rebuildPreview()
        }
    }

    func beginFind() {
        guard canFind, find == nil else { return }
        closeImage()
        openedPin = nil
        find = SavedPinSearch(sessions: sessions)
    }

    fileprivate func previewFind(_ query: String) {
        find = SavedPinSearch(sessions: sessions, previewQuery: query)
    }

    func endFind() {
        find?.cancel()
        find = nil
    }

    func open(_ hit: SavedPinSearch.Hit, in search: SavedPinSearch) {
        // Offsets belong to exactly one immutable snapshot. Reject a late
        // click after reload, a query edit, or ambiguous IDs in a damaged store.
        guard search === find, canFind, search.hits.contains(where: { $0.id == hit.id }) else { return }
        let next = sessions[hit.id.session]
        let pin = next.annotations[hit.id.pin]
        guard pin.status != .dismissed,
              !next.annotations.indices.contains(where: { $0 != hit.id.pin && next.annotations[$0].id == pin.id })
        else { return }
        if session?.id != next.id { format = .notes }
        session = next
        selection = [.pin(pin.id)]
        openedPin = pin.id
        endFind()
        rebuildPreview()
    }

    func chooseSession(_ id: String) {
        guard reply == nil, id != session?.id, let next = sessions.first(where: { $0.id == id }) else { return }
        session = next
        format = .notes
        selection = [.all]
        rebuildPreview()
    }

    func stepSession(by offset: Int) {
        guard let position = sessions.firstIndex(where: { $0.id == session?.id }),
              sessions.indices.contains(position + offset) else { return }
        chooseSession(sessions[position + offset].id)
    }

    func select(_ rows: Set<Row>) {
        guard reply == nil else { return }
        var next = rows
        if next.count > 1, next.contains(.all) {
            if selection.contains(.all) { next.remove(.all) } else { next = [.all] }
        }
        guard next != selection else { return }
        selection = next
        rebuildPreview()
    }

    func chooseFormat(_ next: Format) {
        guard reply == nil, next != format else { return }
        format = next
        rebuildPreview()
    }

    private func rebuildPreview() {
        closeImage()
        selectedImage = nil
        confirmation?.cancel()
        copyResult = nil
        savedReply = nil
        pins = session?.annotations.filter { selection.contains(.all) || selection.contains(.pin($0.id)) } ?? []
        conversations = pins.filter { !$0.thread.isEmpty || $0.resolutionSummary?.isEmpty == false }
        guard var export = session, !pins.isEmpty else {
            preview = ""
            return
        }
        if let imageStore, pins.count == 1, let pin = pins.first, selection == [.pin(pin.id)],
           sessions.lazy.filter({ $0.id == export.id }).count == 1 {
            selectedImage = .init(store: imageStore, session: export, pin: pin)
        }
        switch format {
        case .notes:
            preview = pins.map { "#\($0.pinNumber) \($0.comment)" }.joined(separator: "\n\n")
        case .markdown:
            if !selection.contains(.all) || pins.count != export.annotations.count {
                export.omitComposites()
                let frames = Set(pins.compactMap(\.frameId))
                export.frames?.removeAll { !frames.contains($0.id) }
            }
            export.annotations = pins
            // Path mode only formats existing references. It never resolves a
            // clip, opens an image, or generates a new export.
            preview = MarkdownExporter.export(session: export, options: .init(assetMode: .path))
        }
    }

    @discardableResult
    func toggleImage(_ request: FeedbackImage.Request) -> Task<Void, Never>? {
        guard request === imageRequest else { return nil }
        if imagePreview != nil {
            closeImage()
            return nil
        }
        imagePreview = .loading
        imageTask = Task { [weak self] in
            let image = await request.load()
            guard !Task.isCancelled, let self, request === self.imageRequest else { return }
            self.imagePreview = image.map(FeedbackImage.State.ready) ?? .unavailable
            self.imageTask = nil
        }
        return imageTask
    }

    func closeImage() {
        imageTask?.cancel()
        imageTask = nil
        imagePreview = nil
    }

    func beginReply(to pin: Annotation) {
        // A late click must never target a different question, even when two
        // sessions use the same pin ID or a saved file has ambiguous IDs.
        guard canReply, let session, pin.sessionId == session.id,
              let question = pin.openQuestion,
              sessions.lazy.filter({ $0.id == session.id }).count == 1,
              pins.lazy.filter({ $0.id == pin.id }).count == 1,
              pins.contains(pin) else { return }
        closeImage()
        reply = QuestionReply(pin: pin, question: question)
    }

    func cancelReply() {
        guard let reply, !reply.sending else { return }
        if reply.text.isEmpty {
            discardReply()
        } else {
            reply.confirmingDiscard.toggle()
        }
    }

    func discardReply() {
        guard let reply, !reply.sending, reply.text.isEmpty || reply.confirmingDiscard else { return }
        if reply.failure == .stale { notice = "This question changed. Reload to see the latest feedback." }
        self.reply = nil
    }

    @discardableResult
    func sendReply(to store: AnnotationStore) -> Task<Void, Never>? {
        guard let reply, reply.canSend else { return nil }
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        reply.sending = true
        reply.failure = nil
        // The write belongs to the review, even if a hotkey closes its
        // window while the store is waiting for the lock.
        return Task {
            defer { reply.sending = false }
            do {
                let commit = try await store.answerQuestion(
                    sessionID: reply.pin.sessionId, annotationID: reply.pin.id,
                    questionID: reply.question.id, body: text
                )
                // The store rounds timestamps to milliseconds. Read the
                // durable snapshot so reopening an unchanged review won't
                // report the higher-precision commit as an external edit.
                let loaded = try? await Self.read(from: store)
                receiveAnswer(in: loaded, pin: commit.annotation, fallback: commit.session)
            } catch AnnotationStore.AnswerError.staleQuestion {
                reply.failure = .stale
            } catch AnnotationStore.AnswerError.busy {
                reply.failure = .busy
            } catch {
                reply.failure = .write
            }
        }
    }

    fileprivate func receiveAnswer(in loaded: [AnnotationSession]?, pin: Annotation, fallback: AnnotationSession) {
        // If a new pin appeared during composition, All Pins meant the set
        // the reviewer saw. Do not include that new pin or its composite.
        let reviewed = Set(pins.map(\.id))
        let current = loaded?.first { $0.id == pin.sessionId }
        let message = pin.thread.last
        let confirmed = current?.annotations.first { $0.id == pin.id }?.thread.contains { $0.id == message?.id } == true
        let updated = confirmed ? loaded ?? [] : Self.availableSessions(in: .init(sessions: [fallback]))
            + sessions.filter { $0.id != pin.sessionId }
        let fresh = updated.first { $0.id == pin.sessionId }
        if selection == [.all], fresh?.annotations.contains(where: { !reviewed.contains($0.id) }) == true {
            selection = Set(reviewed.map(Row.pin))
        }
        reply = nil
        receive(updated)
        if let message { savedReply = .init(pin: pin.id, message: message.id) }
        // A read failure after a successful commit must never invite a retry.
        if !confirmed { notice = "Reply saved. Reload to see the latest feedback." }
    }

    func copy(to board: NSPasteboard) {
        guard canCopy else { return }
        confirmation?.cancel()
        board.clearContents()
        guard board.setString(preview, forType: .string) else {
            copyResult = .failed
            return
        }
        copyResult = .copied
        confirmation = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.copyResult = nil
        }
    }
}

@MainActor
@Observable
final class QuestionReply {
    enum Failure: String {
        case stale = "This question changed. Cancel and reload to see the latest feedback."
        case busy = "Saved feedback is busy. Try sending again."
        case write = "Couldn’t save your reply. Try sending again."
    }

    let pin: Annotation
    let question: ThreadMessage
    var text = "" { didSet { copyResult = nil } }
    fileprivate(set) var sending = false
    fileprivate(set) var confirmingDiscard = false
    fileprivate(set) var failure: Failure?
    private(set) var copyResult: FeedbackReview.CopyResult?

    init(pin: Annotation, question: ThreadMessage) {
        self.pin = pin
        self.question = question
    }

    var canSend: Bool {
        !sending && !confirmingDiscard && failure != .stale && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func copyDraft(to board: NSPasteboard) {
        guard failure == .stale, !text.isEmpty else { return }
        board.clearContents()
        copyResult = board.setString(text, forType: .string) ? .copied : .failed
    }
}

extension Annotation {
    var openQuestion: ThreadMessage? {
        guard !sessionId.isEmpty, !id.isEmpty, status == .pending || status == .acknowledged,
              let last = thread.last, !last.id.isEmpty, last.author == "agent", last.needsClarification,
              !thread.dropLast().contains(where: { $0.id == last.id }) else { return nil }
        return last
    }

    fileprivate var hasSecureContext: Bool {
        quotedText == ReticleConstants.redactedSecureFieldValue || targets.contains(where: \.isSecureField)
    }
}

extension AnnotationSession {
    var reviewTitle: String {
        let app = surface.appName
        guard !title.isEmpty else { return app }
        guard !app.isEmpty, title != app, !title.hasPrefix(app + " · ") else { return title }
        return app + " · " + title
    }

    /// A full composite may reveal pins that the reviewer deliberately omitted.
    fileprivate mutating func omitComposites() {
        compositeImagePath = nil
        for index in frames?.indices ?? 0..<0 {
            frames?[index].compositeImagePath = nil
        }
    }
}

/// Exists only while Find is open. Hits point into the existing read-only
/// snapshot, so neither typing nor moving the cursor builds a clipboard export.
@MainActor
@Observable
final class SavedPinSearch {
    struct Hit: Identifiable, Sendable {
        struct ID: Hashable, Sendable {
            let session: Int
            let pin: Int
        }
        enum Field: String, Sendable {
            case note, session
            case title = "Title", control = "Control", selector = "Selector", identifier = "Identifier"
            case reply = "Agent reply", user = "Your reply", resolution = "Resolution"
        }
        let id: ID
        let field: Field
        let text: String
        let range: Range<String.Index>?

        /// Clip around the actual match, even for a long selector or a reply
        /// with many paragraphs. Do not feed untrusted strings to Markdown.
        var excerpt: AttributedString {
            guard let range else { return AttributedString(Self.line(text.prefix(100))) }
            let before = text[..<range.lowerBound].suffix(12)
            let after = text[range.upperBound...].prefix(80)
            var highlight = AttributedString(Self.line(text[range].prefix(80)))
            highlight.foregroundColor = Color(red: 0.62, green: 0.82, blue: 1)
            highlight.inlinePresentationIntent = .stronglyEmphasized
            return AttributedString((before.startIndex == text.startIndex ? "" : "…") + Self.line(before))
                + highlight + AttributedString(Self.line(after) + (after.endIndex == text.endIndex ? "" : "…"))
        }

        static func line(_ text: Substring) -> String {
            String(text.map { $0.isWhitespace ? " " : $0 })
        }
    }

    let sessions: [AnnotationSession]
    private(set) var query = ""
    private(set) var hits: [Hit] = []
    private(set) var cursor = 0
    private(set) var searching = false
    var focusRequest = 0
    var current: Hit? { hits.indices.contains(cursor) ? hits[cursor] : nil }
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pendingOpen: ((Hit) -> Void)?

    init(sessions: [AnnotationSession], previewQuery: String = "") {
        self.sessions = sessions
        query = previewQuery
        hits = Self.matches(previewQuery, in: sessions)
    }

    func update(_ text: String) {
        guard text != query else { return }
        query = text
        cursor = 0
        cancel()
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else {
            display(Self.matches("", in: sessions))
            return
        }
        hits = []
        searching = true
        task = Task.detached(priority: .userInitiated) { [weak self, sessions] in
            let result = Self.matches(term, in: sessions)
            await self?.display(result)
        }
    }

    private func display(_ result: [Hit]) {
        guard !Task.isCancelled else { return }
        hits = result
        searching = false
        let action = pendingOpen
        pendingOpen = nil
        if let current { action?(current) }
    }

    /// A fast Return applies to the query that was actually submitted.
    func submit(_ open: @escaping (Hit) -> Void) {
        if searching { pendingOpen = open }
        else if let current { open(current) }
    }

    func cancel() {
        task?.cancel()
        pendingOpen = nil
    }

    func move(by delta: Int) {
        if hits.indices.contains(cursor + delta) { cursor += delta }
    }

    nonisolated static func matches(_ term: String, in sessions: [AnnotationSession]) -> [Hit] {
        typealias Match = (Hit.Field, String, Range<String.Index>?)
        let asciiTerm = term.utf8.allSatisfy { $0 < 128 } ? term.lowercased() : nil
        func match(_ field: Hit.Field, _ text: String?) -> Match? {
            guard let text else { return nil }
            // Short ASCII notes and selectors account for most misses. Avoid
            // a Unicode collation pass on those, never fold a whole long reply.
            if let asciiTerm, text.utf8.count <= 4096, text.utf8.count == text.utf16.count,
               text.lowercased().range(of: asciiTerm, options: .literal) == nil { return nil }
            guard let range = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
            else { return nil }
            return (field, text, range)
        }
        func matchPin(_ pin: Annotation) -> Match? {
            if let note = match(.note, pin.comment) { return note }
            if !pin.hasSecureContext {
                for target in pin.targets {
                    if Task.isCancelled { return nil }
                    if let hit = match(.control, target.label) ?? match(.control, target.title)
                        ?? match(.identifier, target.identifier) ?? match(.selector, target.cssSelector) { return hit }
                }
            }
            if let resolution = match(.resolution, pin.resolutionSummary) { return resolution }
            for message in pin.thread.reversed() {
                if Task.isCancelled { return nil }
                if let hit = match(message.author == "user" ? .user : .reply, message.body) { return hit }
            }
            return nil
        }
        var hits: [Hit] = []
        for (s, session) in sessions.enumerated() {
            if Task.isCancelled { return [] }
            let common = term.isEmpty ? nil : match(.session, session.reviewTitle)
                ?? match(.title, session.surface.windowTitle) ?? match(.title, session.surface.web?.pageTitle)
            for (p, pin) in session.annotations.enumerated() where pin.status != .dismissed {
                if Task.isCancelled { return [] }
                let candidate: Match? = term.isEmpty ? (.note, pin.comment, nil) : common ?? matchPin(pin)
                guard let (field, text, range) = candidate else { continue }
                hits.append(Hit(id: .init(session: s, pin: p), field: field, text: text, range: range))
                // Empty Find is an instant list of recent pins. A real query
                // always reaches the entire history, including the oldest pin.
                if term.isEmpty && hits.count == 50 { return hits }
            }
        }
        return hits
    }
}

@MainActor
final class FeedbackReviewController: NSObject, NSWindowDelegate {
    private let store: AnnotationStore
    private let pasteboard: NSPasteboard
    private var window: ReviewWindow?
    private var suspended: FeedbackReview?
    private var readTask: Task<Void, Never>?

    init(store: AnnotationStore, pasteboard: NSPasteboard = .general) {
        self.store = store
        self.pasteboard = pasteboard
    }

    func show() {
        let existing = window != nil
        let win = reviewWindow()
        if !existing { win.center() }
        load(win.model, preservingReview: win.model.session != nil)
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
    }

    func reviewWindow(preview: Bool = false) -> ReviewWindow {
        if let window { return window }
        let win = ReviewWindow(model: suspended ?? FeedbackReview(), preview: preview)
        suspended = nil
        win.delegate = self
        win.reload = { [weak self, weak win] in
            guard let win else { return }
            self?.load(win.model, preservingReview: false)
        }
        win.copyPreview = { [weak win, pasteboard] in win?.model.copy(to: pasteboard) }
        win.sendReply = { [weak win, store] in win?.model.sendReply(to: store) }
        win.copyDraft = { [weak win, pasteboard] in win?.model.reply?.copyDraft(to: pasteboard) }
        window = win
        return win
    }

    func close() { window?.close() }

    var updateActivity: ReticleUpdater.Activity {
        if let reply = (window?.model ?? suspended)?.reply, reply.sending || !reply.text.isEmpty {
            return .reply
        }
        return window == nil ? .idle : .viewing
    }

    func shouldAllowTermination() -> Bool {
        guard let reply = (window?.model ?? suspended)?.reply, !reply.text.isEmpty else { return true }
        show()
        guard !reply.sending else { return false }
        let alert = NSAlert()
        alert.messageText = "Discard your reply to pin \(reply.pin.pinNumber)?"
        alert.informativeText = "Your reply hasn’t been sent. Quitting will discard it."
        alert.addButton(withTitle: "Keep Writing")
        alert.addButton(withTitle: "Quit and Discard").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func load(_ model: FeedbackReview, preservingReview: Bool) {
        guard readTask == nil, model.reply == nil else { return }
        readTask = Task { [weak self, store] in
            await model.reload(from: store, preservingReview: preservingReview)
            if !Task.isCancelled { self?.readTask = nil }
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        window.model.endFind()
        // Starting a capture also closes Review. Restore this exact question
        // and its unsent text on return without writing drafts to the store.
        if let reply = window.model.reply, !reply.text.isEmpty {
            reply.confirmingDiscard = false
            suspended = window.model
        }
        readTask?.cancel()
        readTask = nil
        self.window = nil
    }
}

/// The menu bar app has no global Edit or Window menu. Handle shortcuts only
/// while this window is key so they never intercept events in the target app.
@MainActor
final class ReviewWindow: NSWindow {
    static let minimum = NSSize(width: 664, height: 440)
    static let standard = NSSize(width: 800, height: 532)
    let model: FeedbackReview
    var reload: () -> Void = {}
    var copyPreview: () -> Void = {}
    var sendReply: () -> Void = {}
    var copyDraft: () -> Void = {}
    private let preview: Bool
    override var backingScaleFactor: CGFloat { preview ? 2 : super.backingScaleFactor }

    init(model: FeedbackReview, size: NSSize = standard, preview: Bool = false) {
        self.model = model
        self.preview = preview
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .resizable, .miniaturizable, .closable],
            backing: .buffered, defer: false
        )
        isReleasedWhenClosed = false
        isRestorable = false
        title = "Review Feedback"
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = NSColor(white: 0.115, alpha: 1)
        titlebarAppearsTransparent = true
        contentMinSize = Self.minimum
        let view = ReviewPane(model: model, reload: { [weak self] in self?.reload() },
                              copyPreview: { [weak self] in self?.copyPreview() },
                              sendReply: { [weak self] in self?.sendReply() },
                              copyDraft: { [weak self] in self?.copyDraft() })
            .environment(\.locale, preview ? Locale(identifier: "en_US") : .autoupdatingCurrent)
            .environment(\.timeZone, preview ? .gmt : .autoupdatingCurrent)
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view.transformEnvironment(\.displayScale) { if preview { $0 = 2 } })
        host.sizingOptions = []
        contentView = host
        setContentSize(size)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command, event.keyCode == 36 || event.keyCode == 76 || key == "\r" {
            guard !event.isARepeat, (firstResponder as? NSTextView)?.hasMarkedText() != true else { return true }
            if let reply = model.reply {
                if reply.canSend { sendReply() }
            } else if model.canReply {
                let questions = model.conversations.filter { $0.openQuestion != nil }
                if questions.count == 1, let pin = questions.first { model.beginReply(to: pin) }
            }
            return true
        }
        if flags == .command, key == "f" {
            if let find = model.find {
                if let editor = firstResponder as? NSTextView { editor.selectAll(nil) }
                else { find.focusRequest += 1 }
            } else {
                model.beginFind()
            }
            return true
        }
        if model.find != nil || model.reply != nil {
            // The menu bar app has no Edit menu. Route editing to the field
            // editor and keep the obscured preview out of the responder chain.
            let editor = firstResponder as? NSTextView
            if let reply = model.reply, flags.contains(.command), reply.sending || reply.confirmingDiscard { return true }
            if flags == [.command, .shift], key == "z" { editor?.undoManager?.redo(); return true }
            if flags == .command {
                switch key {
                case "a": editor?.selectAll(nil)
                case "c": editor?.copy(nil)
                case "x": editor?.cut(nil)
                case "v": editor?.paste(nil)
                case "z": editor?.undoManager?.undo()
                case "w": performClose(nil)
                case "r": if model.reply == nil { reload() }
                default: return super.performKeyEquivalent(with: event)
                }
                return true
            }
        }
        guard flags == .command else { return super.performKeyEquivalent(with: event) }
        switch key {
        case "w": performClose(nil)
        case "r": reload()
        case "a": model.select([.all])
        case "c": copyPreview()
        case "1": model.chooseFormat(.notes)
        case "2": model.chooseFormat(.markdown)
        case "[": model.stepSession(by: 1)
        case "]": model.stepSession(by: -1)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    // Let Space activate a focused button or edit text normally.
    private var acceptsImageShortcut: Bool {
        firstResponder === self || firstResponder === contentView || firstResponder is NSTableView
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           (firstResponder as? NSTextView)?.hasMarkedText() != true {
            switch event.keyCode {
            case 49 where acceptsImageShortcut:
                guard let request = model.imageRequest else { break }
                if !event.isARepeat { model.toggleImage(request) }
                return
            case 53 where model.find != nil || model.reply != nil || model.imagePreview != nil || event.isARepeat:
                if !event.isARepeat { cancelOperation(nil) }
                return
            case 125 where model.find != nil: model.find?.move(by: 1); return
            case 126 where model.find != nil: model.find?.move(by: -1); return
            default: break
            }
        }
        super.sendEvent(event)
    }

    override func close() {
        model.closeImage()
        super.close()
    }

    override func cancelOperation(_ sender: Any?) {
        if model.imagePreview != nil {
            model.closeImage()
            return
        }
        if model.reply != nil {
            model.cancelReply()
            return
        }
        guard let find = model.find else { performClose(sender); return }
        if find.query.isEmpty { model.endFind() }
        else { find.update("") }
    }
}

extension FeedbackReviewController {
    /// Exercise the actual AppKit controls and SwiftUI layout offscreen. No
    /// store, pasteboard, capture pipeline or user window participates.
    static func renderPreview(to url: URL, state: String) throws {
        let image = try previewBitmap(state: state)
        guard let data = image.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url, options: .atomic)
    }

    static func previewBitmap(state: String) throws -> NSBitmapImageRep {
        guard ["notes", "markdown", "empty", "thread", "compact", "compact-markdown",
               "find", "compact-find", "find-empty", "questions", "reply", "compact-reply",
               "reply-thread", "compact-stale", "compact-discard", "answered"].contains(state) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let size = state.hasPrefix("compact") ? ReviewWindow.minimum : ReviewWindow.standard
        let win = ReviewWindow(model: sampleReview(state: state), size: size, preview: true)
        defer { win.close() }
        return try ScreenshotEditorController.bitmap(of: win)
    }

    // The Xcode canvas and offscreen layout tests use the same in-memory pins.
    static func sampleReview(state: String, answer: String? = nil) -> FeedbackReview {
        let model = FeedbackReview()
        if state.contains("find") {
            let team = sampleSession(longThread: false)
            let date = team.createdAt.addingTimeInterval(-86_400)
            let older = AnnotationSession(
                id: "settings", title: "Fieldwork · Workspace settings",
                surface: team.surface, annotations: [
                    .init(pinNumber: 2, sessionId: "settings", kind: .element,
                          comment: "Match the primary action on the team page.", bounds: .zero,
                          targets: [.init(title: "Invite members")]),
                    .init(pinNumber: 4, sessionId: "settings", kind: .region,
                          comment: "Can editors add teammates?", bounds: .zero,
                          thread: [.init(author: "agent", body: "Editors can invite new members now.")]),
                    .init(pinNumber: 5, sessionId: "settings", kind: .element,
                          comment: "Move the link below the permissions table.", bounds: .zero,
                          targets: [.init(cssSelector: "#invite-link")])
                ], createdAt: date, updatedAt: date
            )
            model.receive([team, older])
            model.previewFind(state == "find-empty" ? "checkout" : "invite")
        } else if state != "empty" {
            var team = sampleSession(longThread: state.hasSuffix("thread"))
            if state == "questions" {
                team.annotations[1].thread = [.init(author: "agent", body: "Should everyone see this link?",
                                                    createdAt: team.createdAt.addingTimeInterval(120), needsClarification: true)]
            } else if state == "reply-thread" {
                team.annotations[0].thread.append(.init(author: "agent", body: "Should Escape clear the email field?",
                                                       createdAt: team.createdAt.addingTimeInterval(660), needsClarification: true))
            }
            model.receive([team])
            if state.hasSuffix("markdown") { model.chooseFormat(.markdown) }
            if state == "thread" { model.select([.pin("ann_1")]) }
            let text = answer ?? "Yes, keep the current width.\nAlign the labels on their first baseline."
            if state.contains("reply") || state == "compact-stale" || state == "compact-discard" {
                model.beginReply(to: team.annotations[0])
                if state != "compact-reply" && state != "reply-thread" { model.reply?.text = text }
                if state == "compact-stale" { model.reply?.failure = .stale }
                if state == "compact-discard" { model.cancelReply() }
            } else if state == "answered" {
                team.annotations[0].thread.append(.init(author: "user", body: text, createdAt: team.createdAt.addingTimeInterval(120)))
                model.receiveAnswer(in: [team], pin: team.annotations[0], fallback: team)
            }
        }
        return model
    }

    private static func sampleSession(longThread: Bool) -> AnnotationSession {
        let date = Date(timeIntervalSince1970: 1_797_242_400)
        var messages = [
            ThreadMessage(id: "a", author: "agent", body: "Should the button stay the same width?",
                          createdAt: date.addingTimeInterval(60), needsClarification: true),
        ]
        if longThread {
            let exchange = [
                "Yes. Keep the width and match the field height.",
                "The button and field are both 30 points tall. I also aligned the labels on their first baseline.",
                "What happens at the smallest window size?",
                "The field shrinks first. The button keeps its width, even with a long email address.",
                "Does that hold for other languages?",
                "I checked German and French. The button grows with its label without changing height.",
                "Please keep the existing keyboard behavior too.",
                "Return still sends an invitation from the field, and Tab moves focus to Invite."
            ]
            for (index, body) in exchange.enumerated() {
                messages.append(ThreadMessage(
                    id: "m\(index)", author: index.isMultiple(of: 2) ? "user" : "agent",
                    body: body, createdAt: date.addingTimeInterval(Double(120 + index * 60))
                ))
            }
        }
        let resolution = "The list now shows the owner first, followed by editors."
        let pins = [
            Annotation(id: "ann_1", pinNumber: 1, sessionId: "ses_team", kind: .region, status: .acknowledged,
                       comment: "Make the Invite button as tall as the email field.",
                       bounds: RectF(x: 670, y: 147, width: 92, height: 34),
                       cropImagePath: "/Example/exports/crop_ses_team_ann_1.png", thread: messages, createdAt: date),
            Annotation(id: "ann_2", pinNumber: 2, sessionId: "ses_team", kind: .region,
                       comment: "Show the invitation link below the email field.",
                       bounds: RectF(x: 72, y: 188, width: 545, height: 34)),
            Annotation(id: "ann_3", pinNumber: 3, sessionId: "ses_team", kind: .region, status: .resolved,
                       comment: "Keep the team owner at the top of the list.",
                       bounds: RectF(x: 72, y: 223, width: 684, height: 36),
                       thread: [ThreadMessage(id: "b", author: "agent", body: resolution,
                                              createdAt: date.addingTimeInterval(180))],
                       resolutionSummary: resolution)
        ]
        return AnnotationSession(id: "ses_team", title: "Fieldwork · Team access",
                                 surface: .init(surfaceKind: .nativeMacOS, appName: "Fieldwork", windowTitle: "Team access"),
                                 annotations: pins, createdAt: date, updatedAt: date)
    }
}
