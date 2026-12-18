import AppKit
import ReticleCore
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class FeedbackReviewTests: XCTestCase {
    private func session(id: String = "team", at time: TimeInterval = 100) -> AnnotationSession {
        let date = Date(timeIntervalSince1970: time)
        let rect = RectF(x: 30, y: 40, width: 80, height: 24)
        let first = Annotation(
            id: "one", pinNumber: 1, sessionId: id, kind: .element, status: .acknowledged,
            comment: "Match **height**.\nKeep the width.", quotedText: "private quote", nearbyText: ["private OCR"],
            bounds: rect, targets: [.init(role: "AXButton", identifier: "private-id", title: "Invite")],
            cropImagePath: "/fixture/exports/one.png", clipId: 123, frameId: "f",
            thread: [.init(id: "reply", author: "agent", body: "Which height?", needsClarification: true)]
        )
        var dismissed = first
        dismissed.id = "gone"
        dismissed.pinNumber = 2
        dismissed.status = .dismissed
        dismissed.comment = "Dismissed text"
        let resolved = Annotation(
            id: "three", pinNumber: 3, sessionId: id, kind: .region, status: .resolved,
            comment: "L’été à 東京.", bounds: rect, cropImagePath: "/fixture/exports/three.png",
            frameId: "f", resolutionSummary: "Adjusted spacing"
        )
        return AnnotationSession(
            id: id, title: "Confidential session", surface: .init(surfaceKind: .nativeMacOS, appName: "Private app"),
            compositeImagePath: "/fixture/exports/combined.png", rawFreezeImagePath: "/fixture/raw.png",
            frames: [.init(id: "f", compositeImagePath: "/fixture/exports/frame.png")],
            annotations: [resolved, dismissed, first], createdAt: date, updatedAt: date
        )
    }

    @MainActor
    func testNotesAndMarkdownCopyExactlyWhatWasPreviewed() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let review = FeedbackReview()
        let input = session()
        review.receive(FeedbackReview.availableSessions(in: .init(sessions: [input])))
        XCTAssertEqual(review.format, .notes)
        XCTAssertEqual(review.preview, "#1 Match **height**.\nKeep the width.\n\n#3 L’été à 東京.")
        XCTAssertEqual(review.conversations.map(\.id), ["one", "three"])
        let text = review.preview
        review.copy(to: board)
        XCTAssertEqual(review.copyResult, .copied)
        XCTAssertEqual(board.string(forType: .string), text)
        XCTAssertNil(board.data(forType: .png))
        XCTAssertNil(board.data(forType: .fileURL))

        review.chooseFormat(.markdown)
        XCTAssertNil(review.copyResult)
        XCTAssertTrue(review.preview.contains("private OCR"))
        XCTAssertTrue(review.preview.contains("Which height?"))
        XCTAssertTrue(review.preview.contains("Adjusted spacing"))
        XCTAssertTrue(review.preview.contains("/fixture/exports/one.png"))
        XCTAssertFalse(review.preview.contains("Dismissed text"))
        XCTAssertFalse(review.preview.contains("combined.png"))
        XCTAssertFalse(review.preview.contains("frame.png"))
        XCTAssertFalse(review.preview.contains("raw.png"))
        review.select([.pin("three")])
        XCTAssertTrue(review.preview.contains("three.png"))
        XCTAssertFalse(review.preview.contains("one.png"))
        XCTAssertFalse(review.preview.contains("Which height?"))
        review.copy(to: board)
        XCTAssertEqual(board.string(forType: .string), review.preview)
        let copied = review.preview
        review.select([])
        XCTAssertFalse(review.canCopy)
        review.copy(to: board)
        XCTAssertEqual(board.string(forType: .string), copied)
    }

    @MainActor
    func testReviewUsesIsolatedStoreWithoutWritingOrQuarantining() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AnnotationStore(homeDir: root.path, environment: [:])
        let model = FeedbackReview()
        await model.reload(from: store)
        XCTAssertFalse(model.canCopy)
        XCTAssertNil(model.notice)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let url = URL(fileURLWithPath: store.storeFilePath)
        try Data("malformed".utf8).write(to: url)
        await model.reload(from: store)
        XCTAssertNotNil(model.notice)
        XCTAssertEqual(try Data(contentsOf: url), Data("malformed".utf8))
        let contents = try ReticleJSON.makeEncoder().encode(StoreSnapshot(sessions: [session()]))
        try contents.write(to: url, options: .atomic)
        await model.reload(from: store)
        XCTAssertNil(model.notice)
        XCTAssertTrue(model.canCopy)
        model.chooseFormat(.markdown)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["store.json"])
        XCTAssertEqual(try Data(contentsOf: url), contents)
    }

    @MainActor
    func testReloadPreservesSelectionWithoutFallingBackToUnrelatedPins() {
        let model = FeedbackReview()
        let older = session(id: "older", at: 90)
        var newer = session(id: "newer", at: 100)
        let first = FeedbackReview.availableSessions(in: .init(sessions: [older, newer]))
        model.receive(first)
        XCTAssertEqual(model.session?.id, "newer")
        model.select([.all, .pin("three")])
        XCTAssertEqual(model.selection, [.pin("three")])
        model.select([.pin("three"), .pin("one")])
        XCTAssertEqual(model.pins.map(\.pinNumber), [1, 3])
        model.select([.pin("one")])
        model.chooseFormat(.markdown)
        let prepared = model.preview
        newer.annotations[2].comment = "Updated while reviewing"
        let changed = FeedbackReview.availableSessions(in: .init(sessions: [older, newer]))
        model.receive(changed, preservingReview: true)
        XCTAssertNotNil(model.notice)
        XCTAssertFalse(model.canCopy)
        XCTAssertEqual(model.preview, prepared)
        model.receive(changed)
        XCTAssertTrue(model.canCopy)
        XCTAssertTrue(model.preview.contains("Updated while reviewing"))
        XCTAssertEqual(model.selection, [.pin("one")])
        newer.annotations[2].status = .dismissed
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [older, newer])))
        XCTAssertFalse(model.canCopy)
        XCTAssertTrue(model.preview.isEmpty)
        model.chooseSession("older")
        XCTAssertEqual(model.format, .notes)
        XCTAssertTrue(model.canCopy)
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [newer])))
        XCTAssertTrue(model.preview.isEmpty)
        XCTAssertFalse(model.canCopy)
        model.select([.all])
        XCTAssertEqual(model.preview, "#3 L’été à 東京.")
    }

    @MainActor
    func testDismissedSecureFieldInvalidatesUnmaskedNeighborsAndComposites() {
        var input = session()
        input.annotations[1].quotedText = ReticleConstants.redactedSecureFieldValue
        let model = FeedbackReview()
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [input])))
        model.chooseFormat(.markdown)
        XCTAssertTrue(model.canCopy)
        XCTAssertFalse(model.preview.contains(".png"))
        XCTAssertFalse(model.preview.contains("Dismissed text"))
        input.annotations.removeAll { $0.status != .dismissed }
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [input])))
        XCTAssertTrue(model.sessions.isEmpty)
        XCTAssertFalse(model.canCopy)
        XCTAssertTrue(model.conversations.isEmpty)
    }

    @MainActor
    func testNativePinSelection() async throws {
        _ = NSApplication.shared
        let model = FeedbackReview()
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [session()])))
        let window = ReviewWindow(model: model, preview: true)
        defer { window.close() }
        window.layoutIfNeeded()
        let table = try XCTUnwrap(window.contentView?.controls(of: NSTableView.self).first)
        XCTAssertEqual(table.numberOfRows, 3)
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        await Task.yield()
        XCTAssertEqual(model.selection, [.pin("three")])
        XCTAssertEqual(model.preview, "#3 L’été à 東京.")
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: true)
        await Task.yield()
        XCTAssertEqual(model.selection, [.pin("one"), .pin("three")])
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        await Task.yield()
        XCTAssertEqual(model.selection, [.all])
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: true)
        await Task.yield()
        window.layoutIfNeeded()
        XCTAssertEqual(model.selection, [.pin("three")])
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 2))
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testWindowShortcutsWhileResizingUseTheDisplayedSelection() async throws {
        _ = NSApplication.shared
        let model = FeedbackReview()
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [session(), session(id: "older", at: 90)])))
        let window = ReviewWindow(model: model, preview: true)
        defer { window.close() }
        var copied: String?
        var reloads = 0
        window.copyPreview = { copied = model.preview }
        window.reload = { reloads += 1 }
        func command(_ key: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
            ))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            window.layoutIfNeeded()
        }
        for size in [ReviewWindow.standard, ReviewWindow.minimum, NSSize(width: 1_150, height: 728)] {
            window.setContentSize(size)
            window.layoutIfNeeded()
            XCTAssertEqual(window.contentView?.bounds.size, size)
            model.select([.pin("one")])
            try command("2")
            XCTAssertEqual(model.format, .markdown)
            try command("c")
            XCTAssertEqual(copied, model.preview)
            XCTAssertFalse(try XCTUnwrap(copied).contains("three.png"))
            try command("1")
            XCTAssertEqual(model.format, .notes)
            try command("a")
            XCTAssertEqual(model.pins.map(\.id), ["one", "three"])
            try command("[")
            XCTAssertEqual(model.session?.id, "older")
            try command("]")
            XCTAssertEqual(model.session?.id, "team")
            XCTAssertFalse(window.isVisible)
        }
        try command("r")
        XCTAssertEqual(reloads, 1)
    }

    @MainActor
    func testLargeSessionsKeepOriginalNumbersAndCompleteReplies() {
        var input = session()
        input.annotations = (1...1_500).reversed().map {
            Annotation(id: "pin_\($0)", pinNumber: $0, sessionId: input.id, kind: .region,
                       comment: "Note \($0)", bounds: .zero)
        }
        input.annotations[0].thread = (1...240).map { .init(id: "r\($0)", author: "agent", body: "Message \($0)") }
        let model = FeedbackReview()
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [input])))
        XCTAssertEqual(model.copyTitle, "Copy 1500 pins")
        XCTAssertTrue(model.preview.hasPrefix("#1 Note 1\n\n#2 Note 2"))
        XCTAssertTrue(model.preview.hasSuffix("#1500 Note 1500"))
        XCTAssertEqual(model.conversations.first?.thread.count, 240)
        model.select([.pin("pin_1500"), .pin("pin_405")])
        XCTAssertEqual(model.preview, "#405 Note 405\n\n#1500 Note 1500")
        XCTAssertEqual(model.copyTitle, "Copy 2 pins")
        model.select([.pin("pin_1500")])
        XCTAssertEqual(model.copyTitle, "Copy 1 pin")
        model.chooseFormat(.markdown)
        XCTAssertTrue(model.preview.contains("Message 240"))
        XCTAssertFalse(model.preview.contains("Note 405"))
    }

    @MainActor
    func testFindSurfacesWhereAMatchCameFromWithoutSearchingCapturedValues() throws {
        var input = session()
        input.surface.windowTitle = "Permissions"
        input.surface.web = .init(url: "https://example.invalid/?token=not-for-find", pageTitle: "Settings")
        input.annotations[2].targets.append(.init(
            label: "Billing", valuePreview: "private preview", cssSelector: "#checkout > .submit",
            hierarchyPath: ["private breadcrumb"]
        ))
        input.annotations[2].thread.append(.init(author: "user", body: "The **wide** one."))
        let sessions = FeedbackReview.availableSessions(in: .init(sessions: [input]))
        let cases: [(String, SavedPinSearch.Hit.Field, Int)] = [
            ("private APP", .session, 2), ("confidential", .session, 2),
            ("permissions", .title, 2), ("Settings", .title, 2),
            ("ete", .note, 1), ("東京", .note, 1), ("ＩＮＶＩＴＥ", .control, 1),
            ("billing", .control, 1), ("private-id", .identifier, 1), ("#checkout >", .selector, 1),
            ("which", .reply, 1), ("**wide**", .user, 1), ("adjusted", .resolution, 1)
        ]
        for (term, field, count) in cases {
            let hits = SavedPinSearch.matches(term, in: sessions)
            XCTAssertEqual(hits.count, count, term)
            let hit = try XCTUnwrap(hits.first, term)
            XCTAssertEqual(hit.field, field, term)
            let range = try XCTUnwrap(hit.range)
            XCTAssertTrue(String(hit.excerpt.characters).contains(hit.text[range]), term)
        }
        for excluded in ["Dismissed text", "private preview", "private OCR", "private quote",
                         "private breadcrumb", "not-for-find", "combined.png", "one.png", "raw.png"] {
            XCTAssertTrue(SavedPinSearch.matches(excluded, in: sessions).isEmpty, excluded)
        }
        var secure = input
        secure.annotations[2].targets[0].subrole = "AXSecureTextField"
        secure.annotations[2].targets[0].valuePreview = "legacy secret"
        let model = FeedbackReview()
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [secure])))
        model.chooseFormat(.markdown)
        for excluded in ["legacy secret", "private-id", "Invite", "Billing", "#checkout", "private quote", "private OCR", ".png"] {
            XCTAssertFalse(model.preview.contains(excluded), excluded)
            XCTAssertTrue(SavedPinSearch.matches(excluded, in: model.sessions).isEmpty, excluded)
        }
        XCTAssertTrue(model.preview.contains("Which height?"))
    }

    @MainActor
    func testFindOpensOnePinAcrossSessionsAndRejectsStaleHits() async throws {
        let model = FeedbackReview()
        let latest = session()
        var older = session(id: "older", at: 90)
        older.annotations[0].comment = "Unique older note"
        older.annotations.removeAll { $0.status == .dismissed }
        let sessions = FeedbackReview.availableSessions(in: .init(sessions: [latest, older]))
        model.receive(sessions)
        model.select([.pin("one")])
        model.chooseFormat(.markdown)
        let initial = model.preview
        model.beginFind()
        let search = try XCTUnwrap(model.find)
        let recent = try XCTUnwrap(search.current)
        XCTAssertFalse(model.canCopy)
        XCTAssertEqual(search.hits.count, 4)
        XCTAssertEqual(Set(search.hits.map(\.id)).count, 4)
        search.update("invite")
        search.update("  UNIQUE older  ")
        try await finish(search)
        XCTAssertEqual(search.hits.count, 1)
        XCTAssertEqual(model.preview, initial)
        model.open(recent, in: search)
        XCTAssertTrue(model.find === search)
        let hit = try XCTUnwrap(search.current)
        model.open(hit, in: search)
        XCTAssertNil(model.find)
        XCTAssertEqual(model.session?.id, older.id)
        XCTAssertEqual(model.selection, [.pin("three")])
        XCTAssertEqual(model.format, .notes)
        XCTAssertEqual(model.preview, "#3 Unique older note")
        model.chooseFormat(.markdown)
        XCTAssertTrue(model.preview.contains("three.png"))
        for unrelated in ["combined.png", "frame.png", "one.png", "Which height?", "L’été"] {
            XCTAssertFalse(model.preview.contains(unrelated))
        }
        model.beginFind()
        let second = try XCTUnwrap(model.find)
        second.update("which height")
        try await finish(second)
        second.move(by: 1)
        model.open(try XCTUnwrap(second.current), in: second)
        XCTAssertEqual(model.format, .markdown)
        XCTAssertEqual(model.selection, [.pin("one")])
        model.beginFind()
        let stale = try XCTUnwrap(model.find)
        model.receive([sessions[0]])
        XCTAssertNil(model.find)
        model.beginFind()
        model.open(try XCTUnwrap(stale.current), in: stale)
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertFalse(model.canCopy)
        model.endFind()
        XCTAssertTrue(model.preview.isEmpty)
    }

    @MainActor
    private func finish(_ search: SavedPinSearch) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while search.searching, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertFalse(search.searching)
    }

    @MainActor
    func testNativeFindKeyboardEditingNavigationAndEscape() async throws {
        _ = NSApplication.shared
        let model = FeedbackReview()
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [session(), session(id: "older", at: 1)])))
        model.select([.pin("one")])
        let initial = model.preview
        let window = ReviewWindow(model: model, size: ReviewWindow.minimum, preview: true)
        defer { window.close() }
        var copied: String?
        window.copyPreview = { copied = model.preview }
        func key(_ text: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: text,
                                           charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        window.layoutIfNeeded()
        XCTAssertTrue(window.performKeyEquivalent(with: try key("f")))
        await Task.yield()
        window.layoutIfNeeded()
        let find = try XCTUnwrap(model.find)
        let field = try XCTUnwrap(window.contentView?.controls(of: NSTextField.self).first(where: \.isEditable))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("adjusted", replacementRange: editor.selectedRange())
        await Task.yield()
        try await finish(find)
        XCTAssertEqual(find.query, "adjusted")
        XCTAssertEqual(find.hits.count, 2)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("a")))
        XCTAssertEqual(editor.selectedRange().length, 8)
        editor.setSelectedRange(NSRange(location: 8, length: 0))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("c")))
        XCTAssertNil(copied)
        window.sendEvent(try key("\u{f701}", 125, [.function, .numericPad]))
        window.sendEvent(try key("\u{f701}", 125, []))
        XCTAssertEqual(find.cursor, 1)
        window.sendEvent(try key("\u{f700}", 126, []))
        XCTAssertEqual(find.cursor, 0)
        XCTAssertEqual(model.selection, [.pin("one")])
        window.sendEvent(try key("\u{1b}", 53, []))
        window.layoutIfNeeded()
        XCTAssertEqual(find.query, "")
        XCTAssertEqual(find.hits.count, 4)
        XCTAssertTrue(model.find === find)
        window.sendEvent(try key("\u{1b}", 53, []))
        window.layoutIfNeeded()
        XCTAssertNil(model.find)
        XCTAssertEqual(model.preview, initial)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("f")))
        await Task.yield()
        window.layoutIfNeeded()
        let next = try XCTUnwrap(window.contentView?.controls(of: NSTextField.self).first(where: \.isEditable))
        XCTAssertTrue(window.makeFirstResponder(next))
        let nextEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        nextEditor.insertText("adjusted", replacementRange: nextEditor.selectedRange())
        await Task.yield()
        try await finish(XCTUnwrap(model.find))
        window.sendEvent(try key("\u{f701}", 125, []))
        window.sendEvent(try key("\r", 36, []))
        await Task.yield()
        window.layoutIfNeeded()
        XCTAssertNil(model.find)
        XCTAssertEqual(model.session?.id, "older")
        XCTAssertEqual(model.selection, [.pin("three")])
        XCTAssertTrue(window.performKeyEquivalent(with: try key("c")))
        XCTAssertEqual(copied, "#3 L’été à 東京.")
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testRapidReturnCancelsOnEditAndScrollsToTheOpenedPin() async throws {
        _ = NSApplication.shared
        let model = FeedbackReview()
        var long = session(id: "long", at: 50)
        long.annotations = (1...100).map {
            Annotation(id: "p\($0)", pinNumber: $0, sessionId: long.id, kind: .region,
                       comment: "Destination \($0)", bounds: .zero)
        }
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [session(), long])))
        let window = ReviewWindow(model: model, size: ReviewWindow.minimum, preview: true)
        defer { window.close() }
        window.layoutIfNeeded()
        for number in [100, 12, 82] {
            model.beginFind()
            window.layoutIfNeeded()
            let search = try XCTUnwrap(model.find)
            search.update("Destination 3")
            search.submit { _ in XCTFail("A superseded query opened a pin.") }
            search.update("Destination \(number)")
            search.submit { model.open($0, in: search) }
            try await finish(search)
            window.layoutIfNeeded()
            await Task.yield()
            window.layoutIfNeeded()
            XCTAssertNil(model.find)
            XCTAssertEqual(model.preview, "#\(number) Destination \(number)")
            let table = try XCTUnwrap(window.contentView?.controls(of: NSTableView.self).first)
            XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: number))
            let deadline = ContinuousClock.now + .seconds(1)
            while !table.visibleRect.contains(table.rect(ofRow: number)), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
                window.layoutIfNeeded()
            }
            XCTAssertTrue(table.visibleRect.contains(table.rect(ofRow: number)),
                          "Selected row \(number), visible rows \(table.rows(in: table.visibleRect))")
        }
    }

    @MainActor
    func testFindReachesOldestPinAndBoundsLongExcerpts() async throws {
        var sessions: [AnnotationSession] = []
        for index in 0..<100 {
            var item = session(id: "s\(index)", at: TimeInterval(100 - index))
            item.annotations = (1...100).map { number in
                Annotation(id: "p\(number)", pinNumber: number, sessionId: item.id, kind: .element,
                           comment: "Move the link above the field \(number).", bounds: .zero,
                           targets: [.init(identifier: "link-\(number)", label: "Review", cssSelector: ".links")],
                           thread: [.init(id: "a", author: "agent", body: "This is ready for review.")])
            }
            sessions.append(item)
        }
        sessions[99].annotations[99].thread[0].body = String(repeating: "🧑🏽‍💻\n", count: 5_000)
            + "Café au lait" + String(repeating: " long", count: 1000)
        let model = FeedbackReview()
        model.receive(sessions)
        model.beginFind()
        let search = try XCTUnwrap(model.find)
        XCTAssertEqual(search.hits.count, 50)
        let start = ContinuousClock.now
        search.update("review")
        try await finish(search)
        XCTAssertEqual(search.hits.count, 10_000)
        let matched = ContinuousClock.now
        let storage = search.hits.capacity * MemoryLayout<SavedPinSearch.Hit>.stride
        XCTAssertLessThan(storage, 2_000_000)
        search.update("missing")
        search.update("cafe")
        try await finish(search)
        let end = ContinuousClock.now
        print("find 10000 pins, broad: \(matched - start), oldest reply: \(end - matched), hit array: \(storage) bytes")
        XCTAssertEqual(search.hits.count, 1)
        let hit = try XCTUnwrap(search.current)
        let line = String(hit.excerpt.characters)
        XCTAssertTrue(line.contains("Café au lait"))
        XCTAssertFalse(line.contains("\n"))
        XCTAssertLessThan(line.count, 100)
        model.open(hit, in: search)
        XCTAssertEqual(model.session?.id, "s99")
        XCTAssertEqual(model.selection, [.pin("p100")])
        XCTAssertEqual(model.preview, "#100 Move the link above the field 100.")
    }

    @MainActor
    func testReplyOnlyTargetsTheVisibleLatestAgentQuestion() throws {
        let model = FeedbackReview()
        let original = session()
        let input = original.annotations[2]
        let message = try XCTUnwrap(input.thread.last)
        for status in AnnotationStatus.allCases {
            var snapshot = original
            snapshot.annotations[2].status = status
            model.receive(FeedbackReview.availableSessions(in: .init(sessions: [snapshot])))
            model.beginReply(to: snapshot.annotations[2])
            XCTAssertEqual(model.reply?.question.id, status == .pending || status == .acknowledged ? message.id : nil)
            model.cancelReply()
        }
        for extra in [
            ThreadMessage(author: "user", body: "Already answered.", needsClarification: true),
            ThreadMessage(author: "agent", body: "Never mind."),
            ThreadMessage(author: "other", body: "Other?", needsClarification: true),
            message
        ] {
            var changed = original
            changed.annotations[2].thread.append(extra)
            model.receive(FeedbackReview.availableSessions(in: .init(sessions: [changed])))
            model.beginReply(to: changed.annotations[2])
            XCTAssertNil(model.reply)
            model.beginReply(to: input)
            XCTAssertNil(model.reply)
        }
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [original])))
        model.select([.pin("three")])
        model.beginReply(to: input)
        XCTAssertNil(model.reply)
        model.select([.all])
        model.beginFind()
        model.beginReply(to: input)
        XCTAssertNil(model.reply)
        model.endFind()
        model.receive([], preservingReview: true)
        model.beginReply(to: input)
        XCTAssertNil(model.reply)
    }

    @MainActor
    func testAnswerFromImportedImageIsDurableAndKeepsTheReviewedExportPrivate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AnnotationStore(homeDir: root.path, environment: [:])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let url = URL(fileURLWithPath: store.storeFilePath)
        var initial = session(at: Date.now.timeIntervalSince1970)
        initial.surface = .init(surfaceKind: .regionOnly, appName: "Image", windowTitle: "Team.png")
        initial.annotations[0].status = .pending
        initial.annotations[0].thread = [.init(id: "other", author: "agent", body: "Which font?", needsClarification: true)]
        initial.annotations[0].resolutionSummary = nil
        let data = try ReticleJSON.makeEncoder().encode(StoreSnapshot(sessions: [initial]))
        try data.write(to: url, options: .atomic)
        let model = FeedbackReview()
        await model.reload(from: store)
        model.chooseFormat(.markdown)
        model.beginReply(to: try XCTUnwrap(model.pins.last))
        let reply = try XCTUnwrap(model.reply)
        XCTAssertEqual(reply.question.id, "other")
        XCTAssertFalse(model.canCopy)
        reply.text = "   \n\t"
        XCTAssertNil(model.sendReply(to: store))
        let body = "Keep **the existing font**.\nUse 14 pt for 東京."
        reply.text = "  \(body)\n"
        XCTAssertFalse(model.preview.contains("14 pt"))
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["store.json"])

        // A different client both identifies a secure target and adds a pin
        // during the edit. The new session must be sanitized before display.
        initial.annotations[2].targets[0].subrole = "AXSecureTextField"
        initial.annotations.append(.init(id: "late", pinNumber: 4, sessionId: initial.id, kind: .region,
                                         comment: "New private note", bounds: .zero))
        try ReticleJSON.makeEncoder().encode(StoreSnapshot(sessions: [initial])).write(to: url, options: .atomic)
        let task = try XCTUnwrap(model.sendReply(to: store))
        XCTAssertTrue(reply.sending)
        XCTAssertNil(model.sendReply(to: store))
        model.cancelReply()
        model.discardReply()
        XCTAssertTrue(model.reply === reply)
        await task.value
        XCTAssertNil(model.reply)
        XCTAssertEqual(model.savedReply?.pin, "three")
        XCTAssertEqual(model.selection, [.pin("one"), .pin("three")])
        XCTAssertEqual(model.format, .markdown)
        XCTAssertTrue(model.canCopy)
        XCTAssertTrue(model.preview.contains("14 pt"))
        for privateText in ["New private note", "Dismissed text", "private OCR", "private quote", "private-id", "/fixture/"] {
            XCTAssertFalse(model.preview.contains(privateText), privateText)
        }
        XCTAssertTrue(SavedPinSearch.matches("private-id", in: model.sessions).isEmpty)
        let persisted = try await AnnotationStore(homeDir: root.path, environment: [:]).readSnapshotForReview()
        XCTAssertEqual(persisted.lastEventSeq, 1)
        let pins = try XCTUnwrap(persisted.sessions.first?.annotations)
        XCTAssertEqual(pins[2].thread.count, 1)
        XCTAssertEqual(pins[0].thread.count, 2)
        XCTAssertEqual(pins[0].thread.last?.author, "user")
        XCTAssertEqual(pins[0].thread.last?.body, body)
        XCTAssertEqual(pins[0].thread.last?.id, model.savedReply?.message)
        await model.reload(from: store, preservingReview: true)
        XCTAssertNil(model.notice)
        XCTAssertEqual(pins[0].thread.last?.id, model.savedReply?.message)
        model.beginReply(to: try XCTUnwrap(model.pins.last))
        XCTAssertNil(model.reply)
        model.chooseFormat(.notes)
        XCTAssertFalse(model.preview.contains("14 pt"))
        XCTAssertNil(model.savedReply)
    }

    @MainActor
    func testReplySurvivesWindowCloseFailedSaveAndDeletedQuestion() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AnnotationStore(homeDir: root.path, environment: [:])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let controller = FeedbackReviewController(store: store, pasteboard: board)
        defer { controller.close() }
        XCTAssertEqual(controller.updateActivity, .idle)
        let window = controller.reviewWindow(preview: true)
        XCTAssertEqual(controller.updateActivity, .viewing)
        XCTAssertNil(controller.updateActivity.relaunchWarning)
        let model = window.model
        let session = session(at: Date.now.timeIntervalSince1970)
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [session])))
        model.select([.pin("one")])
        let preview = model.preview
        model.beginReply(to: try XCTUnwrap(model.pins.first))
        let reply = try XCTUnwrap(model.reply)
        let text = "Keep the original height.\n  Preserve this indentation.\n"
        XCTAssertEqual(controller.updateActivity, .viewing)
        reply.text = text
        XCTAssertEqual(controller.updateActivity, .reply)
        model.cancelReply()
        XCTAssertTrue(reply.confirmingDiscard)
        controller.close()
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(controller.updateActivity, .reply, "Keep protecting the draft while Review is closed")
        let reopened = controller.reviewWindow(preview: true)
        XCTAssertFalse(reopened === window)
        XCTAssertTrue(reopened.model.reply === reply)
        XCTAssertFalse(reply.confirmingDiscard)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        // A regular file in place of the store directory forces a genuine I/O failure.
        try Data("invalid home".utf8).write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try XCTUnwrap(model.sendReply(to: store))
        controller.close()
        await first.value
        XCTAssertEqual(controller.updateActivity, .reply)
        let afterFailure = controller.reviewWindow(preview: true)
        XCTAssertTrue(afterFailure.model.reply === reply)
        XCTAssertEqual(reply.failure, .write)
        XCTAssertTrue(reply.canSend)
        XCTAssertEqual(reply.text, text)
        XCTAssertNil(model.savedReply)
        XCTAssertEqual(model.preview, preview)
        try FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var latest = session
        latest.annotations.removeAll { $0.id == "one" }
        let data = try ReticleJSON.makeEncoder().encode(StoreSnapshot(sessions: [latest]))
        let url = URL(fileURLWithPath: store.storeFilePath)
        try data.write(to: url, options: .atomic)
        await model.reload(from: store)
        model.select([.all])
        model.beginFind()
        model.chooseFormat(.markdown)
        XCTAssertEqual(model.selection, [.pin("one")])
        XCTAssertNil(model.find)
        XCTAssertEqual(model.format, .notes)
        XCTAssertEqual(reply.text, text)
        let retry = try XCTUnwrap(model.sendReply(to: store))
        await retry.value
        XCTAssertEqual(reply.failure, .stale)
        XCTAssertFalse(reply.canSend)
        XCTAssertNil(model.sendReply(to: store))
        XCTAssertEqual(reply.text, text)
        XCTAssertEqual(model.preview, preview)
        XCTAssertEqual(try Data(contentsOf: url), data)
        model.discardReply()
        XCTAssertTrue(model.reply === reply)
        model.cancelReply()
        model.discardReply()
        XCTAssertNil(model.reply)
        XCTAssertFalse(model.canCopy)
        XCTAssertFalse(model.canReply)
        await model.reload(from: store)
        XCTAssertNil(model.notice)
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertTrue(model.preview.isEmpty)
    }

    @MainActor
    func testNativeReplyEditingShortcutsAndEscapeRespectTheDraft() async throws {
        _ = NSApplication.shared
        let model = FeedbackReview()
        model.receive(FeedbackReview.availableSessions(in: .init(sessions: [session(), session(id: "older", at: 1)])))
        model.select([.pin("one")])
        let window = ReviewWindow(model: model, size: ReviewWindow.minimum, preview: true)
        defer { window.close() }
        var sent: [String] = []
        window.sendReply = { sent.append(model.reply?.text ?? "") }
        window.copyPreview = { XCTFail("The clipboard preview is hidden while replying.") }
        window.reload = { XCTFail("Reload cannot replace a reply in progress.") }
        func key(_ text: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: text,
                                           charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        window.layoutIfNeeded()
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36)))
        await Task.yield()
        window.layoutIfNeeded()
        let reply = try XCTUnwrap(model.reply)
        XCTAssertEqual(reply.question.body, "Which height?")
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36)))
        XCTAssertTrue(sent.isEmpty)
        let editor = try XCTUnwrap(window.contentView?.controls(of: NSTextView.self).first(where: \.isEditable))
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.insertText("30 pt", replacementRange: editor.selectedRange())
        window.sendEvent(try key("\r", 36, []))
        editor.insertText("Keep the width.", replacementRange: editor.selectedRange())
        await Task.yield()
        window.layoutIfNeeded()
        XCTAssertEqual(reply.text, "30 pt\nKeep the width.")
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("a")))
        XCTAssertEqual(editor.selectedRange().length, reply.text.utf16.count)
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        for shortcut in ["c", "r", "f"] {
            XCTAssertTrue(window.performKeyEquivalent(with: try key(shortcut)))
        }
        XCTAssertNil(model.find)
        XCTAssertEqual(model.selection, [.pin("one")])
        XCTAssertEqual(model.format, .notes)
        XCTAssertTrue(window.firstResponder === editor)
        window.sendEvent(try key("\u{1b}", 53, []))
        window.layoutIfNeeded()
        XCTAssertTrue(reply.confirmingDiscard)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36)))
        XCTAssertTrue(sent.isEmpty)
        window.sendEvent(try key("\u{1b}", 53, []))
        window.layoutIfNeeded()
        XCTAssertFalse(reply.confirmingDiscard)
        XCTAssertEqual(reply.text, "30 pt\nKeep the width.")
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36)))
        XCTAssertEqual(sent, [reply.text])
        model.cancelReply()
        model.discardReply()
        XCTAssertNil(model.reply)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36)))
        XCTAssertEqual(model.reply?.text, "")
        window.sendEvent(try key("\u{1b}", 53, []))
        XCTAssertNil(model.reply)
        XCTAssertTrue(model.canCopy)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testReviewPreviewUsesTheEditedAnswerAndKeepsTheNextPreviewIndependent() throws {
        let draft = FeedbackReviewController.sampleReview(state: "reply")
        let reply = try XCTUnwrap(draft.reply)
        reply.text = "Leave the width at 76 points."
        let answered = FeedbackReviewController.sampleReview(state: "answered", answer: reply.text)
        XCTAssertEqual(answered.savedReply?.pin, reply.pin.id)
        XCTAssertEqual(answered.pins.first?.thread.last?.body, reply.text)
        XCTAssertNil(answered.reply)
        XCTAssertNotEqual(FeedbackReviewController.sampleReview(state: "reply").reply?.text, reply.text)
    }

    @MainActor
    func testOffscreenPreviewSizes() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("find.png")
        try FeedbackReviewController.renderPreview(to: file, state: "find")
        XCTAssertTrue(try Data(contentsOf: file).starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        for state in ["notes", "markdown", "empty", "thread", "compact", "compact-markdown",
                      "find", "compact-find", "find-empty", "questions", "reply", "compact-reply",
                      "reply-thread", "compact-stale", "compact-discard", "answered"] {
            let image = try FeedbackReviewController.previewBitmap(state: state)
            XCTAssertEqual(image.pixelsWide, state.hasPrefix("compact") ? 1328 : 1600)
            XCTAssertGreaterThanOrEqual(image.pixelsHigh, state.hasPrefix("compact") ? 880 : 1064)
            if state == "find-empty" {
                // The no-results state must cover the underlying split view.
                let left = try XCTUnwrap(image.colorAt(x: 4, y: 100))
                let right = try XCTUnwrap(image.colorAt(x: 1596, y: 100))
                XCTAssertEqual(left, right)
            }
        }
        let unknown = root.appendingPathComponent("unknown.png")
        XCTAssertThrowsError(try FeedbackReviewController.renderPreview(to: unknown, state: "unknown"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unknown.path))
    }
}
