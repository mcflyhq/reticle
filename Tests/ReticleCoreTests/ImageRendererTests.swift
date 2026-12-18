import CoreGraphics
import Foundation
import XCTest
@testable import ReticleCore

final class ImageRendererTests: XCTestCase {
    private func makeTestImageWithTopLeftMarker(
        width: Int = 400,
        height: Int = 300,
        markerTopLeftRect: CGRect
    ) -> CGImage {
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // Dark background (#101014)
        ctx.setFillColor(CGColor(red: 16.0 / 255.0, green: 16.0 / 255.0, blue: 20.0 / 255.0, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Draw bright blue marker at top-left coordinates (convert to CG bottom-left)
        let cgY = CGFloat(height) - (markerTopLeftRect.origin.y + markerTopLeftRect.size.height)
        ctx.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.95, alpha: 1.0))
        ctx.fill(CGRect(x: markerTopLeftRect.origin.x, y: cgY, width: markerTopLeftRect.width, height: markerTopLeftRect.height))

        return ctx.makeImage()!
    }

    private func decodePixels(_ pngData: Data) -> (width: Int, height: Int, rgba: [UInt8])? {
        guard let image = ClipCache.decodeCGImage(from: pngData) else { return nil }
        let w = image.width
        let h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(
            data: &bytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (w, h, bytes)
    }

    func testSecureAXMarkersHideAllTouchedRetinaPixelsInCropAndComposite() throws {
        let origin = CGPoint(x: -1200, y: -360)
        // The field spans (102.5, 80.25) to (212.25, 126.75) in the source.
        let field = RectF(x: -1148.75, y: -319.875, width: 54.875, height: 23.25)
        let marked = makeTestImageWithTopLeftMarker(markerTopLeftRect: CGRect(x: 102, y: 80, width: 111, height: 47))
        let blank = makeTestImageWithTopLeftMarker(markerTopLeftRect: .zero)
        let cropBounds = RectF(x: -1164.875, y: -341.125, width: 120, height: 100)
        let redacted = ReticleConstants.redactedSecureFieldValue
        let cases: [(target: TargetElementMeta, secure: Bool)] = [
            (TargetElementMeta(role: "AXSecureTextField", screenRect: field), true),
            (TargetElementMeta(role: "AXTextField", subrole: "AXSecureTextField", screenRect: field), true),
            (TargetElementMeta(role: "AXStaticText", valuePreview: redacted, screenRect: field), true),
            (TargetElementMeta(role: "AXSecureTextField"), true), // Legacy pin with only annotation bounds.
            (TargetElementMeta(role: "AXTextField", title: "Password", screenRect: field), false),
        ]
        for (target, secure) in cases {
            let pin = Annotation(
                pinNumber: 1, sessionId: "session", kind: .element, comment: "Field",
                bounds: field, targets: [target]
            )
            func crop(_ image: CGImage) throws -> Data {
                try XCTUnwrap(ImageRenderer.renderCrop(
                    freezeImage: image, annotation: pin, padding: 16, displayScale: 2, imageOriginPoints: origin
                ))
            }
            func composite(_ image: CGImage) throws -> Data {
                try XCTUnwrap(ImageRenderer.renderComposite(
                    freezeImage: image, annotations: [pin], displayScale: 2,
                    imageOriginPoints: origin, cropBounds: cropBounds
                ))
            }
            // Every source pixel touched by the field differs, including all 4 partially covered edges.
            XCTAssertEqual(try crop(marked) == crop(blank), secure, "Target \(target)")
            XCTAssertEqual(try composite(marked) == composite(blank), secure, "Target \(target)")
        }
    }

    func testSecureSiblingIsMaskedAtCropBoundaryWithoutChangingAdjacentPixels() throws {
        let selected = Annotation(
            pinNumber: 1, sessionId: "s", kind: .region, comment: "Keep",
            bounds: RectF(x: 130, y: 90, width: 70, height: 40)
        )
        let sibling = Annotation(
            pinNumber: 2, sessionId: "s", kind: .textSelection, status: .dismissed, comment: "Hidden",
            quotedText: ReticleConstants.redactedSecureFieldValue,
            bounds: RectF(x: 82.25, y: 96.5, width: 30, height: 14.25)
        )
        let masks = ImageRenderer.secureFieldBounds(in: [selected, sibling])
        XCTAssertEqual(masks, [sibling.bounds])
        // The left 8 pixels are outside the crop. No badge or stroke crosses this part of the padding.
        let marked = makeTestImageWithTopLeftMarker(markerTopLeftRect: CGRect(x: 82, y: 96, width: 31, height: 15))
        let blank = makeTestImageWithTopLeftMarker(markerTopLeftRect: .zero)
        func crop(_ image: CGImage, masks: [RectF]) throws -> Data {
            try XCTUnwrap(ImageRenderer.renderCrop(
                freezeImage: image, annotation: selected, padding: 40, redactionBounds: masks
            ))
        }
        func composite(_ image: CGImage) throws -> Data {
            try XCTUnwrap(ImageRenderer.renderComposite(
                freezeImage: image, annotations: [selected], displayScale: 1,
                cropBounds: RectF(x: 90, y: 50, width: 150, height: 120), redactionBounds: masks
            ))
        }
        let masked = try crop(marked, masks: masks)
        XCTAssertEqual(masked, try crop(blank, masks: masks))
        XCTAssertEqual(try composite(marked), try composite(blank))
        let result = try XCTUnwrap(decodePixels(masked))
        let control = try XCTUnwrap(decodePixels(crop(marked, masks: [])))
        XCTAssertEqual(result.width, 150)
        XCTAssertEqual(result.height, 120)
        for y in 0..<result.height {
            for x in 0..<result.width {
                let i = (y * result.width + x) * 4
                let pixel = result.rgba[i..<(i + 4)]
                if x < 23 && (46...60).contains(y) {
                    XCTAssertEqual(pixel.last, 255)
                    XCTAssertLessThan(pixel[i + 2], 40)
                } else if pixel != control.rgba[i..<(i + 4)] {
                    XCTFail("Unrelated pixel changed at (\(x), \(y))")
                    return
                }
            }
        }
    }

    func testWindowRelativeSecureTargetInMixedSelectionUsesOnlyItsSourceBounds() throws {
        let origin = PointF(x: -600, y: 50)
        let window = RectF(x: -560, y: 90, width: 320, height: 240)
        let field = RectF(x: -420, y: 150, width: 100, height: 30)
        let secure = TargetElementMeta(
            role: "AXSecureTextField", windowRelativeRect: RectF(x: 140, y: 60, width: 100, height: 30)
        )
        let ordinary = TargetElementMeta(
            role: "AXTextField", title: "API Key", screenRect: RectF(x: -520, y: 150, width: 60, height: 30)
        )
        let pin = Annotation(
            pinNumber: 1, sessionId: "s", kind: .multiElement, layoutIntent: .rearrange, comment: "Move",
            quotedText: ReticleConstants.redactedSecureFieldValue,
            bounds: field.union(ordinary.screenRect), targets: [secure, ordinary],
            proposedBounds: RectF(x: -520, y: 240, width: 200, height: 30)
        )
        let session = AnnotationSession(
            id: "s", title: "Mock",
            surface: TargetSurfaceContext(surfaceKind: .nativeMacOS, appName: "Mock", windowBounds: window, displayScale: 1),
            imageOriginPoints: origin, annotations: [pin]
        )
        XCTAssertEqual(ImageRenderer.secureFieldBounds(in: [pin], windowBounds: window), [field])
        func render(_ marker: CGRect) throws -> Data {
            let image = makeTestImageWithTopLeftMarker(markerTopLeftRect: marker)
            return try XCTUnwrap(ImageRenderer.renderComposite(freezeImage: image, session: session, cropBounds: window))
        }
        let blank = try render(.zero)
        XCTAssertEqual(try render(CGRect(x: 180, y: 100, width: 100, height: 30)), blank)
        XCTAssertNotEqual(try render(CGRect(x: 80, y: 100, width: 60, height: 30)), blank)
        XCTAssertNotEqual(try render(CGRect(x: 180, y: 190, width: 100, height: 30)), blank)
    }

    func testEncodePNGPreservesDisplayP3PixelsAndAlpha() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let rgba = Data([
            255, 0, 0, 255,  0, 128, 0, 128,  0, 0, 0, 0,
            0, 0, 255, 255,  32, 16, 8, 64,  47, 92, 201, 255,
        ])
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        let source = try XCTUnwrap(CGImage(
            width: 3, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 12, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: info), provider: try XCTUnwrap(CGDataProvider(data: rgba as CFData)),
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let png = try XCTUnwrap(ImageRenderer.encodePNG(source))
        let decoded = try XCTUnwrap(ClipCache.decodeCGImage(from: png))
        XCTAssertEqual(decoded.width, 3)
        XCTAssertEqual(decoded.height, 2)
        XCTAssertEqual(decoded.colorSpace, space)

        let output = try XCTUnwrap(CGContext(
            data: nil, width: 3, height: 2, bitsPerComponent: 8, bytesPerRow: 12, space: space, bitmapInfo: info
        ))
        output.draw(decoded, in: CGRect(x: 0, y: 0, width: 3, height: 2))
        XCTAssertEqual(Data(bytes: try XCTUnwrap(output.data), count: rgba.count), rgba)
    }

    func testRawCaptureMasksAreOpaqueClippedAndDoNotMutateTheSource() throws {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 80, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.clear(CGRect(x: 0, y: 0, width: 80, height: 64))
        let transparent = try XCTUnwrap(ctx.makeImage())
        let original = try XCTUnwrap(ImageRenderer.encodePNG(transparent))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 59, width: 8, height: 5))
        ctx.fill(CGRect(x: 78, y: 0, width: 2, height: 1))
        let marked = try XCTUnwrap(ctx.makeImage())
        let masks = [
            RectF(x: 318.5, y: -222, width: 6.5, height: 5.25),
            RectF(x: 372.5, y: -178, width: 10, height: 8),
            RectF(x: 0, y: 0, width: 100, height: 100), // Offscreen.
            .zero,
        ]
        func encode(_ image: CGImage, masks: [RectF]) throws -> Data {
            try XCTUnwrap(ImageRenderer.encodePNG(
                image, redactionBounds: masks, displayScale: 1.5, imageOriginPoints: CGPoint(x: 320, y: -220)
            ))
        }
        let result = try encode(transparent, masks: masks)
        XCTAssertEqual(result, try encode(marked, masks: masks))
        let pixels = try XCTUnwrap(decodePixels(result))
        XCTAssertEqual(pixels.width, 80)
        XCTAssertEqual(pixels.height, 64)
        for y in 0..<pixels.height {
            for x in 0..<pixels.width {
                let masked = (x < 8 && y < 5) || (x >= 78 && y == 63)
                XCTAssertEqual(pixels.rgba[(y * pixels.width + x) * 4 + 3], masked ? 255 : 0)
            }
        }
        XCTAssertEqual(try encode(transparent, masks: []), original)
        XCTAssertNotEqual(try encode(marked, masks: []), original)
    }

    func testInvalidCompositeCropNeverExportsTheEntireDisplay() throws {
        let image = makeTestImageWithTopLeftMarker(markerTopLeftRect: .zero)
        func render(_ bounds: RectF) -> Data? {
            ImageRenderer.renderComposite(freezeImage: image, annotations: [], displayScale: 1, cropBounds: bounds)
        }
        XCTAssertNil(render(.zero))
        XCTAssertNil(render(RectF(x: 401, y: 301, width: 20, height: 20)))
        let edge = try XCTUnwrap(render(RectF(x: 399.75, y: 299.5, width: 20, height: 20)))
        let size = try XCTUnwrap(ImageRenderer.pngDimensions(data: edge))
        XCTAssertEqual(size.width, 1)
        XCTAssertEqual(size.height, 1)
    }

    func testRenderCompositeValidPNGAndDrawsAnnotations() throws {
        let freeze = makeTestImageWithTopLeftMarker(
            width: 400,
            height: 300,
            markerTopLeftRect: CGRect(x: 100, y: 80, width: 80, height: 40)
        )
        let surface = TargetSurfaceContext(
            surfaceKind: .nativeMacOS,
            appName: "MockApp",
            windowBounds: RectF(x: 0, y: 0, width: 400, height: 300),
            displayScale: 1.0
        )
        let annotations = [
            Annotation(
                id: "ann_1",
                pinNumber: 1,
                sessionId: "ses_1",
                kind: .element,
                status: .pending,
                comment: "Check pending pin",
                bounds: RectF(x: 100, y: 80, width: 80, height: 40)
            ),
            Annotation(
                id: "ann_2",
                pinNumber: 2,
                sessionId: "ses_1",
                kind: .region,
                layoutIntent: .placement,
                status: .resolved,
                comment: "Check resolved pin",
                bounds: RectF(x: 240, y: 180, width: 90, height: 50)
            ),
        ]
        let session = AnnotationSession(
            id: "ses_1",
            title: "MockApp",
            surface: surface,
            annotations: annotations
        )

        let pngData = try XCTUnwrap(ImageRenderer.renderComposite(freezeImage: freeze, session: session))
        let dims = try XCTUnwrap(ImageRenderer.pngDimensions(data: pngData))
        XCTAssertEqual(dims.width, 400)
        XCTAssertEqual(dims.height, 300)

        let rawOrig = try XCTUnwrap(ImageRenderer.encodePNG(freeze))
        XCTAssertNotEqual(pngData, rawOrig)
    }

    func testRenderCropOrientationPaddingAndEdgeClamping() throws {
        // Place a blue square at top-left (x: 160, y: 40, w: 60, h: 40) in a 400x300 image.
        let freeze = makeTestImageWithTopLeftMarker(
            width: 400,
            height: 300,
            markerTopLeftRect: CGRect(x: 160, y: 40, width: 60, height: 40)
        )

        let centeredAnn = Annotation(
            id: "ann_center",
            pinNumber: 1,
            sessionId: "ses_1",
            kind: .element,
            comment: "Verify top-left orientation",
            bounds: RectF(x: 160, y: 40, width: 60, height: 40)
        )

        let cropData = try XCTUnwrap(ImageRenderer.renderCrop(freezeImage: freeze, annotation: centeredAnn, padding: 32, displayScale: 1.0))
        let decoded = try XCTUnwrap(decodePixels(cropData))
        // Expected crop dimensions: (60 + 64) x (40 + 64) = 124 x 104
        XCTAssertEqual(decoded.width, 124)
        XCTAssertEqual(decoded.height, 104)

        // Center pixel of the crop should be inside the blue marker (blue channel >> red channel)
        let cx = decoded.width / 2
        let cy = decoded.height / 2
        let offset = (cy * decoded.width + cx) * 4
        let r = decoded.rgba[offset]
        let b = decoded.rgba[offset + 2]
        XCTAssertGreaterThan(b, 180, "Center of crop should capture the blue top-left marker, not background")
        XCTAssertLessThan(r, 60)

        // Edge clamping near top-left (2, 2, 40, 20) with 32pt padding -> clamped at x=0,y=0 -> width=74, height=54
        let edgeAnn = Annotation(
            id: "ann_edge",
            pinNumber: 2,
            sessionId: "ses_1",
            kind: .region,
            comment: "Near corner",
            bounds: RectF(x: 2, y: 2, width: 40, height: 20)
        )
        let edgeCrop = try XCTUnwrap(ImageRenderer.renderCrop(freezeImage: freeze, annotation: edgeAnn, padding: 32, displayScale: 1.0))
        let edgeDims = try XCTUnwrap(ImageRenderer.pngDimensions(data: edgeCrop))
        XCTAssertEqual(edgeDims.width, 74)
        XCTAssertEqual(edgeDims.height, 54)

        // Completely out-of-bounds annotation returns nil cleanly
        let outsideAnn = Annotation(
            id: "ann_outside",
            pinNumber: 3,
            sessionId: "ses_1",
            kind: .region,
            comment: "Outside",
            bounds: RectF(x: 900, y: 900, width: 40, height: 40)
        )
        XCTAssertNil(ImageRenderer.renderCrop(freezeImage: freeze, annotation: outsideAnn, padding: 32, displayScale: 1.0))
    }

    func testRenderCropRetina2xScale() throws {
        let freeze = makeTestImageWithTopLeftMarker(
            width: 800,
            height: 600,
            markerTopLeftRect: CGRect(x: 200, y: 120, width: 100, height: 60)
        )
        let ann = Annotation(
            id: "ann_2x",
            pinNumber: 1,
            sessionId: "ses_2x",
            kind: .element,
            comment: "2x Retina crop",
            bounds: RectF(x: 100, y: 60, width: 50, height: 30)
        )

        let cropData = try XCTUnwrap(ImageRenderer.renderCrop(freezeImage: freeze, annotation: ann, padding: 32, displayScale: 2.0))
        let dims = try XCTUnwrap(ImageRenderer.pngDimensions(data: cropData))
        // (50 + 64) * 2 = 228, (30 + 64) * 2 = 188
        XCTAssertEqual(dims.width, 228)
        XCTAssertEqual(dims.height, 188)
    }

    func testRenderCropPinBadgeDoesNotOccludeShortTargetRect() throws {
        // Test badge placement helper directly: prefers above target, flips below at top edge.
        let targetBottomLeft = CGRect(x: 64, y: 64, width: 380, height: 30)
        let cropSize = CGSize(width: 508, height: 158)
        let aboveBadge = ImageRenderer.pinBadgeRectCG(
            forBottomLeftRect: targetBottomLeft,
            badgeSize: 44,
            gap: 8,
            margin: 8,
            canvasSize: cropSize
        )
        XCTAssertFalse(aboveBadge.intersects(targetBottomLeft))
        XCTAssertGreaterThanOrEqual(aboveBadge.minY, targetBottomLeft.maxY + 8)

        let topEdgeTarget = CGRect(x: 2, y: 32, width: 40, height: 20)
        let flippedBelow = ImageRenderer.pinBadgeRectCG(
            forBottomLeftRect: topEdgeTarget,
            badgeSize: 22,
            gap: 4,
            margin: 4,
            canvasSize: CGSize(width: 74, height: 54)
        )
        XCTAssertFalse(flippedBelow.intersects(topEdgeTarget))
        XCTAssertLessThanOrEqual(flippedBelow.maxY, topEdgeTarget.minY - 4)

        // Render @2x crop of a 190x15 field matching Journal's AXTextField height and verify interior pixels remain unoccluded.
        let freeze = makeTestImageWithTopLeftMarker(
            width: 800,
            height: 400,
            markerTopLeftRect: CGRect(x: 200, y: 160, width: 380, height: 30)
        )
        let ann = Annotation(
            id: "ann_short_field",
            pinNumber: 1,
            sessionId: "ses_short",
            kind: .element,
            comment: "Make font larger",
            bounds: RectF(x: 100, y: 80, width: 190, height: 15)
        )

        let cropData = try XCTUnwrap(
            ImageRenderer.renderCrop(freezeImage: freeze, annotation: ann, padding: 32, displayScale: 2.0)
        )
        let decoded = try XCTUnwrap(decodePixels(cropData))
        XCTAssertEqual(decoded.width, 508)
        XCTAssertEqual(decoded.height, 158)

        // Left interior pixel inside the 2pt (4px) border at vertical center of the 15pt (30px) field.
        let sampleX = 64 + 12
        let sampleY = decoded.height / 2
        let offset = (sampleY * decoded.width + sampleX) * 4
        let r = decoded.rgba[offset]
        let b = decoded.rgba[offset + 2]
        XCTAssertGreaterThan(b, 180, "Pin badge should sit outside the 190x15 target box rather than occluding the left text")
        XCTAssertLessThan(r, 60)
    }

    func testOutsetStrokePreservesTargetEdgePixelsInCropAndComposite() throws {
        let freeze = makeTestImageWithTopLeftMarker(
            width: 400,
            height: 300,
            markerTopLeftRect: CGRect(x: 100, y: 80, width: 80, height: 40)
        )
        let ann = Annotation(
            id: "ann_outset",
            pinNumber: 1,
            sessionId: "ses_outset",
            kind: .element,
            comment: "Outset stroke check",
            bounds: RectF(x: 100, y: 80, width: 80, height: 40)
        )

        func pixelAt(_ decoded: (width: Int, height: Int, rgba: [UInt8]), topLeftX x: Int, topLeftY y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            let idx = (y * decoded.width + x) * 4
            return (decoded.rgba[idx], decoded.rgba[idx + 1], decoded.rgba[idx + 2])
        }

        // 1. Crop preserves inner edge pixels untouched while stroke sits 2..4px outside
        let cropData = try XCTUnwrap(ImageRenderer.renderCrop(freezeImage: freeze, annotation: ann, padding: 32, displayScale: 1.0))
        let crop = try XCTUnwrap(decodePixels(cropData))
        XCTAssertEqual(crop.width, 144)
        XCTAssertEqual(crop.height, 104)
        for (px, py) in [(32, 32), (111, 32), (32, 71), (111, 71), (72, 32), (111, 52)] {
            let c = pixelAt(crop, topLeftX: px, topLeftY: py)
            XCTAssertGreaterThan(c.b, 180, "Edge pixel (\(px),\(py)) should remain target blue")
            XCTAssertLessThan(c.r, 60)
        }
        let outerStroke = pixelAt(crop, topLeftX: 29, topLeftY: 52)
        XCTAssertGreaterThan(outerStroke.b, 180, "Signal Blue stroke should paint outside the 2pt gap")
        XCTAssertGreaterThan(Int(outerStroke.b), Int(outerStroke.r) + 100, "Signal Blue stroke should dominate red channel")

        // 2. Composite also keeps inner edge pixels untouched even with outer tint fill enabled
        let session = AnnotationSession(
            id: "ses_outset",
            title: "Outset",
            surface: TargetSurfaceContext(surfaceKind: .nativeMacOS, appName: "Mock", displayScale: 1.0),
            annotations: [ann]
        )
        let compData = try XCTUnwrap(ImageRenderer.renderComposite(freezeImage: freeze, session: session, displayScale: 1.0))
        let comp = try XCTUnwrap(decodePixels(compData))
        for (px, py) in [(100, 80), (179, 80), (100, 119), (179, 119)] {
            let c = pixelAt(comp, topLeftX: px, topLeftY: py)
            XCTAssertGreaterThan(c.b, 180, "Composite edge pixel (\(px),\(py)) should remain target blue")
            XCTAssertLessThan(c.r, 60)
        }
        let compStroke = pixelAt(comp, topLeftX: 97, topLeftY: 100)
        XCTAssertGreaterThan(compStroke.b, 180)
        XCTAssertGreaterThan(Int(compStroke.b), Int(compStroke.r) + 100)
    }

    func testResolveCompositeCropBoundsAndCroppedRender() throws {
        let imagePts = RectF(x: 0, y: 0, width: 1200, height: 842)
        let windowBounds = RectF(x: 0, y: 0, width: 1200, height: 842)
        let webArea = RectF(x: 0, y: 62, width: 1200, height: 780)
        let inContentPin = Annotation(
            id: "ann_in",
            pinNumber: 1,
            sessionId: "s",
            kind: .element,
            comment: "Header",
            bounds: RectF(x: 100, y: 120, width: 120, height: 32)
        )
        let inChromePin = Annotation(
            id: "ann_chrome",
            pinNumber: 2,
            sessionId: "s",
            kind: .element,
            comment: "Tab",
            bounds: RectF(x: 120, y: 20, width: 140, height: 28)
        )

        XCTAssertEqual(
            ImageRenderer.resolveCompositeCropBounds(
                imageBoundsPoints: imagePts,
                windowBounds: windowBounds,
                webAreaFrame: webArea,
                annotations: [inContentPin]
            ),
            webArea
        )
        XCTAssertEqual(
            ImageRenderer.resolveCompositeCropBounds(
                imageBoundsPoints: imagePts,
                windowBounds: windowBounds,
                webAreaFrame: webArea,
                annotations: [inContentPin, inChromePin]
            ),
            windowBounds
        )
        let insetWebArea = RectF(x: 10, y: 62, width: 1180, height: 770)
        let sideBorderGrazePin = Annotation(
            id: "ann_side_graze",
            pinNumber: 3,
            sessionId: "s",
            kind: .region,
            comment: "Full-width footer",
            bounds: RectF(x: 20, y: 120, width: 1175, height: 400)
        )
        XCTAssertEqual(
            ImageRenderer.resolveCompositeCropBounds(
                imageBoundsPoints: imagePts,
                windowBounds: windowBounds,
                webAreaFrame: insetWebArea,
                annotations: [sideBorderGrazePin]
            ),
            insetWebArea
        )
        XCTAssertNil(
            ImageRenderer.resolveCompositeCropBounds(
                imageBoundsPoints: imagePts,
                windowBounds: nil,
                webAreaFrame: nil,
                annotations: [inContentPin]
            )
        )

        // Cropped composite adjusts annotation coordinates accurately
        let freeze = makeTestImageWithTopLeftMarker(
            width: 400,
            height: 300,
            markerTopLeftRect: CGRect(x: 100, y: 80, width: 80, height: 40)
        )
        let croppedComp = try XCTUnwrap(
            ImageRenderer.renderComposite(
                freezeImage: freeze,
                annotations: [inContentPin.withBounds(RectF(x: 100, y: 80, width: 80, height: 40))],
                displayScale: 1.0,
                imageOriginPoints: .zero,
                cropBounds: RectF(x: 40, y: 50, width: 200, height: 160)
            )
        )
        let decoded = try XCTUnwrap(decodePixels(croppedComp))
        XCTAssertEqual(decoded.width, 200)
        XCTAssertEqual(decoded.height, 160)
        let localCenterX = 100
        let localCenterY = 50
        let offset = (localCenterY * decoded.width + localCenterX) * 4
        XCTAssertGreaterThan(decoded.rgba[offset + 2], 180)
    }

    func testLumaSignatureMatchesIdenticalAndDetectsScrollShift() throws {
        let imgA = makeTestImageWithTopLeftMarker(
            width: 400,
            height: 300,
            markerTopLeftRect: CGRect(x: 40, y: 40, width: 320, height: 60)
        )
        let imgSlightlyModified = makeTestImageWithTopLeftMarker(
            width: 400,
            height: 300,
            markerTopLeftRect: CGRect(x: 40, y: 40, width: 320, height: 61)
        )
        let imgScrolled = makeTestImageWithTopLeftMarker(
            width: 400,
            height: 300,
            markerTopLeftRect: CGRect(x: 40, y: 140, width: 320, height: 60)
        )

        let bounds = RectF(x: 0, y: 0, width: 400, height: 300)
        let sigA = try XCTUnwrap(ImageRenderer.lumaSignature(of: imgA, cropBounds: bounds, imageOriginPoints: .zero, displayScale: 1.0))
        let sigSame = try XCTUnwrap(ImageRenderer.lumaSignature(of: imgA, cropBounds: bounds, imageOriginPoints: .zero, displayScale: 1.0))
        let sigMicro = try XCTUnwrap(ImageRenderer.lumaSignature(of: imgSlightlyModified, cropBounds: bounds, imageOriginPoints: .zero, displayScale: 1.0))
        let sigScrolled = try XCTUnwrap(ImageRenderer.lumaSignature(of: imgScrolled, cropBounds: bounds, imageOriginPoints: .zero, displayScale: 1.0))

        XCTAssertTrue(ImageRenderer.framesMatch(sigA, sigSame))
        XCTAssertEqual(ImageRenderer.quantizedSignatureHash(sigA), ImageRenderer.quantizedSignatureHash(sigSame))
        XCTAssertTrue(ImageRenderer.framesMatch(sigA, sigMicro, channelTolerance: 16, maxChangedFraction: 0.04))
        XCTAssertFalse(ImageRenderer.framesMatch(sigA, sigScrolled))
    }

    func testRenderTextSelectionDrawsPerLineBlueHighlightFillInCropAndComposite() throws {
        func makeSolidImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> CGImage {
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = try XCTUnwrap(CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(
                colorSpace: cs,
                components: [CGFloat(r) / 255.0, CGFloat(g) / 255.0, CGFloat(b) / 255.0, 1.0]
            )!)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return try XCTUnwrap(ctx.makeImage())
        }

        func pixelAt(_ decoded: (width: Int, height: Int, rgba: [UInt8]), x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
            let idx = (y * decoded.width + x) * 4
            return (Int(decoded.rgba[idx]), Int(decoded.rgba[idx + 1]), Int(decoded.rgba[idx + 2]))
        }

        let line1 = RectF(x: 100, y: 100, width: 180, height: 20)
        let line2 = RectF(x: 100, y: 128, width: 90, height: 20)
        let ann = Annotation(
            id: "ann_text_lines",
            pinNumber: 1,
            sessionId: "ses_text_lines",
            kind: .textSelection,
            comment: "Tighten copy",
            quotedText: "First selected line\nShort line",
            bounds: line1.union(line2),
            textLineBounds: [line1, line2]
        )
        let session = AnnotationSession(
            id: "ses_text_lines",
            title: "Text",
            surface: TargetSurfaceContext(surfaceKind: .webBrowser, appName: "Arc", displayScale: 1.0),
            annotations: [ann]
        )

        let backgrounds: [(name: String, r: UInt8, g: UInt8, b: UInt8)] = [
            ("dark", 0x10, 0x10, 0x14),
            ("white", 0xFF, 0xFF, 0xFF),
        ]

        for bg in backgrounds {
            let freeze = try makeSolidImage(width: 400, height: 300, r: bg.r, g: bg.g, b: bg.b)

            // Composite check
            let compData = try XCTUnwrap(ImageRenderer.renderComposite(freezeImage: freeze, session: session, displayScale: 1.0))
            let comp = try XCTUnwrap(decodePixels(compData))
            let compL1 = pixelAt(comp, x: 190, y: 110)
            let compL2 = pixelAt(comp, x: 145, y: 138)
            let compGap = pixelAt(comp, x: 240, y: 138)
            XCTAssertGreaterThan(compL1.b, compL1.r + 25, "Composite (\(bg.name)) line 1 should show blue highlight tint")
            XCTAssertGreaterThan(compL2.b, compL2.r + 25, "Composite (\(bg.name)) line 2 should show blue highlight tint")
            XCTAssertLessThanOrEqual(abs(compGap.r - Int(bg.r)), 2, "Composite (\(bg.name)) trailing gap on line 2 should stay background")
            XCTAssertLessThanOrEqual(abs(compGap.g - Int(bg.g)), 2)
            XCTAssertLessThanOrEqual(abs(compGap.b - Int(bg.b)), 2)

            // Crop check (padding = 32 -> origin shifts from (100, 100) to (32, 32))
            let cropData = try XCTUnwrap(ImageRenderer.renderCrop(freezeImage: freeze, annotation: ann, padding: 32, displayScale: 1.0))
            let crop = try XCTUnwrap(decodePixels(cropData))
            let cropL1 = pixelAt(crop, x: 122, y: 42)
            let cropL2 = pixelAt(crop, x: 77, y: 70)
            let cropGap = pixelAt(crop, x: 172, y: 70)
            XCTAssertGreaterThan(cropL1.b, cropL1.r + 25, "Crop (\(bg.name)) line 1 should show blue highlight tint")
            XCTAssertGreaterThan(cropL2.b, cropL2.r + 25, "Crop (\(bg.name)) line 2 should show blue highlight tint")
            XCTAssertLessThanOrEqual(abs(cropGap.r - Int(bg.r)), 2, "Crop (\(bg.name)) trailing gap on line 2 should stay background")
            XCTAssertLessThanOrEqual(abs(cropGap.g - Int(bg.g)), 2)
            XCTAssertLessThanOrEqual(abs(cropGap.b - Int(bg.b)), 2)
        }
    }

    func testAllMarkerColorsMeetWCAGAAContrastAndRenderHighContrastPinOnWhiteAndDark() throws {
        for color in MarkerColor.allCases {
            XCTAssertGreaterThanOrEqual(
                color.contrastRatioWithWhite,
                4.5,
                "MarkerColor.\(color.rawValue) must hit WCAG AA 4.5:1 against white digits (got \(color.contrastRatioWithWhite))"
            )
        }

        func makeSolid(r: UInt8, g: UInt8, b: UInt8) throws -> CGImage {
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = try XCTUnwrap(CGContext(
                data: nil,
                width: 400,
                height: 300,
                bitsPerComponent: 8,
                bytesPerRow: 400 * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(colorSpace: cs, components: [CGFloat(r) / 255.0, CGFloat(g) / 255.0, CGFloat(b) / 255.0, 1.0])!)
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
            return try XCTUnwrap(ctx.makeImage())
        }

        let ann = Annotation(
            id: "ann_pin_contrast",
            pinNumber: 1,
            sessionId: "ses_pin_contrast",
            kind: .element,
            status: .pending,
            comment: "Contrast check",
            bounds: RectF(x: 100, y: 120, width: 120, height: 40)
        )
        let session = AnnotationSession(
            id: "ses_pin_contrast",
            title: "Contrast",
            surface: TargetSurfaceContext(surfaceKind: .webBrowser, appName: "Arc", displayScale: 1.0),
            annotations: [ann]
        )

        for (label, bg) in [("white", (UInt8(255), UInt8(255), UInt8(255))), ("dark", (UInt8(16), UInt8(16), UInt8(20)))] {
            let img = try makeSolid(r: bg.0, g: bg.1, b: bg.2)
            let compData = try XCTUnwrap(ImageRenderer.renderComposite(freezeImage: img, session: session, displayScale: 1.0, markerColor: .blue))
            let comp = try XCTUnwrap(decodePixels(compData))

            // Pin badge spans top-left (96, 92, 22, 22), center (107, 103).
            let fillIdx = (103 * comp.width + 102) * 4
            XCTAssertGreaterThan(Int(comp.rgba[fillIdx + 2]), 180, "Pending pin interior on \(label) should be vivid Signal Blue")
            XCTAssertGreaterThan(Int(comp.rgba[fillIdx + 2]), Int(comp.rgba[fillIdx]) + 150)

            let ringPeakWhite = (92...93).map { y -> UInt8 in
                let idx = (y * comp.width + 107) * 4
                return min(comp.rgba[idx], comp.rgba[idx + 1], comp.rgba[idx + 2])
            }.max() ?? 0
            XCTAssertGreaterThan(ringPeakWhite, 235, "Pending pin perimeter on \(label) should have crisp white contrast ring")
        }
    }

    func testRenderLayoutRearrangeDrawsDestinationGhostAndIncludesBothInCrop() throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 400,
            height: 300,
            bitsPerComponent: 8,
            bytesPerRow: 400 * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(colorSpace: cs, components: [16.0 / 255.0, 16.0 / 255.0, 20.0 / 255.0, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let freeze = try XCTUnwrap(ctx.makeImage())

        let ann = Annotation(
            id: "ann_rearrange",
            pinNumber: 1,
            sessionId: "ses_rearrange",
            kind: .element,
            layoutIntent: .rearrange,
            comment: "Slide CTA right",
            bounds: RectF(x: 40, y: 80, width: 60, height: 40),
            proposedBounds: RectF(x: 200, y: 140, width: 60, height: 40)
        )
        let cropData = try XCTUnwrap(ImageRenderer.renderCrop(freezeImage: freeze, annotation: ann, padding: 20, displayScale: 1.0, markerColor: .blue))
        let crop = try XCTUnwrap(decodePixels(cropData))
        XCTAssertEqual(crop.width, 260)
        XCTAssertEqual(crop.height, 140)

        let destIdx = (100 * crop.width + 210) * 4
        XCTAssertGreaterThan(Int(crop.rgba[destIdx + 2]), Int(crop.rgba[destIdx]) + 15, "Destination ghost box should carry blue fill tint")
    }

    func testRenderMultiElementDrawsIndividualTargetsLeavingMiddleGapUnstrokedAndShiftsGroupGhosts() throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: 420,
            height: 300,
            bitsPerComponent: 8,
            bytesPerRow: 420 * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(colorSpace: cs, components: [16.0 / 255.0, 16.0 / 255.0, 20.0 / 255.0, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: 420, height: 300))
        let freeze = try XCTUnwrap(ctx.makeImage())

        let leftTarget = TargetElementMeta(role: "AXGroup", title: "Card A", screenRect: RectF(x: 30, y: 50, width: 60, height: 40))
        let rightTarget = TargetElementMeta(role: "AXGroup", title: "Card C", screenRect: RectF(x: 270, y: 50, width: 60, height: 40))
        let unionRect = leftTarget.screenRect.union(rightTarget.screenRect)
        let proposedUnion = RectF(x: unionRect.x, y: unionRect.y + 120, width: unionRect.width, height: unionRect.height)

        let ann = Annotation(
            id: "ann_multi_move",
            pinNumber: 1,
            sessionId: "ses_multi_move",
            kind: .multiElement,
            layoutIntent: .rearrange,
            comment: "Move A and C down together",
            bounds: unionRect,
            targets: [leftTarget, rightTarget],
            proposedBounds: proposedUnion
        )
        let session = AnnotationSession(
            id: "ses_multi_move",
            title: "Multi",
            surface: TargetSurfaceContext(surfaceKind: .webBrowser, appName: "Arc", displayScale: 1.0),
            annotations: [ann]
        )
        let compData = try XCTUnwrap(ImageRenderer.renderComposite(freezeImage: freeze, session: session, displayScale: 1.0, markerColor: .blue))
        let comp = try XCTUnwrap(decodePixels(compData))

        // Top edge right above leftTarget (x: 60, y: 47) should be stroked blue.
        let leftTopIdx = (47 * comp.width + 60) * 4
        let leftHasStroke = (46...48).contains { y in
            let idx = (y * comp.width + 60) * 4
            return Int(comp.rgba[idx + 2]) > Int(comp.rgba[idx]) + 50
        }
        XCTAssertTrue(leftHasStroke, "Left selected target should have its own blue stroke (b=\(comp.rgba[leftTopIdx + 2]))")

        // Middle gap top edge between leftTarget and rightTarget (x: 180, y: 46...48) should remain untouched dark background.
        for y in 46...48 {
            let idx = (y * comp.width + 180) * 4
            XCTAssertEqual(comp.rgba[idx], 16, "Gap between multi-selected targets should not be outlined at y=\(y)")
            XCTAssertEqual(comp.rgba[idx + 1], 16)
            XCTAssertEqual(comp.rgba[idx + 2], 20)
        }

        // Both shifted destination ghost cards (y: 170..210) should carry blue tint fill.
        let leftGhostIdx = (190 * comp.width + 60) * 4
        let rightGhostIdx = (190 * comp.width + 300) * 4
        XCTAssertGreaterThan(Int(comp.rgba[leftGhostIdx + 2]), Int(comp.rgba[leftGhostIdx]) + 15)
        XCTAssertGreaterThan(Int(comp.rgba[rightGhostIdx + 2]), Int(comp.rgba[rightGhostIdx]) + 15)
    }
}

private extension Annotation {
    func withBounds(_ bounds: RectF) -> Annotation {
        var copy = self
        copy.bounds = bounds
        return copy
    }
}
