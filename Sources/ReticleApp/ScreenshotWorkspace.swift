import AppKit
import ReticleCore
import UniformTypeIdentifiers

/// Only an explicit paste command reads the pasteboard. Keep the bytes so a
/// subsequent clipboard change cannot substitute a different screenshot.
enum ScreenshotSource: Sendable {
    case file(URL)
    case image(Data, filename: String)

    @MainActor
    static func pasted(from board: NSPasteboard) -> Self? {
        let types: [(NSPasteboard.PasteboardType, String)] = [
            (.png, "png"), (.init(UTType.jpeg.identifier), "jpg"), (.tiff, "tiff"),
        ]
        for (type, ext) in types {
            if let data = board.data(forType: type), !data.isEmpty {
                return .image(data, filename: "Pasted Image.\(ext)")
            }
        }
        if let path = board.string(forType: .fileURL), let url = URL(string: path), url.isFileURL {
            return .file(url)
        }
        return nil
    }

    func decode() throws -> ScreenshotImport {
        switch self {
        case .file(let url): try ScreenshotImport(url: url)
        case .image(let data, let filename): try ScreenshotImport(data: data, filename: filename)
        }
    }
}

/// An image-only copy has no storage or Markdown dependency. The editor takes
/// the revision synchronously with the click, before even scheduling the render.
@MainActor
struct RedactedPNGCopy {
    enum Result { case copied, clipboardChanged, failed }

    let photo: ScreenshotImport
    let revision: @MainActor () -> Int
    let publish: @MainActor (NSPasteboardItem, Int) -> Bool

    func copy(_ masks: [RectF], replacing expected: Int) async -> Result {
        // redacting([]) intentionally returns the original for ordinary saves.
        guard !masks.isEmpty, !Task.isCancelled else { return .failed }
        guard revision() == expected else { return .clipboardChanged }
        let bytes = await Task.detached(priority: .userInitiated) { [photo] () -> Data? in
            guard let covered = try? photo.redacting(masks) else { return nil }
            return ImageRenderer.encodePNG(covered.image)
        }.value
        let item = NSPasteboardItem()
        guard !Task.isCancelled, let bytes, !bytes.isEmpty, item.setData(bytes, forType: .png) else { return .failed }
        guard revision() == expected else { return .clipboardChanged }
        return publish(item, expected) ? .copied : .failed
    }
}

@MainActor
final class ScreenshotWorkspace {
    private let exporter: PasteboardExporter
    private var editors: [UUID: ScreenshotEditorController] = [:]
    private var openPanel: NSOpenPanel?
    private var opening = 0

    var updateActivity: ReticleUpdater.Activity {
        if openPanel != nil { return .filePicker }
        return opening > 0 || !editors.isEmpty ? .image : .idle
    }

    init(exporter: PasteboardExporter) {
        self.exporter = exporter
    }

    func chooseFiles() {
        NSApp.activate(ignoringOtherApps: true)
        if let openPanel {
            openPanel.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Annotate"
        panel.message = "Choose a screenshot to annotate. Reticle keeps the original unchanged."
        openPanel = panel
        panel.begin { [weak self] response in
            guard let self, let panel = self.openPanel else { return }
            self.openPanel = nil
            if response == .OK { self.open(panel.urls.map(ScreenshotSource.file)) }
        }
    }

    func pasteImage(from board: NSPasteboard = .general) {
        guard let source = ScreenshotSource.pasted(from: board) else {
            let alert = NSAlert()
            alert.messageText = "No image on the clipboard"
            alert.informativeText = "Copy an image or open a PNG or JPEG file."
            alert.addButton(withTitle: "Open Image…")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn { chooseFiles() }
            return
        }
        open([source])
    }

    func open(_ sources: [ScreenshotSource]) {
        opening += 1
        Task { [weak self] in
            guard let self else { return }
            defer { self.opening -= 1 }
            for source in sources {
                do {
                    let photo = try await Task.detached(priority: .userInitiated) { try source.decode() }.value
                    let editor = self.makeEditor(for: photo)
                    NSApp.activate(ignoringOtherApps: true)
                    editor.showWindow(nil)
                    editor.window?.makeKeyAndOrderFront(nil)
                } catch {
                    let alert = NSAlert()
                    alert.messageText = "Couldn’t open the image"
                    alert.informativeText = error.localizedDescription
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
            }
        }
    }

    func makeEditor(
        for photo: ScreenshotImport,
        reportSaveIssue: (@MainActor (SaveResult) -> Void)? = nil
    ) -> ScreenshotEditorController {
        let id = UUID()
        let copy = RedactedPNGCopy(photo: photo, revision: { [exporter] in exporter.pasteboardRevision },
                                   publish: exporter.writePNGOnly)
        let editor = ScreenshotEditorController(image: photo.image, filename: photo.filename, imageCopy: copy) { [weak self] draft in
            guard let self, let revision = draft.pasteboardRevision else { throw CancellationError() }
            let outcome = try await self.save(photo, notes: draft.notes, masks: draft.masks, replacing: revision)
            if outcome != .copied { reportSaveIssue?(outcome) }
            return outcome
        } onClose: { [weak self] in
            self?.editors[id] = nil
        }
        editors[id] = editor
        return editor
    }

    enum SaveResult { case copied, clipboardChanged, savedOnly }

    func save(_ photo: ScreenshotImport, notes: [ScreenshotNote], masks: [RectF] = [],
              replacing revision: Int) async throws -> SaveResult {
        let store = exporter.store
        let (markdown, png) = try await Task.detached(priority: .userInitiated) {
            // Even the raw freeze, temporary files and pin crops must come
            // from the covered pixels. Never fall back to the original.
            let session = try photo.redacting(masks).save(notes: notes.map { ($0.bounds, $0.comment) }, to: store)
            // The import has already rendered the final full-resolution PNG.
            // Use it verbatim instead of re-rendering or creating a clip copy.
            let image = PasteboardExporter.loadImageData(at: session.compositeImagePath, store: store)
            return (MarkdownExporter.export(session: session), image)
        }.value
        guard exporter.ownsPasteboard(revision) else { return .clipboardChanged }
        guard exporter.writeToPasteboard(markdown: markdown, pngData: png, replacing: revision) != nil,
              png != nil else { return .savedOnly }
        return .copied
    }

    func shouldAllowTermination() -> Bool {
        for editor in Array(editors.values) {
            if !editor.shouldAllowTermination() { return false }
        }
        return true
    }
}
