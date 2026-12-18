import AppKit
import ReticleCore
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

final class PinInteractionTests: XCTestCase {
    /// Drive the same canvas, text input, persistence and review path with or without a recording.
    /// Only target enrichment is supplied locally. A test must never inspect an open app.
    @MainActor
    func testDragComposeAndReview() async throws {
        let viewport = RectF(x: 70, y: 40, width: 724, height: 406)
        let host = try OffscreenSession(size: NSSize(width: 864, height: 540), viewport: viewport)
        addTeardownBlock { try await host.close() }
        host.coordinator.setVerbosity(.compact)
        let recorder = try OffscreenRecording(host: host, viewport: viewport.cgRect)
        let recipient = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 692, height: 180),
                                 styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                 backing: .buffered, defer: false)
        recipient.isReleasedWhenClosed = false
        defer { recipient.close() }
        recipient.appearance = NSAppearance(named: .darkAqua)
        recipient.title = "Feedback.md"
        let document = NSTextView(frame: CGRect(origin: .zero, size: recipient.contentLayoutRect.size))
        document.isRichText = false
        document.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        document.textContainerInset = CGSize(width: 16, height: 18)
        document.textColor = .textColor
        document.backgroundColor = .textBackgroundColor
        recipient.contentView = document
        let canvas = host.canvas
        var selection: RectF?
        canvas.onSelection = { selection = $0 }
        let start = CGPoint(x: 670, y: 147)
        let end = CGPoint(x: 762, y: 181)
        let note = "Make the Invite button as tall as the email field."
        let message = Array(note)
        var pointer = CGPoint(x: 451, y: 286)
        var pin = CGPoint.zero
        var editor: CGRect?
        var side = PopoverPlacementSide.below
        var copyPoint = CGPoint.zero
        var copied = ""
        let down = 18, up = 39, firstKey = 45, submit = 156, review = 177
        let leavePin = 205, copy = 225, switchWindow = 241, paste = 249
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        func leaveCanvas(_ frame: Int) throws {
            canvas.mouseExited(with: try XCTUnwrap(NSEvent.enterExitEvent(
                with: .mouseExited, location: .zero, modifierFlags: [], timestamp: Double(frame) / 30,
                windowNumber: host.panel.windowNumber, context: nil, eventNumber: frame,
                trackingNumber: 0, userData: nil
            )))
        }

        for frame in 0..<309 {
            let time = Double(frame) / 30
            var event: String?
            var cursor = NSCursor.crosshair
            switch frame {
            case ..<down:
                pointer = move(from: CGPoint(x: 451, y: 286), to: start, step: frame, count: down)
                canvas.updateExternalHover(atCGPoint: pointer)
            case down:
                pointer = start
                canvas.beginExternalPointer(atCGPoint: pointer)
                event = "Pointer down"
            case ..<up:
                pointer = move(from: start, to: end, step: frame - down, count: up - down)
                canvas.updateExternalPointer(atCGPoint: pointer)
            case up:
                pointer = end
                canvas.endExternalPointer(atCGPoint: pointer, commandHeld: false)
                let bounds = try XCTUnwrap(selection)
                XCTAssertEqual(bounds, RectF(x: 670, y: 147, width: 92, height: 34))
                let draft = AnnotationDraft(
                    kind: .region, bounds: bounds, targets: [],
                    surface: try XCTUnwrap(host.coordinator.session?.surface)
                )
                try host.stage(draft)
                try leaveCanvas(frame)
                let anchor = CGRect(x: start.x, y: canvas.bounds.height - end.y, width: bounds.width, height: bounds.height)
                let size = host.composer.frame.size
                let location = host.composer.clampedOrigin(around: anchor, size: size, inside: canvas.bounds)
                let card = CGRect(origin: location.origin, size: size)
                XCTAssertTrue(canvas.bounds.contains(card))
                XCTAssertFalse(anchor.intersects(card))
                XCTAssertEqual(location.side, .below)
                side = location.side
                editor = card
                XCTAssertTrue(host.composer.firstResponder === host.text)
                XCTAssertFalse(try host.editorView.button("Add pin").isEnabled)
                event = "Pointer up, region draft focused"
                cursor = .arrow
            case ..<submit:
                cursor = .arrow
                let key = frame - firstKey
                if key >= 0, key.isMultiple(of: 2), key / 2 < message.count {
                    host.type(String(message[key / 2]))
                    event = "Insert character \(key / 2 + 1)"
                }
            case submit:
                XCTAssertEqual(host.text.string, note)
                XCTAssertTrue(try host.editorView.button("Add pin").isEnabled)
                try host.pressReturn(time: time)
                XCTAssertNil(host.coordinator.projectedPendingDraftForActiveCanvas())
                XCTAssertEqual(host.coordinator.copyablePinCount, 1)
                let copyButton = try host.tools.button("Copy 1 pin")
                XCTAssertTrue(copyButton.isEnabled)
                host.tools.layoutSubtreeIfNeeded()
                let target = copyButton.convert(copyButton.bounds, to: host.tools)
                copyPoint = CGPoint(x: canvas.bounds.midX - host.tools.bounds.midX + target.midX,
                                    y: canvas.bounds.height - 22 - target.midY)
                let item = try XCTUnwrap(host.coordinator.projectedAnnotationsForActiveCanvas().first)
                let badge = canvas.pinHitRectCG(for: item)
                pin = CGPoint(x: badge.midX, y: badge.midY)
                event = "Return, pin saved in memory"
                canvas.updateExternalHover(atCGPoint: pointer)
            case ..<leavePin:
                pointer = move(from: end, to: pin, step: frame - submit - 5, count: review - submit - 5)
                let previous = host.coordinator.hoveredPinAnnotationID
                canvas.updateExternalHover(atCGPoint: pointer)
                if host.coordinator.hoveredPinAnnotationID != nil {
                    cursor = .pointingHand
                    if previous == nil { event = "Review saved pin" }
                }
            case ..<copy:
                if frame == leavePin {
                    let savedID = try XCTUnwrap(host.coordinator.session?.annotations.first?.id)
                    XCTAssertEqual(host.coordinator.hoveredPinAnnotationID, savedID)
                }
                pointer = move(from: pin, to: copyPoint, step: frame - leavePin, count: copy - leavePin - 1)
                if pointer.y < canvas.bounds.height - 66 {
                    canvas.updateExternalHover(atCGPoint: pointer)
                    if host.coordinator.hoveredPinAnnotationID != nil { cursor = .pointingHand }
                } else {
                    try leaveCanvas(frame)
                    cursor = .arrow
                }
            case copy:
                cursor = .arrow
                let button = try host.tools.button("Copy 1 pin")
                button.performClick(nil)
                copied = try XCTUnwrap(host.pasteboard.string(forType: .string))
                XCTAssertTrue(copied.contains(note))
                XCTAssertTrue(copied.contains("Fieldwork"))
                XCTAssertTrue(copied.contains("Team access"))
                XCTAssertTrue(copied.contains("region"))
                XCTAssertTrue(copied.contains("x:670, y:147, w:92, h:34"))
                XCTAssertEqual(host.coordinator.mode, .cursor)
                XCTAssertTrue(try host.tools.button("Pins copied").isEnabled)
                event = "Click Copy 1, read the private pasteboard"
            case switchWindow:
                cursor = .arrow
                XCTAssertTrue(recipient.makeFirstResponder(document))
                try recorder?.showReceiver(recipient)
                event = "Focus the offscreen Markdown editor"
            case paste:
                cursor = .arrow
                XCTAssertTrue(document.readSelection(from: host.pasteboard, type: .string))
                XCTAssertEqual(document.string, copied)
                event = "Paste the unmodified Markdown"
            default:
                cursor = .arrow
            }
            let closing = frame >= submit
            let motion = ComposerMotion(side: side, closing: closing)
            let elapsed = Double(frame - (closing ? submit : up)) / 30
            if closing && (reduced || elapsed >= motion.duration) { editor = nil }
            try autoreleasepool {
                try recorder?.capture(frame, event: event, pointer: pointer, cursor: cursor, editor: editor,
                                      motion: reduced ? nil : motion, elapsed: elapsed)
            }
        }
        let saved = try XCTUnwrap(host.coordinator.session?.annotations.first)
        XCTAssertEqual(saved.comment, note)
        XCTAssertEqual(saved.bounds, selection)
        XCTAssertEqual(saved.pinNumber, 1)
        XCTAssertFalse(recipient.isVisible)
        await host.coordinator.flushPendingPersistence()
        let stored = try XCTUnwrap(host.coordinator.store.getSession(id: "offline"))
        XCTAssertEqual(stored.annotations.map(\.id), [saved.id])
        XCTAssertEqual(stored.annotations.first?.comment, note)
        try recorder?.finish(note: note, markdown: document.string)
    }

    private func move(from a: CGPoint, to b: CGPoint, step: Int, count: Int) -> CGPoint {
        let t = min(1, max(0, CGFloat(step) / CGFloat(count)))
        let position = t * t * (3 - 2 * t)
        return CGPoint(x: a.x + (b.x - a.x) * position, y: a.y + (b.y - a.y) * position)
    }
}
