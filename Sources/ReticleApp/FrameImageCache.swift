import CoreGraphics
import Foundation
import ReticleCore
import ReticleInspect

/// After the pin and crop have reached the store, prepare the full-size
/// images used for reopening the capture and copying the whole session.
struct FrameImageCache: Sendable {
    let source: AnnotationSession
    let pinID: String
    let frameID: String
    let image: SendableCGImage
    let color: MarkerColor

    func render(store: AnnotationStore) throws -> Bool {
        guard let frame = source.frames?.first(where: { $0.id == frameID }) else { return false }
        let masks = source.imageRedactions(for: frameID)
        let cg = image.cgImage
        let raw: Data?
        let existing = try store.getSession(id: source.id)
        guard let existing, let live = existing.frames?.first(where: { $0.id == frameID }),
              live.isSameCapture(as: frame),
              frame.hasSurvivingPin(from: source, in: existing, preferredID: pinID),
              existing.imageRedactions(for: frameID).bounds == masks.bounds else { return false }
        if let path = live.rawImagePath, FileManager.default.fileExists(atPath: path) {
            raw = nil
        } else {
            raw = ImageRenderer.encodePNG(
                cg, redactionBounds: masks.bounds, displayScale: frame.displayScale,
                imageOriginPoints: frame.imageOriginPoints.cgPoint
            )
        }

        // An agent may already have replied, or another pin may have landed
        // during PNG encoding. Only draw badges for the latest surviving pins.
        guard let current = try store.getSession(id: source.id),
              frame.hasSurvivingPin(from: source, in: current, preferredID: pinID),
              current.imageRedactions(for: frameID).bounds == masks.bounds else { return false }
        let pins = current.annotations.filter { ($0.frameId ?? frameID) == frameID }
        let scale = max(1, frame.displayScale)
        let imageBounds = RectF(
            x: frame.imageOriginPoints.x, y: frame.imageOriginPoints.y,
            width: Double(cg.width) / scale, height: Double(cg.height) / scale
        )
        let window = frame.windowBounds ?? source.surface.windowBounds
        let crop = ImageRenderer.resolveCompositeCropBounds(
            imageBoundsPoints: imageBounds, windowBounds: window,
            webAreaFrame: frame.webAreaFrame, annotations: pins
        )
        let composite = ImageRenderer.renderComposite(
            freezeImage: cg, annotations: pins, displayScale: frame.displayScale,
            imageOriginPoints: frame.imageOriginPoints.cgPoint, cropBounds: crop,
            markerColor: color, windowBounds: window, redactionBounds: masks.bounds
        )
        return try store.cacheFrameImages(
            for: source, frameID: frameID, pinID: pinID, rawPNG: raw, compositePNG: composite,
            compositeBounds: crop ?? imageBounds, markerColor: color, renderedPins: pins
        )
    }
}
