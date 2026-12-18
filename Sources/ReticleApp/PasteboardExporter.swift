import AppKit
import CoreGraphics
import Foundation
import ReticleCore
import ReticleInspect

public struct PasteboardExportResult: Sendable {
    public let session: AnnotationSession
    public let markdown: String
    public let compositePNG: Data?
    public let primaryClipPNG: Data?

    public init(
        session: AnnotationSession,
        markdown: String,
        compositePNG: Data?,
        primaryClipPNG: Data?
    ) {
        self.session = session
        self.markdown = markdown
        self.compositePNG = compositePNG
        self.primaryClipPNG = primaryClipPNG
    }
}

@MainActor
public final class PasteboardExporter {
    public let store: AnnotationStore
    public let clipCache: ClipCache
    public var markerColor: MarkerColor = .blue

    private let pasteboard: NSPasteboard

    public init(store: AnnotationStore, clipCache: ClipCache, pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        self.store = store
        self.clipCache = clipCache
    }

    public struct PreparedSessionExport: Sendable {
        public let session: AnnotationSession
        public let clipLookup: [Int: ClipEntry]
        public let frameClips: [String: ClipEntry]
        public let compositePNG: Data?
        public let compositeClip: ClipEntry?
        public let primaryClipPNG: Data?
    }

    private struct FrameExportOutcome: Sendable {
        let frameIndex: Int
        let frame: CaptureFrame
        let updatedAnnotations: [(index: Int, annotation: Annotation)]
        let clipEntries: [Int: ClipEntry]
        let frameClip: ClipEntry?
        let compositePNG: Data?
    }

    nonisolated static func loadImageData(at path: String?, store: AnnotationStore) -> Data? {
        guard let path, !path.isEmpty,
              SecurityFS.isConfined(path: path, toRoots: [store.exportsDir, store.homeDir]) else { return nil }
        let url = URL(fileURLWithPath: path)
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let bytes = try? Data(contentsOf: url, options: .mappedIfSafe), !bytes.isEmpty else { return nil }
        return bytes
    }

    nonisolated private static func loadConfinedCGImage(at path: String?, store: AnnotationStore) -> CGImage? {
        loadImageData(at: path, store: store).flatMap(ClipCache.decodeCGImage(from:))
    }

    /// Clip numbers can be reused when the temporary index disappears. Compare
    /// the actual bytes, including for a deduplication hit on a damaged file.
    nonisolated private static func clip(for png: Data, hint: Int? = nil, cache: ClipCache) -> ClipEntry? {
        func matches(_ entry: ClipEntry) -> Bool {
            guard entry.byteCount == png.count else { return false }
            return (try? Data(contentsOf: URL(fileURLWithPath: entry.path), options: .mappedIfSafe)) == png
        }
        if let hint, let candidate = try? cache.resolve(id: hint), matches(candidate) { return candidate }
        // ClipCache verifies the bytes of any matching digest under its lock.
        return try? cache.registerPNGData(png)
    }

    nonisolated public static func prepareSessionExport(
        session: AnnotationSession,
        activeFrozenImage: SendableCGImage?,
        inMemoryFrameImages: [String: SendableCGImage] = [:],
        imageOriginPoints: CGPoint,
        markerColor: MarkerColor,
        activeFrameID: String?,
        store: AnnotationStore,
        clipCache: ClipCache,
        persistToStore: Bool = true
    ) async throws -> PreparedSessionExport {
        var updated = session
        updated.prepareImagePrivacy()
        var clipLookup: [Int: ClipEntry] = [:]
        var frameClips: [String: ClipEntry] = [:]
        var compositePNG: Data? = nil
        var compositeClip: ClipEntry? = nil
        let images = persistToStore ? store.prepareExportImages(for: session.id) : nil
        @Sendable func save(_ png: Data, filename: String, masks: ImageRedactions) throws -> String {
            if let images { return try images.stage(png, filename: masks.filename(filename)) }
            // Copying a selection can draw different badges on the same frame.
            // Its file must never replace the full session's published image.
            return try store.saveExportImage(png, filename: masks.filename("selection_\(filename)"))
        }

        if var frames = updated.frames, !frames.isEmpty, !updated.annotations.isEmpty {
            let knownIDs = Set(frames.map(\.id))
            let fallbackFrameID: String? = {
                if let activeFrameID, knownIDs.contains(activeFrameID) {
                    return activeFrameID
                }
                return frames.last?.id
            }()

            func ownerFrameID(for annotation: Annotation) -> String? {
                if let fid = annotation.frameId, knownIDs.contains(fid) {
                    return fid
                }
                return fallbackFrameID
            }

            let indicesByFrame = Dictionary(grouping: updated.annotations.indices) {
                ownerFrameID(for: updated.annotations[$0])
            }
            var frameWorkItems: [(frameIndex: Int, frame: CaptureFrame, matching: [(index: Int, annotation: Annotation)])] = []
            for fIdx in frames.indices {
                let frame = frames[fIdx]
                guard let indices = indicesByFrame[frame.id] else { continue }
                frameWorkItems.append((fIdx, frame, indices.map { ($0, updated.annotations[$0]) }))
            }

            let firstActiveFrameIndex = frameWorkItems.first?.frameIndex
            let sessionID = updated.id
            let sessionWindowBounds = updated.surface.windowBounds
            let legacySingleFrame = activeFrameID == nil && frames.count == 1

            let outcomes = try await withThrowingTaskGroup(of: FrameExportOutcome.self) { group in
                // A decoded Retina frame and its drawing surfaces can cost tens
                // of MiB. Queue the next frame only when a previous one finishes.
                var collected: [FrameExportOutcome] = []
                collected.reserveCapacity(frameWorkItems.count)
                for (index, item) in frameWorkItems.enumerated() {
                    if index >= 2, let finished = try await group.next() { collected.append(finished) }
                    try Task.checkCancellation()
                    let isFirstActive = (item.frameIndex == firstActiveFrameIndex)
                    let inMemImg = inMemoryFrameImages[item.frame.id]
                    let masks = updated.imageRedactions(for: item.frame.id)
                    group.addTask {
                        var frame = item.frame
                        var localUpdatedAnns: [(index: Int, annotation: Annotation)] = []
                        localUpdatedAnns.reserveCapacity(item.matching.count)
                        var localClips: [Int: ClipEntry] = [:]

                        let matchingAnnotations = item.matching.map(\.annotation)
                        let expectedFP = CaptureFrame.makeCompositeFingerprint(
                            annotations: matchingAnnotations,
                            markerColor: markerColor,
                            windowBounds: frame.windowBounds ?? sessionWindowBounds,
                            webAreaFrame: frame.webAreaFrame
                        )
                        // Decode once, and only if an asset actually needs rendering.
                        lazy var frameCG: CGImage? = {
                            if let inMem = inMemImg?.cgImage {
                                return inMem
                            }
                            if frame.id == activeFrameID, let activeFrozen = activeFrozenImage?.cgImage {
                                return activeFrozen
                            }
                            if let loaded = Self.loadConfinedCGImage(at: frame.rawImagePath, store: store) {
                                return loaded
                            }
                            return legacySingleFrame && frame.rawImagePath == nil ? activeFrozenImage?.cgImage : nil
                        }()

                        for pair in item.matching {
                            var ann = pair.annotation
                            var crop = Self.loadImageData(at: ann.cropImagePath, store: store)
                            if crop == nil {
                                ann.cropImagePath = nil
                                if let frameCG, let rendered = ImageRenderer.renderCrop(
                                    freezeImage: frameCG, annotation: ann, padding: 56,
                                    displayScale: frame.displayScale, imageOriginPoints: frame.imageOriginPoints.cgPoint,
                                    markerColor: markerColor, windowBounds: frame.windowBounds ?? sessionWindowBounds,
                                    redactionBounds: masks.bounds
                                ) {
                                    ann.cropImagePath = try save(rendered, filename: "crop_\(sessionID)_\(ann.id).png", masks: masks)
                                    crop = rendered
                                }
                            }
                            let clip = crop.flatMap { Self.clip(for: $0, hint: ann.clipId, cache: clipCache) }
                            ann.clipId = clip?.id
                            if let clip { localClips[clip.id] = clip }
                            localUpdatedAnns.append((pair.index, ann))
                        }

                        // Crop paths and clip numbers do not affect the badge fingerprint.
                        var composite = frame.compositeFingerprint == expectedFP
                            ? Self.loadImageData(at: frame.compositeImagePath, store: store) : nil
                        if composite == nil, let frameCG {
                            let scale = max(1.0, frame.displayScale)
                            let imageBoundsPts = RectF(
                                x: frame.imageOriginPoints.x,
                                y: frame.imageOriginPoints.y,
                                width: Double(frameCG.width) / scale,
                                height: Double(frameCG.height) / scale
                            )
                            let cropBounds = ImageRenderer.resolveCompositeCropBounds(
                                imageBoundsPoints: imageBoundsPts,
                                windowBounds: frame.windowBounds ?? sessionWindowBounds,
                                webAreaFrame: frame.webAreaFrame,
                                annotations: matchingAnnotations
                            )
                            if let compData = ImageRenderer.renderComposite(
                                freezeImage: frameCG,
                                annotations: matchingAnnotations,
                                displayScale: frame.displayScale,
                                imageOriginPoints: frame.imageOriginPoints.cgPoint,
                                cropBounds: cropBounds,
                                markerColor: markerColor,
                                windowBounds: frame.windowBounds ?? sessionWindowBounds,
                                redactionBounds: masks.bounds
                            ) {
                                let compPath = try save(compData, filename: "composite_\(sessionID)_\(frame.id).png", masks: masks)
                                frame.compositeImagePath = compPath
                                frame.compositeCropBounds = cropBounds ?? imageBoundsPts
                                frame.compositeFingerprint = expectedFP
                                composite = compData
                            }
                        } else if composite == nil, frame.compositeFingerprint == nil {
                            // A legacy capture may have only a composite, without a source frame.
                            composite = Self.loadImageData(at: frame.compositeImagePath, store: store)
                        }
                        let frameClip = composite.flatMap { Self.clip(for: $0, hint: frame.compositeClipId, cache: clipCache) }
                        frame.compositeClipId = frameClip?.id
                        if composite == nil { frame.compositeImagePath = nil }

                        return FrameExportOutcome(
                            frameIndex: item.frameIndex,
                            frame: frame,
                            updatedAnnotations: localUpdatedAnns,
                            clipEntries: localClips,
                            frameClip: frameClip,
                            compositePNG: isFirstActive ? composite : nil
                        )
                    }
                }

                for try await result in group {
                    collected.append(result)
                }
                return collected.sorted { $0.frameIndex < $1.frameIndex }
            }

            var firstCompositePath: String? = nil
            for outcome in outcomes {
                frames[outcome.frameIndex] = outcome.frame
                for pair in outcome.updatedAnnotations {
                    updated.annotations[pair.index] = pair.annotation
                }
                for (cid, entry) in outcome.clipEntries {
                    clipLookup[cid] = entry
                }
                if let entry = outcome.frameClip {
                    frameClips[outcome.frame.id] = entry
                }
                if firstCompositePath == nil, let compPath = outcome.frame.compositeImagePath {
                    firstCompositePath = compPath
                    compositePNG = outcome.compositePNG
                    compositeClip = outcome.frameClip
                }
            }

            updated.frames = frames
            updated.compositeImagePath = firstCompositePath
            if compositePNG == nil, let firstCompositePath {
                compositePNG = try images?.stagedPNG(for: firstCompositePath) ?? loadImageData(at: firstCompositePath, store: store)
            }
        } else {
            let masks = updated.imageRedactions(for: nil)
            let frozenCG = activeFrozenImage?.cgImage
                ?? Self.loadConfinedCGImage(at: updated.rawFreezeImagePath, store: store)
            for idx in updated.annotations.indices {
                var ann = updated.annotations[idx]
                var crop = loadImageData(at: ann.cropImagePath, store: store)
                if crop == nil {
                    ann.cropImagePath = nil
                    if let frozenCG, let cropData = ImageRenderer.renderCrop(
                        freezeImage: frozenCG,
                        annotation: ann,
                        padding: 56,
                        displayScale: updated.surface.displayScale,
                        imageOriginPoints: imageOriginPoints,
                        markerColor: markerColor,
                        windowBounds: updated.surface.windowBounds,
                        redactionBounds: masks.bounds
                    ) {
                        ann.cropImagePath = try save(cropData, filename: "crop_\(updated.id)_\(ann.id).png", masks: masks)
                        crop = cropData
                    }
                }
                let clip = crop.flatMap { Self.clip(for: $0, hint: ann.clipId, cache: clipCache) }
                ann.clipId = clip?.id
                if let clip { clipLookup[clip.id] = clip }
                updated.annotations[idx] = ann
            }

            if let frozenCG {
                let scale = max(1.0, updated.surface.displayScale)
                let imageBoundsPts = RectF(
                    x: Double(imageOriginPoints.x),
                    y: Double(imageOriginPoints.y),
                    width: Double(frozenCG.width) / scale,
                    height: Double(frozenCG.height) / scale
                )
                let cropBounds = ImageRenderer.resolveCompositeCropBounds(
                    imageBoundsPoints: imageBoundsPts,
                    windowBounds: updated.surface.windowBounds,
                    webAreaFrame: nil,
                    annotations: updated.annotations
                )
                if let compData = ImageRenderer.renderComposite(
                    freezeImage: frozenCG,
                    session: updated,
                    displayScale: updated.surface.displayScale,
                    imageOriginPoints: imageOriginPoints,
                    cropBounds: cropBounds,
                    markerColor: markerColor,
                    redactionBounds: masks.bounds
                ) {
                    compositePNG = compData
                    let compPath = try save(compData, filename: "composite_\(updated.id).png", masks: masks)
                    updated.compositeImagePath = compPath
                }
            } else {
                compositePNG = loadImageData(at: updated.compositeImagePath, store: store)
            }
            compositeClip = compositePNG.flatMap { Self.clip(for: $0, cache: clipCache) }
            if compositePNG == nil { updated.compositeImagePath = nil }
        }

        if let images {
            let prepared = updated
            updated = try store.upsertSession(
                prepared, requireExisting: prepared.annotations.contains { $0.eventSeq != nil }, images: images
            )
            // A concurrent pin may carry the same integer as a clip we just
            // registered. Only bind a verified clip to its own pin and path.
            let pins = Dictionary(prepared.annotations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for index in updated.annotations.indices {
                let pin = updated.annotations[index]
                let previous = pins[pin.id]
                updated.annotations[index].clipId = previous?.referencesSameCrop(as: pin) == true ? previous?.clipId : nil
            }
            if updated.compositeImagePath != prepared.compositeImagePath {
                compositeClip = nil
                compositePNG = nil
            }
            let frames = Dictionary((prepared.frames ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for frame in updated.frames ?? [] where frames[frame.id]?.compositeImagePath != frame.compositeImagePath {
                frameClips[frame.id] = nil
            }
        }

        let fallbackPNG = compositePNG ?? updated.annotations.lazy.compactMap {
            loadImageData(at: $0.cropImagePath, store: store)
        }.first

        return PreparedSessionExport(
            session: updated,
            clipLookup: clipLookup,
            frameClips: frameClips,
            compositePNG: compositePNG,
            compositeClip: compositeClip,
            primaryClipPNG: fallbackPNG
        )
    }

    @discardableResult
    public func exportSessionAsync(
        _ session: AnnotationSession,
        frozenImage: SendableCGImage?,
        inMemoryFrameImages: [String: SendableCGImage] = [:],
        imageOriginPoints: CGPoint,
        verbosity: OutputVerbosity,
        assetMode: AssetReferenceMode = .path,
        copyToPasteboard: Bool = true,
        activeFrameID: String? = nil,
        persistToStore: Bool = true
    ) async throws -> PasteboardExportResult {
        let storeRef = self.store
        let clipRef = self.clipCache
        let color = self.markerColor
        let prepared = try await Task.detached(priority: .userInitiated) {
            try await Self.prepareSessionExport(
                session: session,
                activeFrozenImage: frozenImage,
                inMemoryFrameImages: inMemoryFrameImages,
                imageOriginPoints: imageOriginPoints,
                markerColor: color,
                activeFrameID: activeFrameID,
                store: storeRef,
                clipCache: clipRef,
                persistToStore: persistToStore
            )
        }.value

        let markdown = MarkdownExporter.export(
            session: prepared.session,
            options: MarkdownExportOptions(
                verbosity: verbosity,
                assetMode: assetMode,
                includeResolved: true,
                includeDismissed: false
            ),
            clipLookup: prepared.clipLookup,
            compositeClip: prepared.compositeClip,
            frameClips: prepared.frameClips
        )

        if copyToPasteboard {
            writeToPasteboard(markdown: markdown, pngData: prepared.primaryClipPNG)
        }

        return PasteboardExportResult(
            session: prepared.session,
            markdown: markdown,
            compositePNG: prepared.compositePNG,
            primaryClipPNG: prepared.primaryClipPNG
        )
    }

    @discardableResult
    public func exportSingleAnnotation(
        _ annotation: Annotation,
        in session: AnnotationSession,
        frozenImage: CGImage?,
        imageOriginPoints: CGPoint,
        verbosity: OutputVerbosity,
        assetMode: AssetReferenceMode = .path,
        copyToPasteboard: Bool = true
    ) throws -> (session: AnnotationSession, annotation: Annotation, markdown: String, cropPNG: Data?) {
        var session = session
        session.prepareImagePrivacy()
        var updatedAnn = session.annotations.first(where: { $0.id == annotation.id }) ?? annotation
        let images = store.prepareExportImages(for: session.id)
        let masks = session.imageRedactions(for: updatedAnn.frameId)
        var clipLookup: [Int: ClipEntry] = [:]
        var cropPNG = Self.loadImageData(at: updatedAnn.cropImagePath, store: store)

        let targetFrame = updatedAnn.frameId.flatMap { fid in
            session.frames?.first(where: { $0.id == fid })
        }
        let effectiveOrigin = targetFrame?.imageOriginPoints.cgPoint ?? imageOriginPoints
        let effectiveScale = targetFrame?.displayScale ?? session.surface.displayScale

        if cropPNG == nil {
            updatedAnn.cropImagePath = nil
            let raw = targetFrame?.rawImagePath ?? (updatedAnn.frameId == nil ? session.rawFreezeImagePath : nil)
            if let effectiveImage = Self.loadConfinedCGImage(at: raw, store: store) ?? frozenImage,
               let data = ImageRenderer.renderCrop(
                   freezeImage: effectiveImage, annotation: updatedAnn, padding: 56,
                   displayScale: effectiveScale, imageOriginPoints: effectiveOrigin,
                   markerColor: markerColor, windowBounds: targetFrame?.windowBounds ?? session.surface.windowBounds,
                   redactionBounds: masks.bounds
               ) {
                cropPNG = data
                let filename = masks.filename("crop_\(session.id)_\(updatedAnn.id).png")
                updatedAnn.cropImagePath = try images.stage(data, filename: filename)
            }
        }
        let clip = cropPNG.flatMap { Self.clip(for: $0, hint: updatedAnn.clipId, cache: clipCache) }
        updatedAnn.clipId = clip?.id
        if let clip { clipLookup[clip.id] = clip }

        var updatedSession = session
        if let idx = updatedSession.annotations.firstIndex(where: { $0.id == updatedAnn.id }) {
            updatedSession.annotations[idx] = updatedAnn
        }
        updatedSession = try store.upsertSession(updatedSession, requireExisting: updatedAnn.eventSeq != nil, images: images)
        // Another writer may have identified a secure field since the caller
        // opened this pin. Respect any crop the store invalidated during merge.
        let committed = updatedSession.annotations.first { $0.id == updatedAnn.id }
        if committed?.referencesSameCrop(as: updatedAnn) != true {
            updatedAnn.cropImagePath = nil
            updatedAnn.clipId = nil
            clipLookup.removeAll()
            cropPNG = nil
        }

        let markdown = MarkdownExporter.export(
            annotation: updatedAnn,
            session: updatedSession,
            options: MarkdownExportOptions(
                verbosity: verbosity,
                assetMode: assetMode,
                includeResolved: true,
                includeDismissed: true
            ),
            clipLookup: clipLookup
        )

        if copyToPasteboard {
            writeToPasteboard(markdown: markdown, pngData: cropPNG)
        }

        return (updatedSession, updatedAnn, markdown, cropPNG)
    }

    private var lastSessionCopy: Task<Void, Never>?

    func finishLastSessionCopy() async {
        await lastSessionCopy?.value
    }

    @discardableResult
    public func copyLastSessionFromStore(verbosity: OutputVerbosity) -> Bool {
        guard let sessions = try? store.listSessions(includeResolved: true),
              let latest = Self.latestFeedback(in: sessions) else { return false }
        return copyStoredFeedback(latest, verbosity: verbosity)
    }

    static func latestFeedback(in sessions: [AnnotationSession]) -> AnnotationSession? {
        sessions.lazy.filter { $0.annotations.contains { $0.status != .dismissed } }
            .max(by: { $0.updatedAt < $1.updatedAt })
    }

    var pasteboardRevision: Int { pasteboard.changeCount }

    @discardableResult
    func copyStoredFeedback(_ latest: AnnotationSession, verbosity: OutputVerbosity, replacing revision: Int? = nil) -> Bool {
        let target = SessionSyncPolicy.exportSelection(from: latest, ids: Set(latest.annotations.map(\.id)))
        let text = MarkdownExporter.export(
            session: target,
            options: MarkdownExportOptions(verbosity: verbosity, includeResolved: true, includeDismissed: false)
        )
        guard let ownership = writeToPasteboard(markdown: text, pngData: nil, replacing: revision) else { return false }
        let activeFrame = target.frames?.last
        lastSessionCopy?.cancel()
        lastSessionCopy = Task { @MainActor [weak self] in
            guard let self, self.ownsPasteboard(ownership), !Task.isCancelled else { return }
            // A missing or unreadable image must leave the original text intact.
            guard let result = try? await self.exportSessionAsync(
                target, frozenImage: nil,
                imageOriginPoints: (activeFrame?.imageOriginPoints ?? target.imageOriginPoints ?? .zero).cgPoint,
                verbosity: verbosity, assetMode: .path, copyToPasteboard: false,
                activeFrameID: activeFrame?.id, persistToStore: false
            ), !Task.isCancelled, let png = result.primaryClipPNG else { return }
            self.writeToPasteboard(markdown: result.markdown, pngData: png, replacing: ownership)
        }
        return true
    }

    func ownsPasteboard(_ changeCount: Int) -> Bool {
        pasteboard.changeCount == changeCount
    }

    func writePNGOnly(_ item: NSPasteboardItem, replacing revision: Int) -> Bool {
        guard item.types == [.png], let data = item.data(forType: .png),
              ImageRenderer.pngDimensions(data: data) != nil, ownsPasteboard(revision) else { return false }
        let cleared = pasteboard.clearContents()
        guard ownsPasteboard(cleared) else { return false }
        return pasteboard.writeObjects([item])
    }

    /// The first write makes text immediately available. A later PNG upgrade
    /// belongs to that specific write and must yield if another copy won.
    @discardableResult
    public func writeToPasteboard(
        markdown: String,
        pngData: Data?,
        replacing changeCount: Int? = nil
    ) -> Int? {
        let item = NSPasteboardItem()
        guard item.setString(markdown, forType: .string) else { return nil }
        if let pngData, !pngData.isEmpty, !item.setData(pngData, forType: .png) {
            return nil
        }
        if let changeCount, pasteboard.changeCount != changeCount { return nil }
        let cleared = pasteboard.clearContents()
        guard ownsPasteboard(cleared), pasteboard.writeObjects([item]) else { return nil }
        return pasteboard.changeCount
    }
}
