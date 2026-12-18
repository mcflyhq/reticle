import AppKit
import ReticleCore
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class ComposerTests: XCTestCase {
    @MainActor
    func testPlacementFollowsTargetEvenOnLeftAndLowerDisplays() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let card = CGSize(width: host.composer.frame.width, height: 156)
        for screen in [CGRect(x: 0, y: 0, width: 1024, height: 768),
                       CGRect(x: -1024, y: -400, width: 1024, height: 768)] {
            for (x, y, width, side) in [
                (12, 8, 60, PopoverPlacementSide.right),
                (950, 40, 60, .left),
                (960, 700, 60, .below),
                (220, 550, 620, .below),
                (220, 10, 620, .above),
            ] {
                let anchor = CGRect(x: x, y: y, width: width, height: 30)
                    .offsetBy(dx: screen.minX, dy: screen.minY)
                let placement = host.composer.clampedOrigin(around: anchor, size: card, inside: screen)
                let frame = CGRect(origin: placement.origin, size: card)
                XCTAssertEqual(placement.side, side)
                XCTAssertTrue(screen.insetBy(dx: 12, dy: 12).contains(frame))
                XCTAssertFalse(frame.intersects(anchor))
                if side == .below { XCTAssertLessThanOrEqual(frame.maxY, anchor.minY - 10) }
            }
        }
    }

    func testComposerTravelIsAnchoredAndSettlesQuickly() {
        let entry = ComposerMotion(side: .below, closing: false)
        XCTAssertGreaterThan(entry.sample(at: 0).offset.y, 0)
        XCTAssertGreaterThanOrEqual(entry.sample(at: 0).opacity, 0.7)
        XCTAssertEqual(entry.sample(at: entry.duration).offset, .zero)
        XCTAssertEqual(entry.sample(at: entry.duration).opacity, 1)
        let exit = ComposerMotion(side: .below, closing: true)
        XCTAssertEqual(exit.sample(at: 0).offset, .zero)
        XCTAssertEqual(exit.sample(at: 0).opacity, 1)
        XCTAssertGreaterThan(exit.sample(at: exit.duration).offset.y, 0)
        XCTAssertEqual(exit.sample(at: exit.duration).opacity, 0)
        XCTAssertLessThanOrEqual(max(entry.duration, exit.duration), 0.125)
    }

    @MainActor
    func testDraftFocusSelectionAndNewlineSurviveEnrichment() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        let target = TargetElementMeta(
            role: "AXButton", title: String(repeating: "Long Form ", count: 20),
            screenRect: RectF(x: 120, y: 120, width: 60, height: 40)
        )
        var draft = AnnotationDraft(
            kind: .element, bounds: target.screenRect, targets: [target],
            surface: try XCTUnwrap(host.coordinator.session?.surface)
        )
        try host.stage(draft)
        let submit = try host.editorView.button("Add pin")
        XCTAssertFalse(submit.isEnabled)
        XCTAssertTrue(host.composer.firstResponder === host.text)
        host.type("Precise")
        try host.pressReturn(shift: true)
        host.type("feedback")
        let selected = NSRange(location: 1, length: 3)
        host.text.setSelectedRange(selected)
        draft.quotedText = "The item being changed"
        host.editorView.refreshDraftMetadata(draft)
        XCTAssertEqual(host.text.string, "Precise\nfeedback")
        XCTAssertEqual(host.text.selectedRange(), selected)
        XCTAssertTrue(submit.isEnabled)
        XCTAssertTrue(try host.editorView.button("Close editor").isEnabled)
        XCTAssertEqual(host.coordinator.session?.annotations.count, 0)
    }

    @MainActor
    func testStoreRefreshAndFailedReplyKeepUnsentText() async throws {
        let host = try OffscreenSession()
        addTeardownBlock { try await host.close() }
        var note = Annotation(
            pinNumber: 128, sessionId: "offline", kind: .element,
            comment: "Old", bounds: RectF(x: 120, y: 120, width: 60, height: 40)
        )
        let view = host.editorView
        view.configureForExisting(note, markerColor: .blue) {}
        host.sizeComposer()
        host.text.selectAll(nil)
        host.type("Unsaved feedback")
        let range = NSRange(location: 2, length: 3)
        host.text.setSelectedRange(range)
        note.thread.append(ThreadMessage(author: "agent", body: "Which one?", needsClarification: true))
        host.composer.updateDisplayedAnnotation(note)
        XCTAssertTrue(try view.button("Update").isEnabled)
        XCTAssertEqual(host.text.string, "Unsaved feedback")
        XCTAssertEqual(host.text.selectedRange(), range)

        view.configureForExisting(note, markerColor: .blue) {}
        host.sizeComposer()
        XCTAssertFalse(try view.button("Reply").isEnabled)
        host.type("My reply")
        // This fixture intentionally has no corresponding row in the isolated store.
        try host.pressReturn()
        XCTAssertEqual(host.text.string, "My reply")
        note.thread.append(ThreadMessage(author: "agent", body: "What about the second one?", needsClarification: true))
        host.composer.updateDisplayedAnnotation(note)
        XCTAssertEqual(host.text.string, "My reply")
        XCTAssertTrue(try view.button("Reply").isEnabled)
        XCTAssertTrue((150...380).contains(view.preferredHeight()))
    }
}
