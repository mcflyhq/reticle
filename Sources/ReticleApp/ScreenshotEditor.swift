import AppKit
import Observation
import ReticleCore
import SwiftUI

/// The decoder applies EXIF orientation once. The canvas, notes and save callback
/// all use that same image, in whole pixels measured from its top left.
struct ScreenshotNote: Identifiable, Sendable, Equatable {
    let id: UUID
    var bounds: RectF
    var comment: String

    var isPoint: Bool { bounds.width == 1 && bounds.height == 1 }
    var position: String { bounds.pixelDescription }
}

private extension RectF {
    var pixelDescription: String {
        let origin = "x \(Int(x))   y \(Int(y))"
        return width == 1 && height == 1 ? origin : "\(origin)   ·   \(Int(width)) × \(Int(height))"
    }
}

struct ScreenshotLayout: Equatable {
    let pixels: CGSize
    let scale: CGFloat
    let frame: CGRect
    let document: CGSize

    init(pixels: CGSize, viewport: CGSize, zoom: CGFloat = 1, inset: CGFloat = 20) {
        self.pixels = pixels
        scale = min(max(1, viewport.width - 2 * inset) / pixels.width,
                    max(1, viewport.height - 2 * inset) / pixels.height) * zoom
        let size = CGSize(width: pixels.width * scale, height: pixels.height * scale)
        document = zoom == 1 ? viewport : CGSize(width: max(viewport.width, ceil(size.width) + 2 * inset),
                                                  height: max(viewport.height, ceil(size.height) + 2 * inset))
        frame = CGRect(x: (document.width - size.width) / 2, y: (document.height - size.height) / 2,
                       width: size.width, height: size.height)
    }

    func rect(_ bounds: RectF) -> CGRect {
        CGRect(x: frame.minX + bounds.x * scale, y: frame.minY + bounds.y * scale,
               width: bounds.width * scale, height: bounds.height * scale)
    }

    func selection(from start: CGPoint, to end: CGPoint, redacting: Bool = false) -> RectF? {
        guard frame.contains(start) else { return nil }
        if redacting && start == end { return nil }
        // A pixel edge can round to 31.999999999999996 after a nonintegral
        // fit and inverse. Snap only that numerical noise before rounding out.
        func coordinate(_ distance: CGFloat, limit: CGFloat) -> CGFloat {
            let value = min(limit, max(0, distance / scale))
            return abs(value - value.rounded()) < 1e-8 ? value.rounded() : value
        }
        func pixel(_ point: CGPoint) -> CGPoint {
            CGPoint(x: coordinate(point.x - frame.minX, limit: pixels.width),
                    y: coordinate(point.y - frame.minY, limit: pixels.height))
        }
        let a = pixel(start)
        let b = !redacting && hypot(start.x - end.x, start.y - end.y) < 3 ? a : pixel(end)
        let x = min(pixels.width - 1, floor(min(a.x, b.x)))
        let y = min(pixels.height - 1, floor(min(a.y, b.y)))
        return RectF(x: x, y: y, width: max(1, ceil(max(a.x, b.x)) - x),
                     height: max(1, ceil(max(a.y, b.y)) - y))
    }
}

@MainActor @Observable
final class ScreenshotDraft {
    struct Submission {
        let notes: [ScreenshotNote]
        let masks: [RectF]
        let pasteboardRevision: Int?
    }

    // The newest rectangle is adjustable. An undo first restores its previous
    // size or position, then removes the rectangle when its creation is undone.
    private struct MaskChange {
        let before: RectF?
        let after: RectF
    }

    private enum Phase: Equatable {
        case editing, saving, failed, saved(ScreenshotWorkspace.SaveResult)
        case copyingPNG, pngResult(RedactedPNGCopy.Result)
    }

    private(set) var notes: [ScreenshotNote] = []
    private(set) var editing: ScreenshotNote?
    private(set) var masks: [RectF] = []
    private(set) var redacting = false
    private(set) var dragging = false
    private var undo: [MaskChange] = []
    private var redo: [MaskChange] = []
    private var copiedMasks: [RectF] = []
    private var phase = Phase.editing
    var zoom: CGFloat = 1
    var showingShortcuts = false

    var saving: Bool { phase == .saving }
    var failed: Bool { phase == .failed }
    var saved: ScreenshotWorkspace.SaveResult? {
        if case .saved(let result) = phase { return result }
        return nil
    }
    var copyingPNG: Bool { phase == .copyingPNG }
    var pngResult: RedactedPNGCopy.Result? {
        if case .pngResult(let result) = phase { return result }
        return nil
    }
    var locked: Bool { saving || copyingPNG || saved != nil }

    var isNew: Bool { !notes.contains { $0.id == editing?.id } }
    var hasText: Bool { !(editing?.comment.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty }
    var agentSummary: String {
        let image = masks.isEmpty ? "Full-size original" : "Full-size redacted copy"
        let count = notes.count + (hasText && isNew ? 1 : 0)
        let text = count == 0 ? "notes" : count == 1 ? "1 note" : "\(count) notes"
        return "\(image) + \(text)"
    }
    var hasChanges: Bool { saved == nil && (!notes.isEmpty || hasText || (!masks.isEmpty && masks != copiedMasks)) }
    var imageOnly: Bool { notes.isEmpty && editing == nil && (redacting || !masks.isEmpty) }
    var canCopyPNG: Bool { imageOnly && !masks.isEmpty && !locked && !dragging }
    var canSave: Bool {
        // In Redact, a cancelled drag or an undo of the last area must not
        // accidentally send the full image. Pin mode still works as before.
        guard !locked, !dragging, !redacting || !masks.isEmpty else { return false }
        return editing == nil ? !notes.isEmpty : hasText
    }
    var canUndoMask: Bool { redacting && !locked && !dragging && !undo.isEmpty }
    var canRedoMask: Bool { redacting && !locked && !dragging && !redo.isEmpty }

    func setRedacting(_ enabled: Bool) {
        guard !locked, !dragging, enabled != redacting else { return }
        finish()
        redacting = enabled
        showingShortcuts = false
    }

    func startDrag() {
        guard !locked else { return }
        if pngResult != nil { phase = .editing }
        dragging = true
    }

    func endDrag(_ bounds: RectF?) {
        guard dragging else { return }
        dragging = false
        guard let bounds else { return }
        if redacting { cover(bounds) }
        else { begin(bounds) }
    }

    func coverCenter(in pixels: CGSize) {
        let w = max(1, floor(pixels.width / 4))
        let h = max(1, floor(pixels.height / 16))
        cover(RectF(x: floor((pixels.width - w) / 2), y: floor((pixels.height - h) / 2), width: w, height: h))
    }

    private func cover(_ bounds: RectF, adjusting: Bool = false) {
        guard redacting, !locked, !dragging, !adjusting || bounds != masks.last else { return }
        let action = MaskChange(before: adjusting ? masks.removeLast() : nil, after: bounds)
        masks.append(bounds)
        undo.append(action)
        redo.removeAll()
        phase = .editing
    }

    func undoMask() {
        guard canUndoMask, let action = undo.popLast() else { return }
        masks.removeLast()
        if let previous = action.before { masks.append(previous) }
        redo.append(action)
        phase = .editing
    }

    func redoMask() {
        guard canRedoMask, let action = redo.popLast() else { return }
        if action.before != nil { masks.removeLast() }
        masks.append(action.after)
        undo.append(action)
        phase = .editing
    }

    func begin(_ bounds: RectF) {
        guard !locked, !dragging, !redacting else { return }
        phase = .editing
        finish()
        editing = ScreenshotNote(id: UUID(), bounds: bounds, comment: "")
    }

    func edit(_ id: UUID) {
        guard !locked, !dragging, !redacting, editing?.id != id, let note = notes.first(where: { $0.id == id }) else { return }
        phase = .editing
        finish()
        editing = note
    }

    func type(_ text: String, for id: UUID) {
        guard !locked, editing?.id == id else { return }
        editing?.comment = text
    }

    /// Keep a typed note when a second target is picked. An empty edit never
    /// deletes an existing pin. Removal is a separate, explicit action.
    func finish() {
        guard !locked, var note = editing else { return }
        editing = nil
        note.comment = note.comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.comment.isEmpty else { return }
        if let index = notes.firstIndex(where: { $0.id == note.id }) {
            notes[index] = note
        } else {
            notes.append(note)
        }
    }

    func remove() {
        guard !locked, let id = editing?.id else { return }
        notes.removeAll { $0.id == id }
        editing = nil
    }

    func step(_ delta: Int) {
        guard !locked, !dragging, !redacting else { return }
        let id = editing?.id
        finish()
        guard !notes.isEmpty else { return }
        let index = notes.firstIndex { $0.id == id } ?? (delta > 0 ? -1 : 0)
        edit(notes[(index + notes.count + delta) % notes.count].id)
    }

    func nudge(dx: CGFloat, dy: CGFloat, pixels: CGSize, resize: Bool = false) {
        guard !locked, !dragging, var bounds = redacting ? masks.last : editing?.bounds else { return }
        if redacting && resize {
            bounds.width = max(1, min(pixels.width - bounds.x, bounds.width + dx))
            bounds.height = max(1, min(pixels.height - bounds.y, bounds.height + dy))
        } else {
            bounds.x = max(0, min(pixels.width - bounds.width, bounds.x + dx))
            bounds.y = max(0, min(pixels.height - bounds.height, bounds.y + dy))
        }
        if redacting { cover(bounds, adjusting: true) }
        else { editing?.bounds = bounds }
    }

    func startSave(replacing revision: Int? = nil) -> Submission? {
        guard canSave else { return nil }
        finish()
        showingShortcuts = false
        phase = .saving
        return Submission(notes: notes, masks: masks, pasteboardRevision: revision)
    }

    func saveSucceeded(_ result: ScreenshotWorkspace.SaveResult) {
        guard saving else { return }
        redacting = false
        phase = .saved(result)
    }

    func saveFailed() {
        guard saving else { return }
        phase = .failed
    }

    func startCopyPNG() -> [RectF]? {
        guard canCopyPNG else { return nil }
        showingShortcuts = false
        phase = .copyingPNG
        return masks
    }

    func finishCopyPNG(_ result: RedactedPNGCopy.Result) {
        guard copyingPNG else { return }
        if result == .copied { copiedMasks = masks }
        phase = .pngResult(result)
    }

    func clearCopyConfirmation() {
        if pngResult == .copied { phase = .editing }
    }
}

private extension RedactedPNGCopy.Result {
    var message: String {
        switch self {
        case .copied: "Redacted PNG copied."
        case .clipboardChanged: "Clipboard changed. Your newer copy was kept."
        case .failed: "Couldn’t copy the PNG. Try again."
        }
    }
}

private extension ScreenshotWorkspace.SaveResult {
    var message: String {
        switch self {
        case .copied: "Image and pins saved to Reticle and copied."
        case .clipboardChanged: "Pins saved. Reticle kept your newer clipboard contents."
        case .savedOnly: "Pins saved. The image couldn’t be copied."
        }
    }
}

@MainActor
final class ScreenshotEditorController: NSWindowController, NSWindowDelegate {
    let draft = ScreenshotDraft()
    private let onSave: @MainActor (ScreenshotDraft.Submission) async throws -> ScreenshotWorkspace.SaveResult
    private var onClose: (@MainActor () -> Void)?
    private var dismissal: Task<Void, Never>?
    private let confirmationDuration: Duration
    private let imageCopy: RedactedPNGCopy?
    private var copyTask: Task<Void, Never>?

    init(image: CGImage, filename: String, confirmationDuration: Duration = .milliseconds(1100),
         imageCopy: RedactedPNGCopy? = nil,
         onSave: @escaping @MainActor (ScreenshotDraft.Submission) async throws -> ScreenshotWorkspace.SaveResult,
         onClose: @escaping @MainActor () -> Void) {
        self.confirmationDuration = confirmationDuration
        self.imageCopy = imageCopy
        self.onSave = onSave
        self.onClose = onClose
        let win = ScreenshotWindow(image: image, filename: filename, draft: draft)
        super.init(window: win)
        win.delegate = self
        win.save = { [weak self] in self?.save() }
        win.copyPNG = { [weak self] in self?.copyRedactedPNG() }
        win.center()
    }

    func copyRedactedPNG() {
        guard onClose != nil, let origin = window, let imageCopy, let masks = draft.startCopyPNG() else { return }
        let revision = imageCopy.revision()
        copyTask?.cancel()
        copyTask = Task { [weak self, weak origin] in
            let result = await imageCopy.copy(masks, replacing: revision)
            guard !Task.isCancelled, let self, let origin, self.window === origin, self.onClose != nil else { return }
            self.draft.finishCopyPNG(result)
            self.announce(result.message, in: origin)
            // Keep the editor open. Only the temporary success label expires.
            guard result == .copied else { return }
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            self.draft.clearCopyConfirmation()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func save() {
        // A copy in another app can land before the queued task even starts.
        guard onClose != nil, let origin = window,
              let submission = draft.startSave(replacing: imageCopy?.revision()) else { return }
        Task { [self, origin] in
            do {
                let result = try await onSave(submission)
                guard onClose != nil, window === origin else { return }
                draft.saveSucceeded(result)
                announce(result.message, in: origin)
                if result == .copied { dismissAfterConfirmation(origin) }
            } catch {
                guard onClose != nil, window === origin else { return }
                draft.saveFailed()
                announce("Couldn’t save. Your pins are still here. Press Command S to retry.", in: origin)
            }
        }
    }

    // Keep dismissal local to this image even if the user opens another one.
    private func dismissAfterConfirmation(_ origin: NSWindow) {
        guard confirmationDuration > .zero else { origin.close(); return }
        dismissal = Task { [weak self, weak origin, confirmationDuration] in
            do { try await Task.sleep(for: confirmationDuration) } catch { return }
            guard let self, let origin, self.onClose != nil, self.window === origin else { return }
            origin.close()
        }
    }

    private func announce(_ text: String, in window: NSWindow) {
        guard window.isKeyWindow else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
    }

    func shouldAllowTermination() -> Bool {
        guard !draft.saving, !draft.copyingPNG, !draft.dragging else { return false }
        guard draft.hasChanges else { return true }
        let alert = NSAlert()
        alert.messageText = "Discard changes to “\(window?.title ?? "this image")”?"
        alert.informativeText = draft.masks.isEmpty
            ? "Your notes will be lost. The original image won’t change."
            : "Your pins and redactions will be lost. The original image won’t change."
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { shouldAllowTermination() }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        dismissal?.cancel()
        copyTask?.cancel()
        let callback = onClose
        onClose = nil
        callback?()
    }
}

/// Reticle is a menu bar app. These shortcuts are local to this window.
@MainActor
private final class ScreenshotWindow: NSWindow {
    static let minimum = CGSize(width: 708, height: 446)
    let draft: ScreenshotDraft
    let pixels: CGSize
    var save: () -> Void = {}
    var copyPNG: () -> Void = {}
    private let preview: Bool
    override var backingScaleFactor: CGFloat { preview ? 2 : super.backingScaleFactor }

    init(image: CGImage, filename: String, draft: ScreenshotDraft, preview: Bool = false) {
        self.draft = draft
        self.preview = preview
        pixels = CGSize(width: image.width, height: image.height)
        let width = max(Self.minimum.width, min(1060, 300 + (550 * pixels.width / pixels.height).rounded()))
        let height = 144 + ((width - 300) * pixels.height / pixels.width).rounded()
        let size = CGSize(width: width, height: max(Self.minimum.height, min(656, height)))
        super.init(contentRect: CGRect(origin: .zero, size: size),
                   styleMask: [.titled, .resizable, .miniaturizable, .closable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isRestorable = false
        title = filename
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = NSColor(white: 0.115, alpha: 1)
        titlebarAppearsTransparent = true
        contentMinSize = Self.minimum
        let root = ScreenshotPane(image: image, draft: draft, save: { [weak self] in self?.save() },
                                  copyPNG: { [weak self] in self?.copyPNG() },
                                  close: { [weak self] in self?.performClose(nil) })
            .environment(\.colorScheme, .dark)
            .transformEnvironment(\.displayScale) { if preview { $0 = 2 } }
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        contentView = host
        setContentSize(size)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if draft.dragging, flags.contains(.command) { return true }
        if flags == .command, event.charactersIgnoringModifiers == "w" {
            if !event.isARepeat { performClose(nil) }
            return true
        }
        if flags == .command, event.charactersIgnoringModifiers == "s" {
            if !event.isARepeat { save() }
            return true
        }
        if flags == .command, event.charactersIgnoringModifiers == "c", draft.imageOnly {
            if draft.canCopyPNG, !event.isARepeat { copyPNG() }
            return true
        }
        if draft.locked { return super.performKeyEquivalent(with: event) }
        if flags.contains([.command, .option]), !flags.contains(.control) {
            let amount: CGFloat = flags.contains(.shift) ? 10 : 1
            switch event.keyCode {
            case 123: draft.nudge(dx: -amount, dy: 0, pixels: pixels)
            case 124: draft.nudge(dx: amount, dy: 0, pixels: pixels)
            case 125: draft.nudge(dx: 0, dy: amount, pixels: pixels)
            case 126: draft.nudge(dx: 0, dy: -amount, pixels: pixels)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        if flags == [.command, .shift] {
            switch event.charactersIgnoringModifiers {
            case "+": draft.zoom = min(32, draft.zoom * 2)
            case "Z", "z":
                if draft.redacting { if !event.isARepeat { draft.redoMask() } }
                else { firstResponder?.undoManager?.redo() }
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        guard flags == .command else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers {
        case "/": if !event.isARepeat { draft.showingShortcuts.toggle() }
        case "r": if !event.isARepeat { draft.setRedacting(!draft.redacting) }
        case "[": draft.step(-1)
        case "]": draft.step(1)
        case "0": draft.zoom = 1
        case "-", "−": draft.zoom = max(1, draft.zoom / 2)
        case "=", "+": draft.zoom = min(32, draft.zoom * 2)
        case "n":
            guard !event.isARepeat else { return true }
            if draft.redacting { draft.coverCenter(in: pixels) }
            else { draft.begin(RectF(x: floor(pixels.width / 2), y: floor(pixels.height / 2), width: 1, height: 1)) }
        case "a": (firstResponder as? NSTextView)?.selectAll(nil)
        case "c": if draft.editing != nil { (firstResponder as? NSTextView)?.copy(nil) }
        case "x": (firstResponder as? NSTextView)?.cut(nil)
        case "v": (firstResponder as? NSTextView)?.paste(nil)
        case "z":
            if draft.redacting { if !event.isARepeat { draft.undoMask() } }
            else { firstResponder?.undoManager?.undo() }
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func cancelOperation(_ sender: Any?) {
        if draft.showingShortcuts { draft.showingShortcuts = false }
        else if draft.redacting { draft.setRedacting(false) }
        else if draft.editing != nil { draft.finish() }
        else { performClose(sender) }
    }
}

private struct ScreenshotViewport: NSViewRepresentable {
    let image: CGImage
    let draft: ScreenshotDraft
    let viewport: CGSize
    let inset: CGFloat

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = ScreenshotCanvas(image: image, draft: draft)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let canvas = scroll.documentView as? ScreenshotCanvas else { return }
        let layout = ScreenshotLayout(pixels: CGSize(width: image.width, height: image.height),
                                      viewport: viewport, zoom: draft.zoom, inset: inset)
        let active = draft.editing
        var visible = draft.notes
        if let active, draft.isNew { visible.append(active) }
        canvas.update(layout: layout, pins: visible, editing: active, masks: draft.masks,
                      redacting: draft.redacting, locked: draft.locked)
    }
}

/// AppKit gives the drag one coordinate space, including mouse-up beyond the
/// image or window. Never infer pixels from the display's backing scale.
@MainActor
final class ScreenshotCanvas: NSView {
    private let image: CGImage
    private let draft: ScreenshotDraft
    private(set) var projection: ScreenshotLayout
    private var pins: [ScreenshotNote] = []
    private var selected: UUID?
    private var masks: [RectF] = []
    private var redacting = false
    private var locked = false
    private var anchor: CGPoint?
    private weak var previousResponder: NSResponder?
    private var selection: RectF? { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(image: CGImage, draft: ScreenshotDraft) {
        self.image = image
        self.draft = draft
        projection = ScreenshotLayout(pixels: CGSize(width: image.width, height: image.height), viewport: .zero)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Screenshot, \(image.width) by \(image.height) pixels")
        setAccessibilityHelp("Command N places a pin at the center. Command Option and arrow keys move it by one pixel.")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(layout: ScreenshotLayout, pins: [ScreenshotNote], editing: ScreenshotNote?,
                masks: [RectF], redacting: Bool, locked: Bool) {
        let resized = projection != layout
        let maskFocus = redacting && !locked && (!self.redacting || self.masks != masks)
        var markers = pins
        if let editing, let index = markers.firstIndex(where: { $0.id == editing.id }) {
            markers[index] = editing
        }
        // Text input must not redraw a multi-megapixel image on every key.
        guard resized || selected != editing?.id || self.masks != masks || self.redacting != redacting || self.locked != locked ||
                !self.pins.elementsEqual(markers, by: { $0.id == $1.id && $0.bounds == $1.bounds }) else { return }
        selected = editing?.id
        self.pins = markers
        self.masks = masks
        self.redacting = redacting
        self.locked = locked
        if maskFocus { window?.makeFirstResponder(self) }
        setAccessibilityHelp(redacting
            ? "Drag to cover pixels. Command N adds a centered area. Arrow keys move it. Option and arrow keys resize it."
            : "Command N places a pin at the center. Command Option and arrow keys move it by one pixel.")
        let target = redacting ? masks.last : editing?.bounds
        var focus = target.map(layout.rect) ?? layout.frame
        if resized {
            if target == nil, !visibleRect.isEmpty, !projection.frame.isEmpty {
                // A second zoom should keep the point the user scrolled to.
                let x = (visibleRect.midX - projection.frame.minX) / projection.scale
                let y = (visibleRect.midY - projection.frame.minY) / projection.scale
                focus = layout.rect(RectF(x: x, y: y, width: 0, height: 0))
            }
            projection = layout
            setFrameSize(layout.document)
        }
        window?.invalidateCursorRects(for: self)
        if let clip = enclosingScrollView?.contentView {
            if resized || (target != nil && !visibleRect.contains(CGPoint(x: focus.midX, y: focus.midY))) {
                scroll(CGPoint(x: focus.midX - clip.bounds.width / 2, y: focus.midY - clip.bounds.height / 2))
            }
        }
        needsDisplay = true
    }

    override func resetCursorRects() {
        guard !locked else { return }
        addCursorRect(projection.frame, cursor: .crosshair)
        guard !redacting else { return }
        for pin in pins { addCursorRect(badge(pin), cursor: .pointingHand) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            if !event.isARepeat { cancelOperation(nil) }
            return
        }
        guard draft.redacting, event.modifierFlags.intersection([.control, .command]).isEmpty,
              (123...126).contains(event.keyCode) else { return super.keyDown(with: event) }
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        let dx = event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0
        let dy = event.keyCode == 126 ? -step : event.keyCode == 125 ? step : 0
        draft.nudge(dx: dx, dy: dy, pixels: projection.pixels, resize: event.modifierFlags.contains(.option))
    }

    override func mouseDown(with event: NSEvent) {
        guard !draft.locked, !draft.dragging else { return }
        let p = convert(event.locationInWindow, from: nil)
        if !draft.redacting, let pin = pins.last(where: { badge($0).contains(p) }) {
            draft.edit(pin.id)
        } else if projection.frame.contains(p) {
            previousResponder = window?.firstResponder
            window?.makeFirstResponder(self)
            anchor = p
            draft.startDrag()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        guard anchor != nil else { window?.cancelOperation(sender); return }
        anchor = nil
        selection = nil
        draft.endDrag(nil)
        window?.makeFirstResponder(previousResponder)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        autoscroll(with: event)
        selection = projection.selection(from: anchor, to: convert(event.locationInWindow, from: nil),
                                          redacting: draft.redacting)
    }

    override func mouseUp(with event: NSEvent) {
        defer { anchor = nil; selection = nil }
        guard let anchor else { return }
        draft.endDrag(projection.selection(from: anchor, to: convert(event.locationInWindow, from: nil),
                                           redacting: draft.redacting))
    }

    private func badge(_ pin: ScreenshotNote) -> CGRect {
        let target = projection.rect(pin.bounds)
        let x = pin.isPoint ? target.midX : min(target.midX, target.minX + 10)
        let y = target.minY >= 30 ? target.minY - 17 : target.maxY + 17
        return CGRect(x: x - 12, y: min(bounds.height - 26, y - 12), width: 24, height: 24)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = projection.frame
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = projection.scale > 1 ? .none : .high
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()

        let blue = ReticleTheme.badgeNS(for: .blue)
        for (index, pin) in pins.enumerated() {
            highlight(pin.bounds, in: ctx)
            let circle = badge(pin)
            let active = pin.id == selected
            ctx.setFillColor((active ? NSColor.white : blue).cgColor)
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: ReticleTheme.outerHaloCG)
            ctx.fillEllipse(in: circle)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setStrokeColor((active ? blue : NSColor.white).cgColor)
            ctx.setLineWidth(2)
            ctx.strokeEllipse(in: circle.insetBy(dx: 1, dy: 1))
            let text = NSAttributedString(string: String(index + 1), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: index < 99 ? 12 : 9, weight: .bold),
                .foregroundColor: active ? NSColor.black : NSColor.white
            ])
            let size = text.size()
            text.draw(at: CGPoint(x: circle.midX - size.width / 2, y: circle.midY - size.height / 2))
        }
        if let selection, !redacting { highlight(selection, in: ctx) }
        // Round out only in device space to prevent subpixel seams. The saved
        // rectangles keep their original, unscaled integral image coordinates.
        if !masks.isEmpty || (redacting && selection != nil) {
            ctx.saveGState()
            ctx.setShouldAntialias(false)
            ctx.clip(to: rect)
            if redacting, !locked, let active = selection ?? masks.last {
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.stroke(projection.rect(active).insetBy(dx: -1, dy: -1), width: 1)
            }
            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            func cover(_ area: RectF) {
                let pixels = ctx.convertToDeviceSpace(projection.rect(area)).integral
                ctx.fill(ctx.convertToUserSpace(pixels))
            }
            for area in masks { cover(area) }
            if redacting, let selection { cover(selection) }
            ctx.restoreGState()
        }
    }

    private func highlight(_ area: RectF, in ctx: CGContext) {
        let rect = projection.rect(area)
        let point = area.width == 1 && area.height == 1
        let path = point ? CGPath(ellipseIn: CGRect(x: rect.midX - 3, y: rect.midY - 3, width: 6, height: 6), transform: nil)
            : CGPath(rect: rect.insetBy(dx: -1, dy: -1), transform: nil)
        ctx.setFillColor(point ? ReticleTheme.selectionAccentCG : ReticleTheme.selectionHoverFillCG)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(3.5)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.setStrokeColor(ReticleTheme.selectionAccentCG)
        ctx.setLineWidth(1.75)
        ctx.addPath(path)
        ctx.strokePath()
    }
}

private struct ScreenshotPane: View {
    let image: CGImage
    let draft: ScreenshotDraft
    let save: () -> Void
    let copyPNG: () -> Void
    let close: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let compact = size.width < 920 || size.height < 500
            let sidebar: CGFloat = compact ? min(260, max(200, floor(size.width * 0.28))) : 260
            let inset: CGFloat = min(20, 10 + max(0, size.width - ScreenshotWindow.minimum.width) / 20)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        GeometryReader { canvas in
                            ScreenshotViewport(image: image, draft: draft, viewport: canvas.size, inset: inset)
                        }
                        .background(Color(nsColor: ReticleTheme.surfaceElevatedNS))
                        if !compact {
                            controls(compact: false)
                                .padding(.horizontal, 20)
                                .frame(height: 38)
                        }
                    }
                    Divider()
                    ScreenshotInspector(draft: draft, compact: compact)
                        .frame(width: sidebar)
                        .background(Color(red: 0.145, green: 0.15, blue: 0.167))
                }
                .disabled(draft.locked)
                Divider()
                HStack(spacing: compact ? 12 : 20) {
                    if let result = draft.saved, result != .copied {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(result.message)
                            Text("Open Review Feedback to copy the pin text.").foregroundStyle(.secondary)
                        }
                        .font(.callout)
                        Spacer(minLength: 0)
                        Button("Done", action: close).controlSize(.large).help("Close this image (⌘W)")
                    } else {
                        if compact {
                            controls(compact: true)
                            Divider().frame(height: 26)
                        }
                        if draft.imageOnly { imageDestination(compact: compact) }
                        else { destinations(compact: compact) }
                        if !compact { Divider().frame(height: 32) }
                        saveAction(compact: compact)
                    }
                }
                .frame(minHeight: 32)
                .padding(.horizontal, compact ? 12 : 20)
                .padding(.vertical, compact ? 9 : 14)
            }
        }
        .background(Color(red: 0.113, green: 0.117, blue: 0.13))
    }

    private func controls(compact: Bool) -> some View {
        let dimensions = "\(image.width) × \(image.height) px"
        return HStack(spacing: compact ? 8 : 12) {
            if !compact {
                Text(verbatim: dimensions).monospacedDigit()
                Spacer(minLength: 0)
            }
            Picker("Tool", selection: Binding(get: { draft.redacting }, set: draft.setRedacting)) {
                Text("Pin").tag(false)
                Text("Redact").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: compact ? 138 : 150)
            .help("Switch between pinning and covering pixels (⌘R)")
            if !compact { Spacer(minLength: 0) }
            Button("Zoom out", systemImage: "minus.magnifyingglass") { draft.zoom /= 2 }
                .labelStyle(.iconOnly)
                .disabled(draft.zoom == 1)
                .help("Zoom out (⌘−)")
            Button(draft.zoom == 1 ? "Fit" : "\(Int(draft.zoom))×") { draft.zoom = 1 }
                .frame(width: 24)
                .help("Fit \(dimensions) to the window (⌘0)")
            Button("Zoom in", systemImage: "plus.magnifyingglass") { draft.zoom *= 2 }
                .labelStyle(.iconOnly)
                .disabled(draft.zoom == 32)
                .help("Zoom in (⌘+)")
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .foregroundStyle(.white.opacity(0.78))
        .disabled(draft.dragging || draft.locked)
    }

    @ViewBuilder
    private func destinations(compact: Bool) -> some View {
        let clipboard = "Annotated PNG + Markdown notes"
        let detail = "Reticle saves a full-size copy for connected agents. Your original file stays unchanged."
        if compact {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                GridRow {
                    Text("Connected agents").foregroundStyle(.white.opacity(0.7))
                    Text(draft.agentSummary)
                }
                GridRow {
                    Text("Clipboard").foregroundStyle(.white.opacity(0.7))
                    Text(clipboard)
                }
            }
            .font(.system(size: 11))
            .lineLimit(1)
            .minimumScaleFactor(0.92)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(detail)
        } else {
            HStack(spacing: 10) {
                Image(systemName: "person.2").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connected agents").fontWeight(.medium)
                    Text(draft.agentSummary).foregroundStyle(.white.opacity(0.74))
                }
            }
            .font(.callout)
            .help(detail)
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                Image(systemName: "clipboard").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(draft.saved == .copied ? "On the clipboard" : "Clipboard").fontWeight(.medium)
                    Text(clipboard).foregroundStyle(.white.opacity(0.74))
                }
            }
            .font(.callout)
        }
    }

    private func imageDestination(compact: Bool) -> some View {
        let changed = draft.pngResult == .clipboardChanged
        let failed = draft.pngResult == .failed
        let count = draft.masks.count
        return HStack(spacing: compact ? 7 : 10) {
            Image(systemName: changed || failed ? "exclamationmark.triangle" : "clipboard")
                .foregroundStyle(changed || failed ? .orange : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                if changed || failed {
                    Text(changed ? "Clipboard changed" : "Couldn’t copy the PNG").fontWeight(.medium)
                    Text(changed ? "Your newer copy was kept. Try ⌘C again." : "Your redactions are intact. Try again.")
                } else {
                    Text(count == 0 ? "Clipboard only" : count == 1
                         ? "Clipboard only · 1 area covered" : "Clipboard only · \(count) areas covered")
                        .fontWeight(.medium)
                    Text("Reticle won’t save it or share it with agents.").foregroundStyle(.white.opacity(0.74))
                }
            }
        }
        .font(.system(size: compact ? 11 : 12))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func saveAction(compact: Bool) -> some View {
        let png = draft.imageOnly
        let width: CGFloat = compact ? (png ? 176 : 136) : 220
        if draft.saved == .copied || draft.pngResult == .copied {
            Label(png ? "Redacted PNG Copied" : "Saved & Copied", systemImage: "checkmark.circle.fill")
                .font(.system(size: compact ? 12 : 14, weight: .semibold))
                .foregroundStyle(.mint)
                .frame(width: width, height: 32)
                .background(.mint.opacity(0.12), in: .rect(cornerRadius: 8))
        } else {
            let title = png ? (draft.copyingPNG ? "Copying…" : "Copy Redacted PNG")
                : draft.saving ? "Saving…" : draft.failed ? "Try Again" : "Save & Copy"
            Button(action: png ? copyPNG : save) {
                HStack(spacing: 7) {
                    if !png {
                        Image(systemName: draft.failed ? "arrow.clockwise" : "doc.on.doc")
                    }
                    Text(title).font(.system(size: compact && png ? 12 : 13, weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.9)
                    if !compact || png {
                        Spacer(minLength: 0)
                        Text(png ? "⌘C" : "⌘S").opacity(0.8)
                    }
                }
                .padding(.horizontal, compact ? 8 : 14)
                .frame(width: width, height: 32)
            }
            .buttonStyle(CopyPreviewStyle())
            .fixedSize()
            .accessibilityLabel(png ? "Copy redacted PNG" : draft.failed ? "Retry save and copy" : "Save and copy")
            .accessibilityHint(png ? "Copies only the image. No session or sharing with connected agents."
                               : draft.hasText ? "Includes the note you’re editing." : "Copies an annotated PNG and Markdown notes.")
            .help(png ? "Copy only the redacted image (⌘C)" : "Save for connected agents and copy the annotated PNG and Markdown notes (⌘S)")
            .disabled(png ? !draft.canCopyPNG : !draft.canSave)
        }
    }
}

private struct ScreenshotInspector: View {
    @Bindable var draft: ScreenshotDraft
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: compact ? 9 : 12) {
                Text(draft.redacting ? "Redactions" : "Pins")
                    .font(.system(size: compact ? 14 : 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if compact { shortcuts }
                if draft.redacting {
                    Button("Undo redaction", systemImage: "arrow.uturn.backward") { draft.undoMask() }
                        .disabled(!draft.canUndoMask).help("Undo redaction (⌘Z)")
                    Button("Redo redaction", systemImage: "arrow.uturn.forward") { draft.redoMask() }
                        .disabled(!draft.canRedoMask).help("Redo redaction (⇧⌘Z)")
                } else {
                    Button("Previous pin", systemImage: "chevron.up") { draft.step(-1) }
                        .disabled(draft.notes.isEmpty).help("Previous pin (⌘[)")
                    Button("Next pin", systemImage: "chevron.down") { draft.step(1) }
                        .disabled(draft.notes.isEmpty).help("Next pin (⌘])")
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(compact ? 12 : 18)
            if draft.redacting {
                redactions
            } else if draft.editing == nil && draft.notes.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "cursorarrow.and.square.on.square.dashed")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 6)
                    Text(compact ? "Click to add a pin" : "Click the image to add a pin").font(.headline)
                    Text("Drag to mark an area.").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 10) {
                            ForEach(Array(draft.notes.enumerated()), id: \.element.id) { index, note in
                                ScreenshotRow(draft: draft, note: note, number: index + 1, compact: compact)
                                    .id(note.id)
                            }
                            if let note = draft.editing, draft.isNew {
                                ScreenshotRow(draft: draft, note: note, number: draft.notes.count + 1, compact: compact)
                                    .id(note.id)
                            }
                        }
                        .padding(.horizontal, compact ? 7 : 12)
                        .padding(.bottom, 12)
                    }
                    .onChange(of: draft.editing?.id) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                }
            }
            if draft.failed {
                Label("Couldn’t save. Your pins are still here.", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, compact ? 12 : 18)
                    .padding(.bottom, compact ? 12 : 0)
            }
            if !compact { shortcuts }
        }
    }

    private var shortcuts: some View {
        Button { draft.showingShortcuts.toggle() } label: {
            if compact {
                Image(systemName: "keyboard").foregroundStyle(.white.opacity(0.75))
            } else {
                HStack {
                    Label(keyboardHint, systemImage: "keyboard")
                    Spacer()
                    Image(systemName: "chevron.up").font(.caption)
                }
                .font(.callout)
                .foregroundStyle(.white.opacity(0.72))
                .padding(.horizontal, 18)
                .frame(height: 38)
                .contentShape(.rect)
            }
        }
        .buttonStyle(.plain)
        .opacity(draft.locked ? 0 : 1)
        .accessibilityLabel("Keyboard shortcuts")
        .help("Keyboard shortcuts (⌘/)")
        .popover(isPresented: $draft.showingShortcuts, arrowEdge: compact ? .top : .bottom) {
            VStack(alignment: .leading, spacing: 9) {
                Text("Keyboard Shortcuts").font(.headline)
                LabeledContent("Switch Pin / Redact", value: "⌘R")
                if draft.redacting {
                    LabeledContent("Cover the center", value: "⌘N")
                    LabeledContent("Move newest area", value: "Arrows")
                    LabeledContent("Resize newest area", value: "⌥ + arrows")
                    LabeledContent("Step by 10 pixels", value: "Hold ⇧")
                    LabeledContent("Undo / redo", value: "⌘Z   ⇧⌘Z")
                    LabeledContent("Back to Pins", value: "Esc")
                } else {
                    LabeledContent("Pin the center", value: "⌘N")
                    LabeledContent("Previous / next pin", value: "⌘[   ⌘]")
                    LabeledContent("Move 1 pixel", value: "⌥⌘ + arrows")
                    LabeledContent("Move 10 pixels", value: "⇧⌥⌘ + arrows")
                    LabeledContent("Keep note", value: "Return")
                    LabeledContent("New line", value: "⇧ Return")
                }
                Divider()
                LabeledContent("Zoom out / in", value: "⌘−   ⌘+")
                LabeledContent("Fit image", value: "⌘0")
                if draft.imageOnly { LabeledContent("Copy redacted PNG", value: "⌘C") }
                LabeledContent("Save & Copy with pins", value: "⌘S")
                LabeledContent("Keyboard shortcuts", value: "⌘/")
            }
            .frame(width: 246)
            .padding(16)
        }
    }

    private var keyboardHint: String {
        if draft.redacting { return draft.masks.isEmpty ? "⌘N to cover the center" : "Arrows to move the area" }
        return draft.editing == nil ? "⌘N to pin the center" : "⌥⌘ + arrows to move pin"
    }

    private var redactions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Drag to cover an area").font(.headline)
                    Text(draft.imageOnly
                         ? "Only the pixels you mark turn black. The original file stays unchanged."
                         : "Only the pixels you mark turn black. The filename and your notes stay visible.")
                        .foregroundStyle(.secondary)
                }
                if let area = draft.masks.last {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Label {
                            Text("Area \(draft.masks.count)").fontWeight(.medium)
                        } icon: {
                            RoundedRectangle(cornerRadius: 2).fill(.black).frame(width: 16, height: 11)
                                .overlay { RoundedRectangle(cornerRadius: 2).strokeBorder(.white.opacity(0.4)) }
                        }
                        Text(verbatim: area.pixelDescription).font(.callout).monospacedDigit()
                        Text("⌥ + arrows to resize").foregroundStyle(.secondary).font(.callout)
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    if draft.notes.isEmpty {
                        Text("Add a pin to save and share with agents.").foregroundStyle(.secondary)
                    } else if draft.masks.isEmpty {
                        Text("Return to Pins to save without redactions.").foregroundStyle(.secondary)
                    }
                    Button("Back to Pins") { draft.setRedacting(false) }
                        .disabled(draft.dragging)
                        .help("Return to pinning (Esc)")
                }
            }
            .padding(.horizontal, compact ? 12 : 18)
            .padding(.bottom, 10)
        }
    }
}

private struct ScreenshotRow: View {
    let draft: ScreenshotDraft
    let note: ScreenshotNote
    let number: Int
    let compact: Bool
    @State private var hovered = false
    @State private var showPosition = false

    private var active: Bool { draft.editing?.id == note.id }
    private var blue: Color { Color(nsColor: ReticleTheme.badgeNS(for: .blue)) }

    @ViewBuilder
    var body: some View {
        if let editing = draft.editing, active {
            VStack(alignment: .leading, spacing: 9) {
                header
                ScreenshotNoteField(draft: draft, note: editing, number: number)
                    .frame(height: 74)
                    .background(.black.opacity(0.3), in: .rect(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(blue, lineWidth: 1.5) }
                    .overlay(alignment: .topLeading) {
                        if editing.comment.isEmpty {
                            Text("What should change?").foregroundStyle(.secondary)
                                .padding(9).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                HStack(spacing: 4) {
                    if draft.hasText {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark").foregroundStyle(.mint).accessibilityHidden(true)
                            Text(compact ? "Included in save" : "Included in Save & Copy")
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.78))
                    } else {
                        Text("⇧↩  New line").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("Done  ↩") { draft.finish() }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.9))
                        .disabled(!draft.hasText)
                        .help("Finish editing this note without sharing it (Return)")
                }
                .frame(minHeight: 22)
            }
            .padding(9)
            .background(.black.opacity(0.20), in: .rect(cornerRadius: 10))
        } else if draft.locked {
            summary
        } else {
            Button { draft.edit(note.id) } label: {
                summary
            }
            .buttonStyle(.plain)
            .background(.white.opacity(hovered ? 0.06 : 0), in: .rect(cornerRadius: 10))
            .onHover { hovered = $0 }
            .accessibilityLabel("Edit pin \(number), \(note.comment)")
            .help("Edit pin \(number)")
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 9) {
            header
            Text(verbatim: note.comment).lineLimit(3).lineSpacing(1).multilineTextAlignment(.leading)
        }
        .padding(9)
        .contentShape(.rect)
    }

    private var header: some View {
        let current = active ? draft.editing ?? note : note
        let size = current.isPoint ? "Point" : "\(Int(current.bounds.width)) × \(Int(current.bounds.height)) px"
        return HStack(spacing: 8) {
            Text(verbatim: String(number))
                .font(.caption.bold())
                .frame(minWidth: 22, minHeight: 22)
                .foregroundStyle(active ? .black : .white)
                .background(active ? Color.white : blue, in: Circle())
                .overlay { Circle().strokeBorder(active ? blue : .clear, lineWidth: 2) }
            if compact && active {
                Button { showPosition.toggle() } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: size)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.system(size: 11)).monospacedDigit()
                }
                .buttonStyle(.borderless)
                .help("Show pixel coordinates")
                .popover(isPresented: $showPosition) {
                    Text(verbatim: current.position).monospacedDigit().padding(12)
                }
            } else {
                Text(verbatim: compact ? size : current.position)
                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                    .help(current.position)
            }
            Spacer(minLength: 0)
            if active {
                Button("Remove pin", systemImage: draft.isNew ? "xmark" : "trash") { draft.remove() }
                    .buttonStyle(.borderless).labelStyle(.iconOnly)
                    .help(draft.isNew ? "Discard draft" : "Remove pin")
            } else if hovered && !draft.locked {
                Image(systemName: "pencil").foregroundStyle(.secondary)
            }
        }
    }
}

private struct ScreenshotNoteField: NSViewRepresentable {
    let draft: ScreenshotDraft
    let note: ScreenshotNote
    let number: Int

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let field = NoteTextView()
        field.setAccessibilityLabel("Note for pin \(number)")
        field.setAccessibilityHelp("Return keeps this note. Shift Return adds a line.")
        field.isRichText = false
        field.allowsUndo = true
        field.drawsBackground = false
        field.textContainerInset = CGSize(width: 4, height: 8)
        field.font = .systemFont(ofSize: 13.5)
        field.textColor = .white
        field.autoresizingMask = .width
        field.isVerticallyResizable = true
        field.isHorizontallyResizable = false
        field.textContainer?.widthTracksTextView = true
        field.string = note.comment
        field.changed = { draft.type($0, for: note.id) }
        field.done = {
            if draft.editing?.id == note.id { draft.finish() }
        }
        scroll.documentView = field
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    private final class NoteTextView: NSTextView {
        var changed: (String) -> Void = { _ in }
        var done: () -> Void = {}

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }

        override func didChangeText() {
            super.didChangeText()
            changed(string)
        }

        override func keyDown(with event: NSEvent) {
            if !hasMarkedText() {
                switch event.keyCode {
                case 36, 76:
                    if event.modifierFlags.contains(.shift) { insertNewline(nil) }
                    else if !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { done() }
                    return
                case 53: done(); return
                case 48:
                    if event.modifierFlags.contains(.shift) { window?.selectPreviousKeyView(self) }
                    else { window?.selectNextKeyView(self) }
                    return
                default: break
                }
            }
            super.keyDown(with: event)
        }
    }
}

extension ScreenshotEditorController {
    static func renderPreview(image: CGImage, to url: URL, state: String = "draft") throws {
        let rep = try previewBitmap(image: image, state: state)
        guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: url, options: .atomic)
    }

    static func previewBitmap(image: CGImage, state: String) throws -> NSBitmapImageRep {
        guard ["empty", "draft", "pins", "compact"].contains(state) else { throw CocoaError(.fileWriteInvalidFileName) }
        let draft = ScreenshotDraft()
        func pin(_ rect: CGRect, _ comment: String) {
            let scaled = rect.applying(CGAffineTransform(scaleX: CGFloat(image.width) / 1280, y: CGFloat(image.height) / 800))
            draft.begin(RectF(cgRect: scaled.integral))
            if let id = draft.editing?.id { draft.type(comment, for: id) }
        }
        if state != "empty" {
            pin(CGRect(x: 1112, y: 501, width: 64, height: 40), "Leave metadata off by default.")
            pin(CGRect(x: 996, y: 640, width: 180, height: 64), "Show the format on this button, like “Export PNG”.")
            if state == "pins" { draft.finish() }
        }
        let win = ScreenshotWindow(image: image, filename: "Daylight.png", draft: draft, preview: true)
        defer { win.close() }
        if state == "compact" { win.setContentSize(ScreenshotWindow.minimum) }
        return try bitmap(of: win)
    }

    /// Draw this window and its controls only. No display pixels are read.
    static func bitmap(of window: NSWindow) throws -> NSBitmapImageRep {
        window.layoutIfNeeded()
        guard let view = window.contentView?.superview else { throw CocoaError(.fileWriteUnknown) }
        view.layoutSubtreeIfNeeded()
        let size = view.bounds.size
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { throw CocoaError(.fileWriteUnknown) }
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }
}
