import AppKit
import ReticleCore
import ReticleInspect
import XCTest
#if SWIFT_PACKAGE
@testable import ReticleApp
#endif

/// Native controls in unpresented windows. No event taps, permission prompts or desktop capture.
@MainActor
final class OffscreenSession {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("reticle-ui-\(UUID().uuidString)")
    let coordinator: OverlayCoordinator
    let panel: OverlayCanvasPanel
    let composer: PopoverComposerPanel
    let toolbar: ToolbarPanel
    let editorView: PopoverComposerView
    let text: NSTextView
    let tools: ToolbarContentView
    let pasteboard: NSPasteboard

    var canvas: OverlayCanvasView { panel.canvasView }

    init(
        size: NSSize = NSSize(width: 800, height: 600),
        viewport: RectF = RectF(x: 60, y: 40, width: 520, height: 420),
        annotations: [Annotation] = []
    ) throws {
        _ = NSApplication.shared
        let store = AnnotationStore(homeDir: directory.path)
        let cache = ClipCache(cacheDir: directory.appendingPathComponent("clips").path)
        pasteboard = NSPasteboard.withUniqueName()
        coordinator = OverlayCoordinator(store: store, clipCache: cache, pasteboard: pasteboard)
        let bounds = CGRect(x: 0, y: AXInspector.primaryDisplayHeight() - size.height, width: size.width, height: size.height)
        panel = OverlayCanvasPanel(contentRect: bounds, coordinator: coordinator)
        let surface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS, appName: "Fieldwork", windowTitle: "Team access", windowBounds: viewport
        )
        let data = AnnotationSession(id: "offline", title: AnnotationSession.deriveTitle(from: surface),
                                     surface: surface, annotations: annotations, frozen: false)
        coordinator.configureOffscreenSession(data, canvas: panel, mode: .region)
        composer = PopoverComposerPanel(coordinator: coordinator)
        toolbar = ToolbarPanel(coordinator: coordinator, anchorScreenRect: bounds)
        editorView = try XCTUnwrap(composer.contentView?.controls(of: PopoverComposerView.self).first)
        text = try XCTUnwrap(editorView.controls(of: NSTextView.self).first)
        tools = try XCTUnwrap(toolbar.contentView?.controls(of: ToolbarContentView.self).first)
    }

    func close() async throws {
        await coordinator.flushPendingPersistence()
        await coordinator.finishPendingCopy()
        pasteboard.releaseGlobally()
        for window in [panel, toolbar, composer] as [NSPanel] {
            XCTAssertFalse(window.isVisible)
            window.close()
        }
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func stage(_ draft: AnnotationDraft) throws {
        let snapshot = try XCTUnwrap(coordinator.session)
        coordinator.configureOffscreenSession(snapshot, canvas: panel, mode: .region, draft: draft, toolbar: toolbar)
        let number = (snapshot.annotations.map(\.pinNumber).max() ?? 0) + 1
        editorView.configureForDraft(draft, pinNumber: number, markerColor: .blue) {}
        sizeComposer()
    }

    func sizeComposer() {
        composer.setContentSize(NSSize(width: composer.frame.width, height: editorView.preferredHeight()))
        composer.layoutIfNeeded()
        editorView.layoutSubtreeIfNeeded()
        editorView.focusEditor(in: composer)
    }

    func type(_ string: String) {
        text.insertText(string, replacementRange: text.selectedRange())
    }

    func pressReturn(shift: Bool = false, time: TimeInterval = 0) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [],
            timestamp: time, windowNumber: composer.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        text.keyDown(with: event)
    }
}

extension NSView {
    @MainActor
    func controls<T: NSView>(of type: T.Type) -> [T] {
        guard !isHidden else { return [] }
        if let control = self as? T { return [control] }
        return subviews.flatMap { $0.controls(of: type) }
    }

    @MainActor
    func button(_ title: String) throws -> NSButton {
        try XCTUnwrap(controls(of: NSButton.self).first { $0.accessibilityLabel() == title }, title)
    }
}
