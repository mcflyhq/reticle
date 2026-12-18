import CryptoKit
import Foundation

/// A derived image is reusable only for the same masks and point-to-pixel
/// transform. Unprotected frames keep their original filenames and fast path.
public struct ImageRedactions: Sendable {
    public let bounds: [RectF]
    private let prefix: String

    fileprivate init(bounds: [RectF], origin: PointF, scale: Double) {
        self.bounds = bounds
        guard !bounds.isEmpty else {
            prefix = ""
            return
        }

        var bytes = Data("reticle-mask-v1".utf8)
        func append(_ value: Double) {
            var bits = value.bitPattern.bigEndian
            withUnsafeBytes(of: &bits) { bytes.append(contentsOf: $0) }
        }
        append(origin.x)
        append(origin.y)
        append(scale)
        for rect in bounds {
            append(rect.x)
            append(rect.y)
            append(rect.width)
            append(rect.height)
        }
        let code = SHA256.hash(data: bytes).prefix(16).map { String(format: "%02x", $0) }.joined()
        prefix = "masked-\(code)-"
    }

    public func filename(_ base: String) -> String { prefix + base }

    fileprivate func allows(_ path: String?) -> Bool {
        guard !bounds.isEmpty else { return true }
        guard let path else { return false }
        return (path as NSString).lastPathComponent.hasPrefix(prefix)
    }
}

public extension AnnotationSession {
    func imageRedactions(for frameID: String?) -> ImageRedactions {
        let frame = frameID.flatMap { id in frames?.first { $0.id == id } }
        var bounds = imageMaskBounds?[""] ?? []
        if let frame {
            bounds.append(contentsOf: imageMaskBounds?[frame.id] ?? [])
        } else if let imageMaskBounds {
            // An orphan pin may have landed on any frame in a legacy store.
            for key in imageMaskBounds.keys.sorted() where !key.isEmpty {
                bounds.append(contentsOf: imageMaskBounds[key] ?? [])
            }
        }
        return ImageRedactions(
            bounds: bounds,
            origin: frame?.imageOriginPoints ?? imageOriginPoints ?? .zero,
            scale: frame?.displayScale ?? surface.displayScale
        )
    }

    /// Call before cropping, filtering pins, or publishing a session. Knowing
    /// one field is secure also affects neighbors, including their crop padding.
    mutating func prepareImagePrivacy(additionalBounds: [RectF] = [], frameID: String? = nil) {
        if !additionalBounds.isEmpty {
            let owner = frames?.first { $0.id == frameID }
            recordMasks(additionalBounds, key: owner?.id ?? "")
        }
        for pin in annotations where pin.quotedText == ReticleConstants.redactedSecureFieldValue ||
            pin.targets.contains(where: \.isSecureField) {
            let frame = pin.frameId.flatMap { id in frames?.first { $0.id == id } }
            let rects = ImageRenderer.secureFieldBounds(in: [pin], windowBounds: frame?.windowBounds ?? surface.windowBounds)
            recordMasks(rects, key: frame?.id ?? "")
        }

        guard imageMaskBounds != nil else { return }
        var masks: [String: ImageRedactions] = ["": imageRedactions(for: nil)]
        if var frames, !frames.isEmpty {
            var validComposites = Set<String>()
            var validSources = Set<String>()
            for i in frames.indices {
                let id = frames[i].id
                let mask = imageRedactions(for: id)
                masks[id] = mask
                if !mask.allows(frames[i].compositeImagePath) {
                    frames[i].compositeImagePath = nil
                    frames[i].compositeClipId = nil
                    frames[i].compositeFingerprint = nil
                    frames[i].compositeCropBounds = nil
                }
                if !mask.allows(frames[i].rawImagePath) { frames[i].rawImagePath = nil }
                if let path = frames[i].compositeImagePath { validComposites.insert(path) }
                if let path = frames[i].rawImagePath { validSources.insert(path) }
            }
            self.frames = frames
            if let path = compositeImagePath, !validComposites.contains(path) { compositeImagePath = nil }
            if let path = rawFreezeImagePath, !validSources.contains(path) { rawFreezeImagePath = nil }
        } else if let mask = masks[""] {
            if !mask.allows(compositeImagePath) { compositeImagePath = nil }
            if !mask.allows(rawFreezeImagePath) { rawFreezeImagePath = nil }
        }

        for i in annotations.indices {
            let key = annotations[i].frameId ?? ""
            guard let mask = masks[key] ?? masks[""], !mask.allows(annotations[i].cropImagePath) else { continue }
            annotations[i].cropImagePath = nil
            annotations[i].clipId = nil
        }
    }

    mutating func mergeImagePrivacy(from other: AnnotationSession) {
        guard id == other.id, let additional = other.imageMaskBounds else { return }
        for (key, rects) in additional { recordMasks(rects, key: key) }
    }

    private mutating func recordMasks(_ bounds: [RectF], key: String) {
        let existing = imageMaskBounds?[key] ?? []
        var seen = Set(existing)
        let new = bounds.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !new.isEmpty else { return }
        if imageMaskBounds == nil { imageMaskBounds = [:] }
        imageMaskBounds?[key] = (existing + new).sorted {
            ($0.y, $0.x, $0.height, $0.width) < ($1.y, $1.x, $1.height, $1.width)
        }
    }
}
