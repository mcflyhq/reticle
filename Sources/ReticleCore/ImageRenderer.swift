import CoreGraphics
import CoreText
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public extension TargetElementMeta {
    var isSecureField: Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField" ||
            valuePreview == ReticleConstants.redactedSecureFieldValue
    }
}

public enum ImageRenderer {
    public static let highlightGapPoints: CGFloat = 2.0
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let pureWhite = CGColor(colorSpace: srgbSpace, components: [1.0, 1.0, 1.0, 1.0])!
    private static let outerHaloStroke = CGColor(colorSpace: srgbSpace, components: [0.0, 0.0, 0.0, 0.52])!
    private static let badgeOuterHairline = CGColor(colorSpace: srgbSpace, components: [0.0, 0.0, 0.0, 0.32])!
    private static let obsidianInk = CGColor(colorSpace: srgbSpace, components: [11.0 / 255.0, 11.0 / 255.0, 13.0 / 255.0, 1.0])!
    private static let acknowledgedBg = CGColor(colorSpace: srgbSpace, components: [36.0 / 255.0, 38.0 / 255.0, 45.0 / 255.0, 1.0])!
    private static let resolvedBg = CGColor(colorSpace: srgbSpace, components: [24.0 / 255.0, 25.0 / 255.0, 30.0 / 255.0, 1.0])!
    private static let resolvedRing = CGColor(colorSpace: srgbSpace, components: [1.0, 1.0, 1.0, 0.36])!
    private static let dismissedBg = CGColor(colorSpace: srgbSpace, components: [26.0 / 255.0, 26.0 / 255.0, 29.0 / 255.0, 1.0])!
    private static let dismissedInk = CGColor(colorSpace: srgbSpace, components: [176.0 / 255.0, 178.0 / 255.0, 184.0 / 255.0, 1.0])!

    private static func cgColor(_ rgb: (r: Double, g: Double, b: Double), alpha: CGFloat = 1.0) -> CGColor {
        CGColor(colorSpace: srgbSpace, components: [CGFloat(rgb.r), CGFloat(rgb.g), CGFloat(rgb.b), alpha])!
    }

    /// Gather masks from the full frame before filtering which pins to draw or export.
    /// Coordinates are global screen points, including for window captures.
    public static func secureFieldBounds(in annotations: [Annotation], windowBounds: RectF? = nil) -> [RectF] {
        var rects: [RectF] = []
        for annotation in annotations {
            var foundField = false
            var missingGeometry = false
            for target in annotation.targets where target.isSecureField {
                foundField = true
                if !target.screenRect.isEmpty {
                    rects.append(target.screenRect)
                } else if let relative = target.windowRelativeRect, !relative.isEmpty, let windowBounds {
                    rects.append(RectF(cgRect: relative.cgRect.offsetBy(dx: windowBounds.x, dy: windowBounds.y)))
                } else {
                    missingGeometry = true
                }
            }
            // Selected text can be redacted by AX even when it provides no target.
            let secureQuote = annotation.quotedText == ReticleConstants.redactedSecureFieldValue
            if missingGeometry || (secureQuote && !foundField) {
                if !annotation.bounds.isEmpty {
                    rects.append(annotation.bounds)
                } else {
                    rects.append(contentsOf: (annotation.textLineBounds ?? []).filter { !$0.isEmpty })
                }
            }
        }
        return rects
    }

    /// Renders the snapshot (optionally cropped to `cropBounds`) overlaid with target bounding boxes and numbered pin badges.
    public static func renderComposite(
        freezeImage: CGImage,
        session: AnnotationSession,
        displayScale: Double? = nil,
        imageOriginPoints: CGPoint? = nil,
        cropBounds: RectF? = nil,
        markerColor: MarkerColor = .blue,
        redactionBounds: [RectF] = []
    ) -> Data? {
        renderComposite(
            freezeImage: freezeImage,
            annotations: session.annotations,
            displayScale: displayScale ?? session.surface.displayScale,
            imageOriginPoints: imageOriginPoints ?? session.imageOriginPoints?.cgPoint ?? .zero,
            cropBounds: cropBounds,
            markerColor: markerColor,
            windowBounds: session.surface.windowBounds,
            redactionBounds: redactionBounds
        )
    }

    public static func renderComposite(
        freezeImage: CGImage,
        annotations: [Annotation],
        displayScale: Double,
        imageOriginPoints: CGPoint = .zero,
        cropBounds: RectF? = nil,
        markerColor: MarkerColor = .blue,
        windowBounds: RectF? = nil,
        redactionBounds: [RectF] = []
    ) -> Data? {
        let scale = CGFloat(max(1.0, displayScale))
        var baseImage = freezeImage
        var effectiveOrigin = imageOriginPoints
        var cropOffsetPx = CGPoint.zero

        if let cropBounds {
            // A failed crop must never widen an export to the entire display.
            guard !cropBounds.isEmpty else { return nil }
            let fullImageBoundsPx = CGRect(x: 0, y: 0, width: freezeImage.width, height: freezeImage.height)
            let rawPx = topLeftPixelRect(from: cropBounds, scale: scale, originPoints: imageOriginPoints)
            let clampedPx = rawPx.intersection(fullImageBoundsPx).integral
            guard !clampedPx.isEmpty, let cropped = freezeImage.cropping(to: clampedPx) else { return nil }
            baseImage = cropped
            cropOffsetPx = clampedPx.origin
            effectiveOrigin = CGPoint(
                x: imageOriginPoints.x + clampedPx.origin.x / scale,
                y: imageOriginPoints.y + clampedPx.origin.y / scale
            )
        }

        let width = baseImage.width
        let height = baseImage.height
        guard width > 0, height > 0 else { return nil }

        guard let ctx = makeRGBAContext(width: width, height: height) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        maskPixels(
            in: ctx, bounds: secureFieldBounds(in: annotations, windowBounds: windowBounds) + redactionBounds,
            scale: scale, originPoints: imageOriginPoints, cropOffsetPx: cropOffsetPx
        )

        let imageHeightPx = CGFloat(height)
        let imageWidthPx = CGFloat(width)

        for annotation in annotations.sorted(by: { $0.pinNumber < $1.pinNumber }) {
            let localRect = topLeftPixelRect(
                from: annotation.bounds,
                scale: scale,
                originPoints: effectiveOrigin
            )
            guard localRect.width > 0, localRect.height > 0 else { continue }

            let cgRect = CGRect(
                x: localRect.origin.x,
                y: imageHeightPx - (localRect.origin.y + localRect.size.height),
                width: localRect.size.width,
                height: localRect.size.height
            )

            let lineCGRects = bottomLeftLineRects(
                for: annotation,
                scale: scale,
                originPoints: effectiveOrigin,
                canvasHeightPx: imageHeightPx
            )
            let proposedCGRect = annotation.proposedBounds.flatMap { proposed -> CGRect? in
                guard !proposed.isEmpty else { return nil }
                let px = topLeftPixelRect(from: proposed, scale: scale, originPoints: effectiveOrigin)
                guard px.width > 0, px.height > 0 else { return nil }
                return CGRect(
                    x: px.origin.x,
                    y: imageHeightPx - (px.origin.y + px.size.height),
                    width: px.size.width,
                    height: px.size.height
                )
            }
            let targetCGRects = bottomLeftTargetRects(
                for: annotation,
                scale: scale,
                originPoints: effectiveOrigin,
                canvasHeightPx: imageHeightPx
            )
            drawAnnotationOverlay(
                in: ctx,
                rect: cgRect,
                proposedRect: proposedCGRect,
                annotation: annotation,
                markerColor: markerColor,
                scale: scale,
                canvasSize: CGSize(width: imageWidthPx, height: imageHeightPx),
                drawTintedFill: true,
                lineRects: lineCGRects,
                targetRects: targetCGRects
            )
        }

        guard let composed = ctx.makeImage() else { return nil }
        return encodePNG(composed)
    }

    public static func resolveCompositeCropBounds(
        imageBoundsPoints: RectF,
        windowBounds: RectF?,
        webAreaFrame: RectF?,
        annotations: [Annotation],
        annotationPadding: Double = 6.0
    ) -> RectF? {
        guard !imageBoundsPoints.isEmpty else { return nil }
        let nonEmptyBounds = annotations.flatMap { ann -> [RectF] in
            var rects: [RectF] = []
            if !ann.bounds.isEmpty { rects.append(ann.bounds) }
            let moveDelta: (dx: Double, dy: Double)? = ann.proposedBounds.flatMap { p in
                p.isEmpty ? nil : (p.x - ann.bounds.x, p.y - ann.bounds.y)
            }
            for target in ann.targets where !target.screenRect.isEmpty {
                rects.append(target.screenRect)
                if ann.kind == .multiElement, let delta = moveDelta {
                    rects.append(RectF(
                        x: target.screenRect.x + delta.dx,
                        y: target.screenRect.y + delta.dy,
                        width: target.screenRect.width,
                        height: target.screenRect.height
                    ))
                }
            }
            if let proposed = ann.proposedBounds, !proposed.isEmpty { rects.append(proposed) }
            return rects
        }

        var candidate: CGRect? = nil
        if let web = webAreaFrame,
           web.width >= 200,
           web.height >= 150 {
            let webCG = web.cgRect
            let noneInTopBrowserChrome = nonEmptyBounds.allSatisfy { rect in
                let cg = rect.cgRect
                return cg.minY >= webCG.minY - 10.0 && cg.intersects(webCG.insetBy(dx: -24.0, dy: -24.0))
            }
            if noneInTopBrowserChrome {
                candidate = webCG
            }
        }

        if candidate == nil,
           let win = windowBounds,
           win.width >= 80,
           win.height >= 60 {
            let winRect = win.cgRect
            var unioned = winRect
            for annRect in nonEmptyBounds {
                let cg = annRect.cgRect
                if !winRect.contains(cg) {
                    unioned = unioned.union(cg.insetBy(dx: -annotationPadding, dy: -annotationPadding))
                }
            }
            candidate = unioned
        }

        guard let candidate else { return nil }
        let inter = candidate.intersection(imageBoundsPoints.cgRect)
        guard !inter.isNull, inter.width >= 20, inter.height >= 20 else {
            return nil
        }
        return RectF(cgRect: inter)
    }

    public static func outsetStrokeGeometry(
        for rect: CGRect,
        lineWidth: CGFloat,
        gap: CGFloat,
        canvasSize: CGSize
    ) -> (fillRect: CGRect, strokeRect: CGRect, visualOuterRect: CGRect)? {
        let canvas = CGRect(origin: .zero, size: canvasSize)
        guard canvasSize.width > 0, canvasSize.height > 0,
              rect.width > 0, rect.height > 0,
              !rect.intersection(canvas).isNull else {
            return nil
        }

        let rawFill = rect.insetBy(dx: -gap, dy: -gap).intersection(canvas)
        guard !rawFill.isNull, !rawFill.isEmpty else {
            return nil
        }

        let halfStroke = lineWidth / 2.0
        let strokeBounds = canvas.insetBy(dx: halfStroke, dy: halfStroke)
        let clampArea = (strokeBounds.width > 0 && strokeBounds.height > 0) ? strokeBounds : canvas
        let rawStroke = rect.insetBy(dx: -(gap + halfStroke), dy: -(gap + halfStroke))

        let sMinX = min(max(rawStroke.minX, clampArea.minX), clampArea.maxX)
        let sMaxX = max(min(rawStroke.maxX, clampArea.maxX), sMinX)
        let sMinY = min(max(rawStroke.minY, clampArea.minY), clampArea.maxY)
        let sMaxY = max(min(rawStroke.maxY, clampArea.maxY), sMinY)
        let strokeRect = CGRect(
            x: sMinX,
            y: sMinY,
            width: max(1.0, sMaxX - sMinX),
            height: max(1.0, sMaxY - sMinY)
        )

        let candidateOuter = strokeRect.insetBy(dx: -halfStroke, dy: -halfStroke).intersection(canvas)
        let visualOuterRect = (!candidateOuter.isNull && !candidateOuter.isEmpty) ? candidateOuter : strokeRect
        return (rawFill, strokeRect, visualOuterRect)
    }

    public static func lumaSignature(
        of image: CGImage,
        cropBounds: RectF?,
        imageOriginPoints: CGPoint,
        displayScale: Double,
        width: Int = 96,
        height: Int = 60
    ) -> [UInt8]? {
        guard width > 0, height > 0, image.width > 0, image.height > 0 else {
            return nil
        }
        var source = image
        if let cropBounds, !cropBounds.isEmpty {
            let scale = CGFloat(max(1.0, displayScale))
            let fullPx = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let rawPx = topLeftPixelRect(from: cropBounds, scale: scale, originPoints: imageOriginPoints)
            let clamped = rawPx.intersection(fullPx).integral
            if !clamped.isNull, clamped.width >= 2, clamped.height >= 2,
               let cropped = image.cropping(to: clamped) {
                source = cropped
            }
        }

        var pixels = [UInt8](repeating: 0, count: width * height)
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    public static func framesMatch(
        _ lhs: [UInt8],
        _ rhs: [UInt8],
        channelTolerance: Int = 5,
        maxChangedFraction: Double = 0.002
    ) -> Bool {
        guard !lhs.isEmpty, lhs.count == rhs.count else {
            return false
        }
        var changed = 0
        for idx in lhs.indices {
            if abs(Int(lhs[idx]) - Int(rhs[idx])) > channelTolerance {
                changed += 1
            }
        }
        return Double(changed) / Double(lhs.count) <= maxChangedFraction
    }

    public static func quantizedSignatureHash(_ signature: [UInt8]) -> String {
        var quantized = Data(capacity: signature.count)
        for byte in signature {
            quantized.append(byte >> 2)
        }
        return SHA256.hash(data: quantized).map { String(format: "%02x", $0) }.joined()
    }

    /// Crops around `annotation.bounds` expanded by `padding` (points) clamped to `freezeImage`,
    /// draws a dual-contrast pearl highlight frame and numbered pin badge, and encodes as PNG.
    /// Pass `secureFieldBounds(in:)` for the entire frame to protect fields in the padding.
    public static func renderCrop(
        freezeImage: CGImage,
        annotation: Annotation,
        padding: CGFloat = 32,
        displayScale: Double = 1.0,
        imageOriginPoints: CGPoint = .zero,
        markerColor: MarkerColor = .blue,
        windowBounds: RectF? = nil,
        redactionBounds: [RectF] = []
    ) -> Data? {
        let imgW = freezeImage.width
        let imgH = freezeImage.height
        guard imgW > 0, imgH > 0 else { return nil }

        let scale = CGFloat(max(1.0, displayScale))
        let padPx = max(0, padding) * scale
        var subjectBounds = annotation.bounds
        let moveDelta: (dx: Double, dy: Double)? = annotation.proposedBounds.flatMap { p in
            p.isEmpty ? nil : (p.x - annotation.bounds.x, p.y - annotation.bounds.y)
        }
        for target in annotation.targets where !target.screenRect.isEmpty {
            subjectBounds = subjectBounds.isEmpty ? target.screenRect : subjectBounds.union(target.screenRect)
            if annotation.kind == .multiElement, let delta = moveDelta {
                let shifted = RectF(
                    x: target.screenRect.x + delta.dx,
                    y: target.screenRect.y + delta.dy,
                    width: target.screenRect.width,
                    height: target.screenRect.height
                )
                subjectBounds = subjectBounds.union(shifted)
            }
        }
        if let proposed = annotation.proposedBounds, !proposed.isEmpty {
            subjectBounds = subjectBounds.isEmpty ? proposed : subjectBounds.union(proposed)
        }
        let subjectTopLeftPx = topLeftPixelRect(
            from: subjectBounds,
            scale: scale,
            originPoints: imageOriginPoints
        )
        let targetTopLeftPx = topLeftPixelRect(
            from: annotation.bounds,
            scale: scale,
            originPoints: imageOriginPoints
        )

        let imageBoundsTopLeft = CGRect(x: 0, y: 0, width: imgW, height: imgH)
        let expanded = subjectTopLeftPx.insetBy(dx: -padPx, dy: -padPx)
        let clamped = expanded.intersection(imageBoundsTopLeft).integral
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else {
            return nil
        }

        guard let cropped = freezeImage.cropping(to: clamped) else {
            return nil
        }

        let cropW = cropped.width
        let cropH = cropped.height
        guard cropW > 0, cropH > 0, let ctx = makeRGBAContext(width: cropW, height: cropH) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: cropW, height: cropH))
        maskPixels(
            in: ctx, bounds: secureFieldBounds(in: [annotation], windowBounds: windowBounds) + redactionBounds,
            scale: scale, originPoints: imageOriginPoints, cropOffsetPx: clamped.origin
        )

        // Translate annotation rect from image-top-left pixels into crop-local CGContext bottom-left pixels.
        let relTopLeftX = targetTopLeftPx.origin.x - clamped.origin.x
        let relTopLeftY = targetTopLeftPx.origin.y - clamped.origin.y
        let cgRect = CGRect(
            x: relTopLeftX,
            y: CGFloat(cropH) - (relTopLeftY + targetTopLeftPx.size.height),
            width: targetTopLeftPx.size.width,
            height: targetTopLeftPx.size.height
        )

        let proposedCGRect = annotation.proposedBounds.flatMap { proposed -> CGRect? in
            guard !proposed.isEmpty else { return nil }
            let px = topLeftPixelRect(from: proposed, scale: scale, originPoints: imageOriginPoints)
            guard px.width > 0, px.height > 0 else { return nil }
            return CGRect(
                x: px.origin.x - clamped.origin.x,
                y: CGFloat(cropH) - ((px.origin.y - clamped.origin.y) + px.size.height),
                width: px.size.width,
                height: px.size.height
            )
        }

        let lineCGRects = bottomLeftLineRects(
            for: annotation,
            scale: scale,
            originPoints: imageOriginPoints,
            canvasHeightPx: CGFloat(cropH),
            cropOffsetTopLeftPx: clamped.origin
        )
        let targetCGRects = bottomLeftTargetRects(
            for: annotation,
            scale: scale,
            originPoints: imageOriginPoints,
            canvasHeightPx: CGFloat(cropH),
            cropOffsetTopLeftPx: clamped.origin
        )
        drawAnnotationOverlay(
            in: ctx,
            rect: cgRect,
            proposedRect: proposedCGRect,
            annotation: annotation,
            markerColor: markerColor,
            scale: scale,
            canvasSize: CGSize(width: cropW, height: cropH),
            drawTintedFill: false,
            lineRects: lineCGRects,
            targetRects: targetCGRects
        )

        guard let rendered = ctx.makeImage() else { return nil }
        return encodePNG(rendered)
    }

    /// Encode a capture without pin overlays. Leave the source buffer intact for inspection.
    public static func encodePNG(
        _ image: CGImage,
        redactionBounds: [RectF],
        displayScale: Double,
        imageOriginPoints: CGPoint
    ) -> Data? {
        guard !redactionBounds.isEmpty else { return encodePNG(image) }
        return renderComposite(
            freezeImage: image, annotations: [], displayScale: displayScale,
            imageOriginPoints: imageOriginPoints, redactionBounds: redactionBounds
        )
    }

    public static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        // Flat UI rows and repeated rows compress well with None and Up.
        // Limiting the filter search reduces CPU time on Retina screenshots.
        let filters = IMAGEIO_PNG_FILTER_NONE | IMAGEIO_PNG_FILTER_UP
        let properties = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGCompressionFilter: Int(filters)]]
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return data as Data
    }

    public static func pngDimensions(data: Data) -> (width: Int, height: Int)? {
        // Fast PNG IHDR check (signature 8 bytes + length 4 + "IHDR" 4 + width 4 + height 4 = 24 bytes)
        if data.count >= 24 {
            let pngSig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            if data.prefix(8).elementsEqual(pngSig) {
                let w = data.subdata(in: 16..<20).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
                let h = data.subdata(in: 20..<24).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
                if w > 0, h > 0 {
                    return (Int(w), Int(h))
                }
            }
        }
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }

    public static func pngDimensions(atPath path: String) -> (width: Int, height: Int)? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 24), header.count >= 24 else {
            return nil
        }
        return pngDimensions(data: header)
    }

    // MARK: - Private Drawing Helpers

    /// Replace every touched source pixel before any translucent highlight or badge is drawn.
    /// Round outwards in full-image pixels, avoiding a round trip through the cropped origin in points.
    private static func maskPixels(
        in ctx: CGContext, bounds: [RectF], scale: CGFloat, originPoints: CGPoint, cropOffsetPx: CGPoint
    ) {
        guard !bounds.isEmpty else { return }
        let canvas = CGRect(origin: cropOffsetPx, size: CGSize(width: ctx.width, height: ctx.height))
        ctx.saveGState()
        ctx.setBlendMode(.copy)
        ctx.setShouldAntialias(false)
        ctx.setFillColor(obsidianInk)
        for rect in bounds where !rect.isEmpty {
            let pixels = topLeftPixelRect(from: rect, scale: scale, originPoints: originPoints)
                .intersection(canvas).integral
            guard !pixels.isEmpty else { continue }
            ctx.fill(CGRect(
                x: pixels.minX - canvas.minX, y: canvas.maxY - pixels.maxY,
                width: pixels.width, height: pixels.height
            ))
        }
        ctx.restoreGState()
    }

    private static func makeRGBAContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    private static func topLeftPixelRect(
        from rect: RectF,
        scale: CGFloat,
        originPoints: CGPoint
    ) -> CGRect {
        CGRect(
            x: (CGFloat(rect.x) - originPoints.x) * scale,
            y: (CGFloat(rect.y) - originPoints.y) * scale,
            width: max(0, CGFloat(rect.width) * scale),
            height: max(0, CGFloat(rect.height) * scale)
        )
    }

    private static func bottomLeftTargetRects(
        for annotation: Annotation,
        scale: CGFloat,
        originPoints: CGPoint,
        canvasHeightPx: CGFloat,
        cropOffsetTopLeftPx: CGPoint = .zero
    ) -> [CGRect] {
        guard annotation.kind == .multiElement, annotation.targets.count > 1 else {
            return []
        }
        return annotation.targets.compactMap { target in
            let topLeft = topLeftPixelRect(from: target.screenRect, scale: scale, originPoints: originPoints)
            guard topLeft.width > 0, topLeft.height > 0 else { return nil }
            let relX = topLeft.origin.x - cropOffsetTopLeftPx.x
            let relY = topLeft.origin.y - cropOffsetTopLeftPx.y
            return CGRect(
                x: relX,
                y: canvasHeightPx - (relY + topLeft.size.height),
                width: topLeft.size.width,
                height: topLeft.size.height
            )
        }
    }

    private static func bottomLeftLineRects(
        for annotation: Annotation,
        scale: CGFloat,
        originPoints: CGPoint,
        canvasHeightPx: CGFloat,
        cropOffsetTopLeftPx: CGPoint = .zero
    ) -> [CGRect] {
        let sourceRects: [RectF]
        if annotation.kind == .textSelection,
           let lines = annotation.textLineBounds,
           !lines.isEmpty {
            sourceRects = lines
        } else {
            sourceRects = [annotation.bounds]
        }
        return sourceRects.compactMap { line in
            let topLeft = topLeftPixelRect(from: line, scale: scale, originPoints: originPoints)
            guard topLeft.width > 0, topLeft.height > 0 else { return nil }
            let relX = topLeft.origin.x - cropOffsetTopLeftPx.x
            let relY = topLeft.origin.y - cropOffsetTopLeftPx.y
            return CGRect(
                x: relX,
                y: canvasHeightPx - (relY + topLeft.size.height),
                width: topLeft.size.width,
                height: topLeft.size.height
            )
        }
    }

    /// Draws an edge-trimmed displacement arrow with open arrowhead between `sourceRect` and `destinationRect`.
    public static func drawRearrangeArrow(
        in ctx: CGContext,
        from sourceRect: CGRect,
        to destinationRect: CGRect,
        strokeColor: CGColor,
        haloColor: CGColor,
        scale: CGFloat = 1.0
    ) {
        let startCenter = CGPoint(x: sourceRect.midX, y: sourceRect.midY)
        let endCenter = CGPoint(x: destinationRect.midX, y: destinationRect.midY)
        let dx = endCenter.x - startCenter.x
        let dy = endCenter.y - startCenter.y
        let dist = hypot(dx, dy)
        guard dist >= 4.0 * scale else { return }

        let ux = dx / dist
        let uy = dy / dist

        func edgeDistance(in rect: CGRect) -> CGFloat {
            let halfW = max(1.0, rect.width / 2.0)
            let halfH = max(1.0, rect.height / 2.0)
            let tx = abs(ux) > 0.0001 ? halfW / abs(ux) : .greatestFiniteMagnitude
            let ty = abs(uy) > 0.0001 ? halfH / abs(uy) : .greatestFiniteMagnitude
            return min(tx, ty)
        }

        let startOffset = edgeDistance(in: sourceRect) + 3.0 * scale
        let endOffset = edgeDistance(in: destinationRect) + 3.0 * scale
        let startPt: CGPoint
        let endPt: CGPoint
        if startOffset + endOffset + 8.0 * scale < dist {
            startPt = CGPoint(x: startCenter.x + ux * startOffset, y: startCenter.y + uy * startOffset)
            endPt = CGPoint(x: endCenter.x - ux * endOffset, y: endCenter.y - uy * endOffset)
        } else {
            startPt = startCenter
            endPt = endCenter
        }

        let headLen = 7.0 * scale
        let angle = atan2(endPt.y - startPt.y, endPt.x - startPt.x)
        let spread: CGFloat = .pi / 6.0
        let leftWing = CGPoint(
            x: endPt.x - headLen * cos(angle - spread),
            y: endPt.y - headLen * sin(angle - spread)
        )
        let rightWing = CGPoint(
            x: endPt.x - headLen * cos(angle + spread),
            y: endPt.y - headLen * sin(angle + spread)
        )

        let arrowPath = CGMutablePath()
        arrowPath.move(to: startPt)
        arrowPath.addLine(to: endPt)
        arrowPath.move(to: leftWing)
        arrowPath.addLine(to: endPt)
        arrowPath.addLine(to: rightWing)

        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.addPath(arrowPath)
        ctx.setStrokeColor(haloColor)
        ctx.setLineWidth(3.5 * scale)
        ctx.strokePath()

        ctx.addPath(arrowPath)
        ctx.setStrokeColor(strokeColor)
        ctx.setLineWidth(2.0 * scale)
        ctx.strokePath()

        let dotR = 3.0 * scale
        let originDot = CGRect(x: startPt.x - dotR, y: startPt.y - dotR, width: dotR * 2.0, height: dotR * 2.0)
        ctx.setFillColor(strokeColor)
        ctx.fillEllipse(in: originDot)
        ctx.restoreGState()
    }

    private static func drawAnnotationOverlay(
        in ctx: CGContext,
        rect: CGRect,
        proposedRect: CGRect? = nil,
        annotation: Annotation,
        markerColor: MarkerColor = .blue,
        scale: CGFloat,
        canvasSize: CGSize,
        drawTintedFill: Bool,
        lineRects: [CGRect] = [],
        targetRects: [CGRect] = []
    ) {
        if annotation.kind == .textSelection {
            let canvas = CGRect(origin: .zero, size: canvasSize)
            let targets = lineRects.isEmpty ? [rect] : lineRects
            let padX = 1.5 * scale
            let padY = 0.5 * scale
            let selFill = cgColor(markerColor.textHighlightRGB, alpha: 0.30)
            ctx.saveGState()
            ctx.setFillColor(selFill)
            for raw in targets where raw.width > 0 && raw.height > 0 {
                let band = raw.insetBy(dx: -padX, dy: -padY).intersection(canvas)
                guard !band.isNull, !band.isEmpty else { continue }
                let radius = min(2.5 * scale, band.height * 0.18)
                let bandPath = CGPath(roundedRect: band, cornerWidth: radius, cornerHeight: radius, transform: nil)
                ctx.addPath(bandPath)
                ctx.fillPath()
            }
            ctx.restoreGState()

            let anchor = rect.insetBy(dx: -2.0 * scale, dy: -2.0 * scale).intersection(canvas)
            drawPinBadge(
                in: ctx,
                nearTopLeftOf: (!anchor.isNull && !anchor.isEmpty) ? anchor : rect,
                annotation: annotation,
                markerColor: markerColor,
                scale: scale,
                canvasSize: canvasSize
            )
            return
        }

        let isLayoutRegion = annotation.layoutIntent == .placement || annotation.layoutIntent == .rearrange
        let strokeColor = cgColor(markerColor.strokeRGB, alpha: 0.95)
        let tintFill = cgColor(markerColor.badgeRGB, alpha: 0.08)
        let lineWidth = 2.0 * scale
        let gap = highlightGapPoints * scale

        if annotation.kind == .multiElement && targetRects.count > 1 {
            var badgeAnchorRect: CGRect? = nil
            for itemRect in targetRects {
                guard let itemGeom = outsetStrokeGeometry(
                    for: itemRect,
                    lineWidth: lineWidth,
                    gap: gap,
                    canvasSize: canvasSize
                ) else { continue }
                ctx.saveGState()
                if drawTintedFill || annotation.layoutIntent == .placement {
                    ctx.setFillColor(tintFill)
                    ctx.fill(itemGeom.fillRect)
                }
                if isLayoutRegion {
                    ctx.setLineDash(phase: 0, lengths: [6.0 * scale, 4.0 * scale])
                }
                ctx.setStrokeColor(outerHaloStroke)
                ctx.setLineWidth(lineWidth + 1.5 * scale)
                ctx.stroke(itemGeom.strokeRect)
                ctx.setStrokeColor(strokeColor)
                ctx.setLineWidth(lineWidth)
                ctx.stroke(itemGeom.strokeRect)
                ctx.restoreGState()

                let candidate = itemGeom.visualOuterRect
                if let current = badgeAnchorRect {
                    if candidate.maxY > current.maxY + 2.0 ||
                        (abs(candidate.maxY - current.maxY) <= 2.0 && candidate.minX < current.minX) {
                        badgeAnchorRect = candidate
                    }
                } else {
                    badgeAnchorRect = candidate
                }
            }

            if annotation.layoutIntent == .rearrange, let proposedRect {
                let moveDX = proposedRect.minX - rect.minX
                let moveDY = proposedRect.minY - rect.minY
                for itemRect in targetRects {
                    let shifted = itemRect.offsetBy(dx: moveDX, dy: moveDY)
                    guard let destGeom = outsetStrokeGeometry(
                        for: shifted,
                        lineWidth: lineWidth,
                        gap: 0,
                        canvasSize: canvasSize
                    ) else { continue }
                    ctx.saveGState()
                    ctx.setFillColor(cgColor(markerColor.badgeRGB, alpha: 0.12))
                    ctx.fill(destGeom.fillRect)
                    ctx.setLineDash(phase: 0, lengths: [6.0 * scale, 4.0 * scale])
                    ctx.setStrokeColor(outerHaloStroke)
                    ctx.setLineWidth(lineWidth + 1.5 * scale)
                    ctx.stroke(destGeom.strokeRect)
                    ctx.setStrokeColor(strokeColor)
                    ctx.setLineWidth(lineWidth)
                    ctx.stroke(destGeom.strokeRect)
                    ctx.restoreGState()
                }
                drawRearrangeArrow(
                    in: ctx,
                    from: rect,
                    to: proposedRect,
                    strokeColor: strokeColor,
                    haloColor: outerHaloStroke,
                    scale: scale
                )
            }

            drawPinBadge(
                in: ctx,
                nearTopLeftOf: badgeAnchorRect ?? rect,
                annotation: annotation,
                markerColor: markerColor,
                scale: scale,
                canvasSize: canvasSize
            )
            return
        }

        let geom = outsetStrokeGeometry(
            for: rect,
            lineWidth: lineWidth,
            gap: gap,
            canvasSize: canvasSize
        )

        if let geom {
            ctx.saveGState()
            if drawTintedFill || annotation.layoutIntent == .placement {
                ctx.setFillColor(tintFill)
                ctx.fill(geom.fillRect)
            }
            if annotation.kind == .region || isLayoutRegion {
                ctx.setLineDash(phase: 0, lengths: [6.0 * scale, 4.0 * scale])
            }
            ctx.setStrokeColor(outerHaloStroke)
            ctx.setLineWidth(lineWidth + 1.5 * scale)
            ctx.stroke(geom.strokeRect)
            ctx.setStrokeColor(strokeColor)
            ctx.setLineWidth(lineWidth)
            ctx.stroke(geom.strokeRect)
            ctx.restoreGState()
        }

        if annotation.layoutIntent == .rearrange,
           let proposedRect,
           let destGeom = outsetStrokeGeometry(
               for: proposedRect,
               lineWidth: lineWidth,
               gap: 0,
               canvasSize: canvasSize
           ) {
            ctx.saveGState()
            ctx.setFillColor(cgColor(markerColor.badgeRGB, alpha: 0.12))
            ctx.fill(destGeom.fillRect)
            ctx.setLineDash(phase: 0, lengths: [6.0 * scale, 4.0 * scale])
            ctx.setStrokeColor(outerHaloStroke)
            ctx.setLineWidth(lineWidth + 1.5 * scale)
            ctx.stroke(destGeom.strokeRect)
            ctx.setStrokeColor(strokeColor)
            ctx.setLineWidth(lineWidth)
            ctx.stroke(destGeom.strokeRect)
            ctx.restoreGState()

            drawRearrangeArrow(
                in: ctx,
                from: rect,
                to: proposedRect,
                strokeColor: strokeColor,
                haloColor: outerHaloStroke,
                scale: scale
            )
        }

        drawPinBadge(
            in: ctx,
            nearTopLeftOf: geom?.visualOuterRect ?? rect,
            annotation: annotation,
            markerColor: markerColor,
            scale: scale,
            canvasSize: canvasSize
        )
    }

    /// Computes a badge rect in bottom-left coordinates positioned outside `rect`
    /// (preferring above top-left, then below bottom-left, then left gutter) so short controls remain legible.
    public static func pinBadgeRectCG(
        forBottomLeftRect rect: CGRect,
        badgeSize: CGFloat,
        gap: CGFloat = 4.0,
        margin: CGFloat = 4.0,
        canvasSize: CGSize
    ) -> CGRect {
        let maxX = max(margin, canvasSize.width - badgeSize - margin)
        let maxY = max(margin, canvasSize.height - badgeSize - margin)

        var badgeX = rect.minX
        let badgeY: CGFloat

        let aboveY = rect.maxY + gap
        let belowY = rect.minY - gap - badgeSize
        let leftX = rect.minX - gap - badgeSize

        if aboveY + badgeSize + margin <= canvasSize.height {
            badgeY = aboveY
        } else if belowY >= margin {
            badgeY = belowY
        } else if leftX >= margin {
            badgeX = leftX
            badgeY = rect.midY - badgeSize / 2.0
        } else {
            badgeY = rect.maxY - badgeSize
        }

        return CGRect(
            x: min(max(badgeX, margin), maxX),
            y: min(max(badgeY, margin), maxY),
            width: badgeSize,
            height: badgeSize
        )
    }

    private static func drawPinBadge(
        in ctx: CGContext,
        nearTopLeftOf rect: CGRect,
        annotation: Annotation,
        markerColor: MarkerColor = .blue,
        scale: CGFloat,
        canvasSize: CGSize
    ) {
        let badgeSize = 22.0 * scale
        let gap = 2.0 * scale
        let margin = 2.0 * scale
        let badgeRect = pinBadgeRectCG(
            forBottomLeftRect: rect,
            badgeSize: badgeSize,
            gap: gap,
            margin: margin,
            canvasSize: canvasSize
        )

        let bgColor: CGColor
        let fgColor: CGColor
        let ringColor: CGColor
        let ringWidth: CGFloat
        let drawOuterHairline: Bool
        let labelText: String

        switch annotation.status {
        case .pending:
            bgColor = cgColor(markerColor.badgeRGB, alpha: 1.0)
            fgColor = pureWhite
            ringColor = pureWhite
            ringWidth = 1.75 * scale
            drawOuterHairline = true
            labelText = "\(annotation.pinNumber)"
        case .acknowledged:
            bgColor = acknowledgedBg
            fgColor = pureWhite
            ringColor = cgColor(markerColor.strokeRGB, alpha: 1.0)
            ringWidth = 1.5 * scale
            drawOuterHairline = true
            labelText = "\(annotation.pinNumber)"
        case .resolved:
            bgColor = resolvedBg
            fgColor = pureWhite
            ringColor = resolvedRing
            ringWidth = 1.0 * scale
            drawOuterHairline = false
            labelText = "✓"
        case .dismissed:
            bgColor = dismissedBg
            fgColor = dismissedInk
            ringColor = obsidianInk
            ringWidth = 1.0 * scale
            drawOuterHairline = false
            labelText = "\(annotation.pinNumber)"
        }

        ctx.saveGState()
        if drawOuterHairline {
            ctx.setStrokeColor(badgeOuterHairline)
            ctx.setLineWidth(1.0 * scale)
            ctx.strokeEllipse(in: badgeRect.insetBy(dx: -0.5 * scale, dy: -0.5 * scale))
        }
        ctx.setFillColor(bgColor)
        ctx.fillEllipse(in: badgeRect)

        ctx.setStrokeColor(ringColor)
        ctx.setLineWidth(ringWidth)
        ctx.strokeEllipse(in: badgeRect.insetBy(dx: ringWidth / 2.0, dy: ringWidth / 2.0))

        let fontSize = (labelText.count >= 2 ? 10.5 : 11.5) * scale
        let baseFont = CTFontCreateUIFontForLanguage(.system, fontSize, nil) ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let font = CTFontCreateCopyWithSymbolicTraits(baseFont, fontSize, nil, .boldTrait, .boldTrait) ?? baseFont
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
            NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): fgColor,
        ]
        let attrStr = NSAttributedString(string: labelText, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attrStr)
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let textX = badgeRect.midX - glyphBounds.midX
        let textY = badgeRect.midY - glyphBounds.midY
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: textX, y: textY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
